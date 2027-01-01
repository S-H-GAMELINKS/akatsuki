/*
 * pci PD: enumerates PCI devices and assigns resources to match the drivers (docs/spec.md Q-27)
 *
 * The Microkit system description is static, so device register physical addresses and interrupts (IOAPIC pins) are
 * fixed at build time. sDDF's x86 drivers also hard-code PCI slots (virtio-net is 2, NVMe is 4). At startup this PD
 * scans the PCI bus, finds devices by type, and matches them to the drivers and the static configuration:
 *
 *   1. Enumeration: scan bus 0 and the buses behind PCI bridges (PCIe root ports etc.) (bus numbers are those assigned
 *      by the firmware), and find devices matching the types in the table (DEVICES) (virtio by vendor and device ID,
 *      NVMe by class; the virtio class differs between VMMs)
 *   2. BARs: size the BARs the driver needs (those the virtio capabilities point to, and the one holding the MSI-X
 *      table), and lay them out in the device window fixed by the system description (*_WINDOW_* in meta.py)
 *      (place_bars). If there are several virtio-blk or NVMe devices (a VM whose boot disk is the same type), read each
 *      and pick the data disk with the Akatsuki mark (choose_data_disk)
 *   3. Interrupts: identify the chipset at startup (CHIPSETS), write its INTx PIRQ routing registers by its rules,
 *      and route those PIRQs to the IOAPIC pins fixed by the system description (same as the ISA IRQ numbers):
 *        - ICH9 (QEMU q35): pin p (INTA = 0) of slot s on bus 0 is PIRQ[(s + p) % 4 + 4] (PIRQ E-H).
 *          The registers are 0x68-0x6b of the LPC bridge (00:1f.0)
 *        - PIIX3/PIIX4 (i440FX; QEMU pc etc.): PIRQ[(s + p - 1) % 4] (PIRQ A-D).
 *          The registers are 0x60-0x63 of the ISA bridge (00:01.0) (pci_slot_get_pirq in QEMU's hw/pci-host/i440fx.c)
 *      The ACPI PM I/O ports (power button and power-off; power PD) are also set to 0x600 by the chipset's rules
 *   4. Configuration space remapping: the drivers still access the configuration space of their hard-coded slots (PPCs
 *      via pci_redirect.h). This PD remaps those to the devices it found. Drivers cannot touch configuration space
 *      other than their own device's
 *
 * PPC arguments (message registers): 0 = operation (0: read, 1: write), 1 = port, 2 = size (1, 2, 4), 3 = value to
 * write. The read value is returned in message register 0. Writes to the address port (0xCF8) are remembered per
 * calling PD (channel).
 *
 * The disk device is chosen at build time (BLK_DRIVER in runtime.mk; for virtio, AKATSUKI_BLK_VIRTIO is defined).
 *
 * Limitations: interrupt routing follows the rules of known chipsets (ICH9, PIIX3/PIIX4). Others would require reading
 * ACPI _PRT or using MSI. Devices behind bridges are MSI-X only (INTx routing changes across bridges). When placing
 * BARs behind a bridge, all bridges above it are made to forward the window (bridge_update).
 */
#include <stdbool.h>
#include <stdint.h>
#include <microkit.h>
#include <dma_layout.h>

/* Must match meta.py */
#define PCI_IOPORT 0
#define PCI_ADDR_PORT 0xCF8
#define PCI_DATA_PORT 0xCFC

#define PCI_VENDOR 0x00
#define PCI_COMMAND 0x04
#define PCI_COMMAND_MEMORY 0x2
#define PCI_CLASS_REV 0x08
#define PCI_HEADER_TYPE 0x0C /* bits 16-23 when read as 32 bits */
#define PCI_BAR0 0x10
#define PCI_INTERRUPT 0x3C /* bits 0-7: line, bits 8-15: pin (1 = INTA) */

/* The power PD (power.c) uses 0x600 as the ACPI PM I/O ports, so the chipset's PMBASE is set to it here */
#define AKATSUKI_PMBASE 0x600u

/*
 * Known chipsets. The INTx PIRQ routing registers (8 bits each; bit 7 = 0 routes to the ISA IRQ in the low 4 bits),
 * the register holding the location of the ACPI PM I/O ports (PMBASE), and the bit that enables its decoding
 */
struct chipset {
    const char *name;
    uint8_t isa_dev, isa_func;   /* function holding the PIRQ routing registers (LPC / ISA bridge) */
    uint32_t isa_id;             /* ID of that function (device << 16 | vendor) */
    uint8_t pirq_reg;            /* first PIRQ routing register */
    uint8_t pirq_addend;         /* PIRQ number = (slot + pin (INTA = 0) + addend) % 4 */
    char pirq_first;             /* name of the first PIRQ, for display (E or A) */
    uint8_t pm_dev, pm_func;     /* function holding PMBASE */
    uint8_t pmbase_reg;          /* PMBASE (I/O address; bit 0 is the I/O flag) */
    uint8_t pm_enable_reg;       /* register (8 bits) that enables PM I/O decoding, and its bit */
    uint8_t pm_enable_bit;
};

static const struct chipset CHIPSETS[] = {
    /* ICH9 (QEMU q35): LPC bridge 00:1f.0. PIRQ E-H at 0x68-0x6b. PMBASE at 0x40, bit 7 of ACPI_CNTL (0x44) */
    { "ICH9 (q35)", 0x1f, 0, 0x29188086u, 0x68, 0, 'E', 0x1f, 0, 0x40, 0x44, 0x80 },
    /* PIIX3 (i440FX): ISA bridge 00:01.0. PIRQ A-D at 0x60-0x63. PM is PMBA (0x40) and bit 0 of PMREGMISC (0x80)
     * of the PIIX4 ACPI function 00:01.3 (QEMU pc has a PIIX3 ISA bridge and PIIX4 ACPI) */
    { "PIIX3/PIIX4 (i440FX)", 0x01, 0, 0x70008086u, 0x60, 3, 'A', 0x01, 3, 0x40, 0x80, 0x01 },
    /* PIIX4 ISA bridge (same as real i440BX etc.). Same rules as PIIX3 */
    { "PIIX4 (i440FX)", 0x01, 0, 0x71108086u, 0x60, 3, 'A', 0x01, 3, 0x40, 0x80, 0x01 },
};
#define NCHIPSETS (sizeof(CHIPSETS) / sizeof(CHIPSETS[0]))

#define MAX_CAND 4

/* A BAR placed in a window */
struct placed_bar {
    uint8_t bar;
    uint64_t addr;
    uint32_t size;
    bool is64;
    uint64_t old; /* address the firmware placed it at (for moving it back out of the window; unplace_bars) */
};

/*
 * Device resource windows (docs/spec.md §12.6; must match *_WINDOW_* in meta.py). The number and size of device BARs
 * and what each BAR holds differ by VMM (QEMU's virtio has its registers in 16KiB of BAR4 and the MSI-X table in BAR1;
 * Cloud Hypervisor has both in 512KiB of BAR0). The system description is static, so a physical address window is fixed
 * per device, and this PD lays out the BARs the driver needs inside it: primary_bar (if any) first, then the rest by
 * decreasing size, each aligned to its size. The BARs needed are
 *   - primary_bar (the NVMe driver uses BAR0 as the start of the window)
 *   - for virtio, the BARs the virtio capabilities (common, notify, ISR, device) point to
 *   - when using MSI-X, the BAR holding the table
 * Two windows: [0] for 32-bit BARs (below 4GiB), [1] for 64-bit BARs (above 4GiB). Some VMMs can move a BAR only within
 * the range of its type (Cloud Hypervisor cannot move 64-bit BARs below 4GiB, and can move 32-bit BARs only to free
 * space). Each window is aligned to win_size. Drivers expect the windows at fixed addresses (0x6000_0000 and
 * 0x6010_0000 for virtio). The virtio transport (virtio_pci.c) reads the capabilities and BAR registers and works out
 * where in which window each structure is. win_vaddr is the window address visible to this PD (for writing the MSI-X
 * table; 0 if not mapped)
 */
struct pci_device {
    const char *name;
    uint8_t ch;                  /* channel number on this PD's side (add_pci_client in meta.py) */
    uint8_t exp_dev;             /* slot the driver hard-codes (bus 0, function 0). This PD remaps it */
    uint16_t vendor;             /* not checked if 0 */
    uint16_t device_ids[2];      /* 0 is not checked (virtio: transitional ID and modern 0x1040 + type) */
    uint32_t class_code;         /* class (24 bits) */
    uint32_t class_mask;         /* class not checked if 0 */
    bool virtio;
    int8_t primary_bar;          /* BAR placed at the start of the window (-1 if none) */
    uint8_t isa_irq;             /* IOAPIC pin for INTx (pin of IrqIoapic in meta.py). 0 means no interrupt */
    uint8_t msi_vector;          /* seL4 vector for MSI-X (*_MSI_VECTOR in meta.py). 0 means MSI-X is not used */
    uint64_t win_paddr[2];
    uintptr_t win_vaddr[2];
    uint32_t win_size[2];
    /* If several devices match, pick the data disk with the Akatsuki mark (virtio-blk; choose_data_disk) */
    bool pick_marked_disk;
    /* Found device */
    bool found;
    uint8_t bus, dev, func;
    uint8_t bridge; /* bridge directly above (BRIDGES index + 1; 0 for a bus 0 device) */
    struct placed_bar placed[6];
    int nplaced;
    /* Candidate matching devices (for pick_marked_disk) */
    uint8_t ncand;
    uint8_t cand_bus[MAX_CAND], cand_dev[MAX_CAND], cand_func[MAX_CAND], cand_bridge[MAX_CAND];
};

/*
 * PCI bridges (PCI-PCI bridges, PCIe root ports etc.; header type 1). Bus numbers assigned by the firmware
 * (secondary bus, subordinate bus) are used as is. When a device BAR is placed in a window, every bridge above it opens
 * its forwarding ranges (memory window and 64-bit prefetchable window) for the window (bridge_update)
 */
#define MAX_BRIDGES 16
#define MAX_BUS_DEPTH 4
struct pci_bridge {
    uint8_t bus, dev, func;
    uint8_t secondary, subordinate;
    uint8_t parent; /* bridge directly above (index + 1; 0 if directly on bus 0) */
};
static struct pci_bridge BRIDGES[MAX_BRIDGES];
static unsigned nbridges;

#define VIRTIO_VENDOR 0x1af4
#define WIN 0x100000u /* size of the virtio window (VIRTIO_WINDOW_SIZE in meta.py) */

static struct pci_device DEVICES[] = {
    /* virtio-net (sDDF's virtio driver expects slot 2) */
    { "virtio-net", 1, 2, VIRTIO_VENDOR, { 0x1000, 0x1041 }, 0, 0, true, -1, 11, 3,
      { 0xD0100000u, 0x1000100000ull }, { 0x40000000u, 0x40100000u }, { WIN, WIN } },
#if defined(AKATSUKI_BLK_VIRTIO)
    /* virtio-blk (sDDF's virtio driver expects slot 3). The class is 0x0100 on QEMU and 0x0180 on Cloud Hypervisor, so
     * it is not checked. Same window as NVMe (only one of them is attached). If there are several (a VM whose boot disk
     * is also virtio-blk), the one with the Akatsuki mark is used as the data disk (choose_data_disk) */
    { "virtio-blk", 2, 3, VIRTIO_VENDOR, { 0x1001, 0x1042 }, 0, 0, true, -1, 10, 4,
      { 0xD0000000u, 0x1000000000ull }, { 0x40200000u, 0x40300000u }, { WIN, WIN }, true },
#else
    /* NVMe (sDDF's NVMe driver expects slot 4 and 16KiB of BAR0. BAR0 is 64-bit per the NVMe spec. On QEMU the MSI-X
     * table is also inside BAR0. If another BAR holds the table, it is placed in the 32-bit window (seen only by the
     * pci PD)). If there are several (a VM whose boot disk is also NVMe, e.g. AWS Nitro), the one with the Akatsuki
     * mark is used (choose_data_disk) */
    { "NVMe", 2, 4, 0, { 0, 0 }, 0x010802, 0xffffff, false, 0, 10, 4,
      { 0xD0000000u, 0x1000000000ull }, { 0x40200000u, 0x40300000u }, { WIN, 0x4000 }, true },
#endif
    /* virtio-rng (rngpd.c expects slot 6). Interrupts are not used (the rng PD polls). Optional */
    { "virtio-rng", 3, 6, VIRTIO_VENDOR, { 0x1005, 0x1044 }, 0, 0, true, -1, 0, 0,
      { 0xD0200000u, 0x1000200000ull }, { 0, 0 }, { WIN, WIN } },
};
#define NDEVICES (sizeof(DEVICES) / sizeof(DEVICES[0]))

/* Address port value per calling PD */
#define MAX_CH 64
static uint32_t latched_addr[MAX_CH];

/* ---- Configuration space (used inside this PD) ---- */

static uint32_t cfg_addr(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off)
{
    return 0x80000000u | ((uint32_t)bus << 16) | ((uint32_t)dev << 11) | ((uint32_t)func << 8) | (off & 0xfc);
}

static uint32_t cfg_read(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off)
{
    microkit_x86_ioport_write_32(PCI_IOPORT, PCI_ADDR_PORT, cfg_addr(bus, dev, func, off));
    return microkit_x86_ioport_read_32(PCI_IOPORT, PCI_DATA_PORT);
}

static void cfg_write(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint32_t value)
{
    microkit_x86_ioport_write_32(PCI_IOPORT, PCI_ADDR_PORT, cfg_addr(bus, dev, func, off));
    microkit_x86_ioport_write_32(PCI_IOPORT, PCI_DATA_PORT, value);
}

static void cfg_write8(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint8_t value)
{
    microkit_x86_ioport_write_32(PCI_IOPORT, PCI_ADDR_PORT, cfg_addr(bus, dev, func, off));
    microkit_x86_ioport_write_8(PCI_IOPORT, PCI_DATA_PORT + (off & 3), value);
}

static void cfg_write16(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint16_t value)
{
    microkit_x86_ioport_write_32(PCI_IOPORT, PCI_ADDR_PORT, cfg_addr(bus, dev, func, off));
    microkit_x86_ioport_write_16(PCI_IOPORT, PCI_DATA_PORT + (off & 2), value);
}

/* ---- Display ---- */

static void put_hex(uint32_t x, int digits)
{
    char buf[11] = "0x";
    for (int i = 0; i < digits; i++) {
        unsigned d = (x >> (4 * (digits - 1 - i))) & 0xf;
        buf[2 + i] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
    }
    buf[2 + digits] = '\0';
    microkit_dbg_puts(buf);
}

static void put_bdf(uint8_t bus, uint8_t dev, uint8_t func)
{
    char buf[8];
    const char *hex = "0123456789abcdef";
    buf[0] = hex[bus >> 4];
    buf[1] = hex[bus & 15];
    buf[2] = ':';
    buf[3] = hex[dev >> 4];
    buf[4] = hex[dev & 15];
    buf[5] = '.';
    buf[6] = hex[func & 7];
    buf[7] = '\0';
    microkit_dbg_puts(buf);
}

/* ---- 1. Enumeration ---- */

static bool matches(const struct pci_device *d, uint32_t id, uint32_t class_rev)
{
    if (d->vendor && (id & 0xffff) != d->vendor) {
        return false;
    }
    if (d->device_ids[0] && (id >> 16) != d->device_ids[0] && (id >> 16) != d->device_ids[1]) {
        return false;
    }
    return !d->class_mask || ((class_rev >> 8) & d->class_mask) == d->class_code;
}

#define PCI_BRIDGE_BUSES 0x18 /* header type 1: primary bus (bits 0-7), secondary bus (8-15), subordinate bus (16-23) */

/* Scan bus. bridge is the bridge leading to that bus (index + 1; 0 for bus 0). Buses behind bridges are scanned too */
static void enumerate_bus(uint8_t bus, uint8_t bridge, unsigned depth)
{
    for (uint8_t dev = 0; dev < 32; dev++) {
        for (uint8_t func = 0; func < 8; func++) {
            uint32_t id = cfg_read(bus, dev, func, PCI_VENDOR);
            if ((id & 0xffff) == 0xffff) {
                if (func == 0) {
                    break; /* slot is empty */
                }
                continue;
            }
            uint32_t header = (cfg_read(bus, dev, func, PCI_HEADER_TYPE) >> 16) & 0xff;
            if ((header & 0x7f) == 1) {
                /* PCI-PCI bridge: scan the bus behind it */
                uint32_t buses = cfg_read(bus, dev, func, PCI_BRIDGE_BUSES);
                uint8_t secondary = (uint8_t)(buses >> 8), subordinate = (uint8_t)(buses >> 16);
                if (secondary > bus && depth < MAX_BUS_DEPTH && nbridges < MAX_BRIDGES) {
                    struct pci_bridge *b = &BRIDGES[nbridges++];
                    *b = (struct pci_bridge){ bus, dev, func, secondary, subordinate, bridge };
                    microkit_dbg_puts("pci: bridge ");
                    put_bdf(bus, dev, func);
                    microkit_dbg_puts(" -> bus ");
                    put_hex(secondary, 2);
                    microkit_dbg_puts("\n");
                    enumerate_bus(secondary, (uint8_t)nbridges, depth + 1);
                } else {
                    microkit_dbg_puts("pci: bridge ");
                    put_bdf(bus, dev, func);
                    microkit_dbg_puts(": not followed (no bus number from the firmware, too deep, or too many)\n");
                }
            } else {
                uint32_t class_rev = cfg_read(bus, dev, func, PCI_CLASS_REV);
                for (unsigned i = 0; i < NDEVICES; i++) {
                    struct pci_device *d = &DEVICES[i];
                    if (!matches(d, id, class_rev) || (d->found && !d->pick_marked_disk)) {
                        continue;
                    }
                    if (d->pick_marked_disk && d->ncand < MAX_CAND) {
                        d->cand_bus[d->ncand] = bus;
                        d->cand_dev[d->ncand] = dev;
                        d->cand_func[d->ncand] = func;
                        d->cand_bridge[d->ncand] = bridge;
                        d->ncand++;
                    }
                    if (!d->found) {
                        d->found = true;
                        d->bus = bus;
                        d->dev = dev;
                        d->func = func;
                        d->bridge = bridge;
                    }
                    break;
                }
            }
            /* For devices without multiple functions, look only at function 0 */
            if (func == 0 && !(header & 0x80)) {
                break;
            }
        }
    }
}

static void enumerate(void)
{
    enumerate_bus(0, 0, 0);
}

/* ---- Bridge forwarding ranges ---- */

#define PCI_BRIDGE_MEM 0x20       /* memory window (32-bit, 1MiB units): low 16 bits base, high bits limit */
#define PCI_BRIDGE_PREF 0x24      /* prefetchable window: same format; 64-bit if the low 4 bits are 1 */
#define PCI_BRIDGE_PREF_BASE_HI 0x28
#define PCI_BRIDGE_PREF_LIMIT_HI 0x2c

/* Whether bridge (index + 1) is above the device (on the path from d_bridge to the root) */
static bool bridge_above(uint8_t bridge, uint8_t d_bridge)
{
    for (uint8_t b = d_bridge; b != 0; b = BRIDGES[b - 1].parent) {
        if (b == bridge) {
            return true;
        }
    }
    return false;
}

/*
 * Rewrite the bridge forwarding ranges to cover all BARs currently placed in windows behind it (close them if none).
 * BARs below 4GiB go in the memory window, those above in the prefetchable window (64-bit). NVMe's BAR0 is a 64-bit
 * non-prefetchable BAR, but PCIe bridges forward by range, so it can go in the prefetchable window (verified on QEMU).
 * Ranges the firmware had opened on the bridge are not kept (devices behind it that Akatsuki does not use become
 * unreachable). To read candidates behind different bridges in turn (choose_data_disk), the ranges are closed when BARs
 * are moved back
 */
static void bridge_update(uint8_t bridge)
{
    const struct pci_bridge *br = &BRIDGES[bridge - 1];
    uint64_t lo32 = UINT64_MAX, hi32 = 0, lo64 = UINT64_MAX, hi64 = 0;
    for (unsigned i = 0; i < NDEVICES; i++) {
        const struct pci_device *d = &DEVICES[i];
        if (!d->found || !bridge_above(bridge, d->bridge)) {
            continue;
        }
        for (int k = 0; k < d->nplaced; k++) {
            uint64_t a = d->placed[k].addr, e = a + d->placed[k].size;
            if (a >> 32) {
                lo64 = a < lo64 ? a : lo64;
                hi64 = e > hi64 ? e : hi64;
            } else {
                lo32 = a < lo32 ? a : lo32;
                hi32 = e > hi32 ? e : hi32;
            }
        }
    }
    /* Widen to 1MiB units (round the base down, round the limit up and subtract 1) */
    const uint64_t mb = 0x100000;
    uint32_t mem = 0x0000fff0u; /* closed: base > limit */
    if (lo32 < hi32) {
        uint64_t base = lo32 & ~(mb - 1), limit = ((hi32 + mb - 1) & ~(mb - 1)) - 1;
        mem = (uint32_t)((base >> 16) & 0xfff0u) | ((uint32_t)((limit >> 16) & 0xfff0u) << 16);
    }
    cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_MEM, mem);
    uint32_t pref_caps = cfg_read(br->bus, br->dev, br->func, PCI_BRIDGE_PREF) & 0xfu;
    if (lo64 < hi64) {
        if (pref_caps != 1u) {
            microkit_dbg_puts("pci:   ERROR: bridge ");
            put_bdf(br->bus, br->dev, br->func);
            microkit_dbg_puts(" has no 64-bit prefetchable window; the device's 64-bit BARs are not reachable\n");
        }
        uint64_t base = lo64 & ~(mb - 1), limit = ((hi64 + mb - 1) & ~(mb - 1)) - 1;
        cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF_BASE_HI, (uint32_t)(base >> 32));
        cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF_LIMIT_HI, (uint32_t)(limit >> 32));
        cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF,
                  (uint32_t)((base >> 16) & 0xfff0u) | ((uint32_t)((limit >> 16) & 0xfff0u) << 16));
    } else {
        cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF, 0x0000fff0u);
        if (pref_caps == 1u) {
            cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF_BASE_HI, 0xffffffffu);
            cfg_write(br->bus, br->dev, br->func, PCI_BRIDGE_PREF_LIMIT_HI, 0);
        }
    }
    /* Pass memory forwarding, and device DMA and MSI writes, upstream (bus master) */
    uint32_t cmd = cfg_read(br->bus, br->dev, br->func, PCI_COMMAND) & 0xffffu;
    cfg_write(br->bus, br->dev, br->func, PCI_COMMAND, cmd | PCI_COMMAND_MEMORY | 0x4u);
    microkit_dbg_puts("pci:   bridge ");
    put_bdf(br->bus, br->dev, br->func);
    microkit_dbg_puts(lo32 < hi32 || lo64 < hi64 ? ": forwarding the device windows\n" : ": windows closed\n");
}

/* Rewrite the forwarding ranges of all bridges above the device (after placing BARs in windows, and after moving them
 * back) */
static void update_bridges(const struct pci_device *d)
{
    for (uint8_t b = d->bridge; b != 0; b = BRIDGES[b - 1].parent) {
        bridge_update(b);
    }
}

/* ---- 2. BAR ---- */

#define PCI_STATUS_CAP_LIST 0x10
#define PCI_CAP_PTR 0x34
#define PCI_CAP_ID_VNDR 0x09
#define PCI_CAP_ID_MSIX 0x11
#define PCI_COMMAND_MASTER 0x4
#define PCI_COMMAND_INTX_DISABLE 0x400
/* virtio capability cfg_type (virtio 1.x 4.1.4): common, notify, ISR, device */
#define VIRTIO_PCI_CAP_COMMON_CFG 1
#define VIRTIO_PCI_CAP_DEVICE_CFG 4

/* Find the capability with id in the list (from the start if start is 0, otherwise after start) */
static uint8_t find_cap_from(const struct pci_device *d, uint8_t id, uint8_t start)
{
    if (!((cfg_read(d->bus, d->dev, d->func, PCI_COMMAND) >> 16) & PCI_STATUS_CAP_LIST)) {
        return 0;
    }
    uint8_t off = start ? (uint8_t)((cfg_read(d->bus, d->dev, d->func, start) >> 8) & 0xfc)
                        : (uint8_t)(cfg_read(d->bus, d->dev, d->func, PCI_CAP_PTR) & 0xfc);
    for (int guard = 0; off && guard < 48; guard++) {
        uint32_t v = cfg_read(d->bus, d->dev, d->func, off);
        if ((v & 0xff) == id) {
            return off;
        }
        off = (uint8_t)((v >> 8) & 0xfc);
    }
    return 0;
}

static uint8_t find_cap(const struct pci_device *d, uint8_t id)
{
    return find_cap_from(d, id, 0);
}

/* List of BARs the driver needs (no duplicates). primary_bar first */
static int needed_bars(const struct pci_device *d, uint8_t out[6])
{
    bool need[6] = { false };
    int n = 0;
    if (d->primary_bar >= 0) {
        out[n++] = (uint8_t)d->primary_bar;
        need[d->primary_bar] = true;
    }
    if (d->virtio) {
        for (uint8_t cap = find_cap(d, PCI_CAP_ID_VNDR); cap; cap = find_cap_from(d, PCI_CAP_ID_VNDR, cap)) {
            uint32_t v0 = cfg_read(d->bus, d->dev, d->func, cap);
            uint8_t type = (uint8_t)(v0 >> 24);
            uint8_t bar = (uint8_t)(cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 4)) & 0xff);
            if (type >= VIRTIO_PCI_CAP_COMMON_CFG && type <= VIRTIO_PCI_CAP_DEVICE_CFG && bar < 6 && !need[bar]) {
                need[bar] = true;
                out[n++] = bar;
            }
        }
    }
#if defined(AKATSUKI_IRQ_MSIX)
    if (d->msi_vector) {
        uint8_t cap = find_cap(d, PCI_CAP_ID_MSIX);
        if (cap) {
            uint8_t bir = cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 4)) & 7u;
            if (bir < 6 && !need[bir]) {
                need[bir] = true;
                out[n++] = bir;
            }
        }
    }
#endif
    return n;
}

static void put_bar_name(uint8_t bar)
{
    microkit_dbg_puts("BAR");
    microkit_dbg_puts((const char[]){ (char)('0' + bar), '\0' });
}

static void put_addr(uint64_t a)
{
    if (a >> 32) {
        char buf[19] = "0x";
        for (int i = 0; i < 16; i++) {
            unsigned d = (unsigned)(a >> (4 * (15 - i))) & 0xf;
            buf[2 + i] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
        }
        buf[18] = '\0';
        microkit_dbg_puts(buf);
    } else {
        put_hex((uint32_t)a, 8);
    }
}

/* Current address of a BAR (including the high part if 64-bit) */
static uint64_t bar_addr(const struct pci_device *d, uint8_t bar, bool is64)
{
    uint8_t reg = (uint8_t)(PCI_BAR0 + 4 * bar);
    uint64_t a = cfg_read(d->bus, d->dev, d->func, reg) & ~0xfu;
    if (is64) {
        a |= (uint64_t)cfg_read(d->bus, d->dev, d->func, (uint8_t)(reg + 4)) << 32;
    }
    return a;
}

/*
 * Size the needed BARs (write all ones and read back) and lay them out in the windows. 32-bit BARs go in window [0],
 * 64-bit BARs in window [1]. In each, primary_bar first, the rest by decreasing size, each aligned to its size. 64-bit
 * BARs are written low then high (Cloud Hypervisor moves the BAR when the high part is written). Read back after
 * writing; fail if the VMM refused to move it. I/O BARs and BARs at or above 4GiB are not handled
 */
static bool place_bars(struct pci_device *d)
{
    uint8_t bars[6];
    uint32_t sizes[6];
    bool is64[6];
    uint64_t old[6];
    int n = needed_bars(d, bars);
    uint32_t cmd = cfg_read(d->bus, d->dev, d->func, PCI_COMMAND) & 0xffffu;
    /* Disable memory decoding while sizing and reassigning */
    cfg_write(d->bus, d->dev, d->func, PCI_COMMAND, cmd & ~(uint32_t)PCI_COMMAND_MEMORY);
    bool ok = true;
    for (int i = 0; i < n; i++) {
        uint8_t reg = (uint8_t)(PCI_BAR0 + 4 * bars[i]);
        uint32_t lo = cfg_read(d->bus, d->dev, d->func, reg);
        uint32_t hi = 0;
        is64[i] = (lo & 0x7u) == 0x4u;
        cfg_write(d->bus, d->dev, d->func, reg, 0xffffffffu);
        uint32_t mask = cfg_read(d->bus, d->dev, d->func, reg);
        uint32_t mask_hi = 0xffffffffu;
        if (is64[i]) {
            hi = cfg_read(d->bus, d->dev, d->func, (uint8_t)(reg + 4));
            cfg_write(d->bus, d->dev, d->func, (uint8_t)(reg + 4), 0xffffffffu);
            mask_hi = cfg_read(d->bus, d->dev, d->func, (uint8_t)(reg + 4));
            cfg_write(d->bus, d->dev, d->func, (uint8_t)(reg + 4), hi);
        }
        cfg_write(d->bus, d->dev, d->func, reg, lo);
        old[i] = ((uint64_t)hi << 32) | (lo & ~0xfu);
        sizes[i] = ~(mask & ~0xfu) + 1u;
        if ((lo & 1u) || mask_hi != 0xffffffffu || sizes[i] == 0) {
            microkit_dbg_puts("pci:   ERROR: ");
            put_bar_name(bars[i]);
            microkit_dbg_puts(" is an I/O BAR or 4GiB or larger; not supported\n");
            ok = false;
        }
    }
    /* Sort the BARs after primary_bar (first) by decreasing size */
    int first = d->primary_bar >= 0 ? 1 : 0;
    for (int i = first; i < n; i++) {
        for (int j = i + 1; j < n; j++) {
            if (sizes[j] > sizes[i]) {
                uint8_t b = bars[i]; bars[i] = bars[j]; bars[j] = b;
                uint32_t s = sizes[i]; sizes[i] = sizes[j]; sizes[j] = s;
                bool w = is64[i]; is64[i] = is64[j]; is64[j] = w;
                uint64_t o = old[i]; old[i] = old[j]; old[j] = o;
            }
        }
    }
    uint32_t offset[2] = { 0, 0 };
    d->nplaced = 0;
    for (int i = 0; ok && i < n; i++) {
        int w = is64[i] ? 1 : 0;
        uint32_t off = (offset[w] + sizes[i] - 1u) & ~(sizes[i] - 1u);
        if (off + sizes[i] > d->win_size[w] || off + sizes[i] < off) {
            microkit_dbg_puts("pci:   ERROR: ");
            put_bar_name(bars[i]);
            microkit_dbg_puts(" (");
            put_hex(sizes[i], 8);
            microkit_dbg_puts(" bytes) does not fit in the window for ");
            microkit_dbg_puts(w ? "64-bit" : "32-bit");
            microkit_dbg_puts(" BARs (");
            put_hex(d->win_size[w], 8);
            microkit_dbg_puts(" bytes. meta.py)\n");
            ok = false;
            break;
        }
        uint8_t reg = (uint8_t)(PCI_BAR0 + 4 * bars[i]);
        uint64_t addr = d->win_paddr[w] + off;
        cfg_write(d->bus, d->dev, d->func, reg, (uint32_t)addr);
        if (is64[i]) {
            cfg_write(d->bus, d->dev, d->func, (uint8_t)(reg + 4), (uint32_t)(addr >> 32));
        }
        offset[w] = off + sizes[i];
        uint64_t now = bar_addr(d, bars[i], is64[i]);
        microkit_dbg_puts("pci:   ");
        put_bar_name(bars[i]);
        microkit_dbg_puts(is64[i] ? " (64-bit, " : " (32-bit, ");
        put_hex(sizes[i], 8);
        microkit_dbg_puts(" bytes): firmware assigned ");
        put_addr(old[i]);
        microkit_dbg_puts(", now ");
        put_addr(now);
        microkit_dbg_puts("\n");
        if (now != addr) {
            microkit_dbg_puts("pci:   ERROR: the VMM refused to move the BAR into the window\n");
            ok = false;
            break;
        }
        d->placed[d->nplaced++] = (struct placed_bar){ bars[i], addr, sizes[i], is64[i], old[i] };
    }
    /* DMA (virtio queues, MSI writes) is bus master activity */
    cfg_write(d->bus, d->dev, d->func, PCI_COMMAND, cmd | PCI_COMMAND_MEMORY | PCI_COMMAND_MASTER);
    /* If behind a bridge, make the bridges above forward the window */
    update_bridges(d);
    /* Cloud Hypervisor moves BARs when memory decoding (MSE) is enabled, and restores the registers if it refuses.
     * Read back again after enabling to confirm */
    for (int i = 0; ok && i < d->nplaced; i++) {
        if (bar_addr(d, d->placed[i].bar, d->placed[i].is64) != d->placed[i].addr) {
            microkit_dbg_puts("pci:   ERROR: the VMM refused to move ");
            put_bar_name(d->placed[i].bar);
            microkit_dbg_puts(" into the window (now ");
            put_addr(bar_addr(d, d->placed[i].bar, d->placed[i].is64));
            microkit_dbg_puts(")\n");
            ok = false;
        }
    }
    return ok;
}

/* Print where each virtio structure (common, notify, ISR, device) is, in which BAR (the driver's virtio_pci.c does not
 * print it) */
static void log_virtio_caps(const struct pci_device *d)
{
    static const char *const names[] = { "", "common", "notify", "isr", "device" };
    microkit_dbg_puts("pci:   virtio:");
    for (uint8_t cap = find_cap(d, PCI_CAP_ID_VNDR); cap; cap = find_cap_from(d, PCI_CAP_ID_VNDR, cap)) {
        uint8_t type = (uint8_t)(cfg_read(d->bus, d->dev, d->func, cap) >> 24);
        if (type < VIRTIO_PCI_CAP_COMMON_CFG || type > VIRTIO_PCI_CAP_DEVICE_CFG) {
            continue;
        }
        uint8_t bar = (uint8_t)(cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 4)) & 0xff);
        uint32_t off = cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 8));
        microkit_dbg_puts(" ");
        microkit_dbg_puts(names[type]);
        microkit_dbg_puts(" ");
        put_bar_name(bar);
        microkit_dbg_puts("+");
        put_hex(off, 5);
        if (type == 2) { /* notify: multiplier */
            microkit_dbg_puts(" (x");
            microkit_dbg_put32(cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 16)));
            microkit_dbg_puts(")");
        }
    }
    microkit_dbg_puts("\n");
}

/* Move BARs placed in windows back to the addresses the firmware placed them at (unselected devices; the window is used
 * by the next candidate) */
static void unplace_bars(struct pci_device *d)
{
    uint32_t cmd = cfg_read(d->bus, d->dev, d->func, PCI_COMMAND) & 0xffffu;
    cfg_write(d->bus, d->dev, d->func, PCI_COMMAND,
              cmd & ~(uint32_t)(PCI_COMMAND_MEMORY | PCI_COMMAND_MASTER));
    for (int i = 0; i < d->nplaced; i++) {
        uint8_t reg = (uint8_t)(PCI_BAR0 + 4 * d->placed[i].bar);
        cfg_write(d->bus, d->dev, d->func, reg, (uint32_t)d->placed[i].old);
        if (d->placed[i].is64) {
            cfg_write(d->bus, d->dev, d->func, (uint8_t)(reg + 4), (uint32_t)(d->placed[i].old >> 32));
        }
    }
    /* Cloud Hypervisor moves BARs when MSE is enabled, so re-enable decoding only (the firmware state.
     * Bus master stays disabled; the device has been reset) */
    cfg_write(d->bus, d->dev, d->func, PCI_COMMAND, (cmd | PCI_COMMAND_MEMORY) & ~(uint32_t)PCI_COMMAND_MASTER);
    for (int i = 0; i < d->nplaced; i++) {
        if (bar_addr(d, d->placed[i].bar, d->placed[i].is64) != d->placed[i].old) {
            microkit_dbg_puts("pci:   ERROR: the VMM refused to move ");
            put_bar_name(d->placed[i].bar);
            microkit_dbg_puts(" back out of the window\n");
        }
    }
    d->nplaced = 0;
    /* Close the forwarding ranges of the bridges above (so the same window can be used even if the next candidate is
     * behind another bridge) */
    update_bridges(d);
}

/* ---- 2'. Choose the data disk (when there are several virtio-blk or NVMe devices) ----
 *
 * On VMs whose boot disk is the same type as the data disk (Cloud Hypervisor or cloud virtio-blk, AWS Nitro NVMe), PCI
 * information alone cannot tell which is the data disk (the order depends on the VMM and configuration). If they are
 * mixed up, the fs PD would use the boot disk (the fs PD does not use disks without the mark, so nothing is destroyed,
 * but it cannot boot). So, before the drivers, this PD reads each with a minimal driver (waiting for completion without
 * interrupts) and picks the one with the Akatsuki mark (FS_CONFIG_MAGIC in fs_protocol.h) at the start of the data
 * partition (MBR entry 0):
 *   - virtio-blk: virtio 1.x, one queue
 *   - NVMe: identify namespace 1 on the admin queue to get the logical block size, create one I/O queue pair, and read
 * After reading, the device is reset (for NVMe, the controller is disabled), and the driver configures it from scratch.
 * BARs of unselected devices are moved back to the firmware addresses. Queues and read data are placed in PROBE_DMA
 * (PCI_PROBE_DMA_* in meta.py)
 */
#define PROBE_DMA_PADDR ((uint64_t)AKATSUKI_PROBE_DMA_PADDR) /* dma_layout.h */
#define PROBE_DMA_VADDR 0x40400000ul
#define PROBE_DMA_SIZE 0x6000u
#define PROBE_QSIZE 8u
#define PROBE_DESC 0x000u   /* descriptor table (16 bytes x PROBE_QSIZE) */
#define PROBE_AVAIL 0x100u  /* driver area */
#define PROBE_USED 0x200u   /* device area */
#define PROBE_HDR 0x400u    /* request header (16 bytes) */
#define PROBE_STATUS 0x600u /* result (1 byte) */
#define PROBE_DATA 0x800u   /* sector read (512 bytes) */
#define AKATSUKI_DISK_MAGIC "AKATSUKI-CONFIG 1\n" /* FS_CONFIG_MAGIC in fs_protocol.h */

/* virtio 1.x common configuration (4.1.4.3) */
#define VC_DFSELECT 0x00
#define VC_DF 0x04
#define VC_GFSELECT 0x08
#define VC_GF 0x0c
#define VC_STATUS 0x14
#define VC_Q_SELECT 0x16
#define VC_Q_SIZE 0x18
#define VC_Q_MSIX 0x1a
#define VC_Q_ENABLE 0x1c
#define VC_Q_NOFF 0x1e
#define VC_Q_DESC 0x20
#define VC_Q_AVAIL 0x28
#define VC_Q_USED 0x30
#define VIRTIO_PCI_CAP_NOTIFY_CFG 2

struct probe_dev {
    volatile uint8_t *common;
    volatile uint16_t *notify;
};

/* Address in this PD of the location a capability (cfg_type) points to (place_bars placed the BAR in a window). 0 if
 * none */
static volatile uint8_t *probe_cap_addr(const struct pci_device *d, uint8_t cfg_type, uint8_t *cap_out)
{
    for (uint8_t cap = find_cap(d, PCI_CAP_ID_VNDR); cap; cap = find_cap_from(d, PCI_CAP_ID_VNDR, cap)) {
        if ((uint8_t)(cfg_read(d->bus, d->dev, d->func, cap) >> 24) != cfg_type) {
            continue;
        }
        uint8_t bar = (uint8_t)(cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 4)) & 0xff);
        uint32_t off = cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 8));
        for (int i = 0; i < d->nplaced; i++) {
            if (d->placed[i].bar != bar) {
                continue;
            }
            int w = d->placed[i].addr >> 32 ? 1 : 0;
            if (!d->win_vaddr[w]) {
                return 0;
            }
            if (cap_out) {
                *cap_out = cap;
            }
            return (volatile uint8_t *)(d->win_vaddr[w] + (uintptr_t)(d->placed[i].addr - d->win_paddr[w]) + off);
        }
    }
    return 0;
}

static void probe_reset(struct probe_dev *p)
{
    p->common[VC_STATUS] = 0;
    for (int i = 0; i < 1000000 && p->common[VC_STATUS] != 0; i++) {
    }
}

/* Configure the device to use only queue 0. true on success */
static bool probe_setup(const struct pci_device *d, struct probe_dev *p)
{
    uint8_t notify_cap = 0;
    p->common = probe_cap_addr(d, VIRTIO_PCI_CAP_COMMON_CFG, 0);
    volatile uint8_t *notify_base = probe_cap_addr(d, VIRTIO_PCI_CAP_NOTIFY_CFG, &notify_cap);
    if (!p->common || !notify_base) {
        microkit_dbg_puts("pci:   probe: no virtio 1.x registers\n");
        return false;
    }
    uint32_t multiplier = cfg_read(d->bus, d->dev, d->func, (uint8_t)(notify_cap + 16));
    volatile uint32_t *c32 = (volatile uint32_t *)p->common;
    volatile uint16_t *c16 = (volatile uint16_t *)p->common;
    probe_reset(p);
    p->common[VC_STATUS] = 1;     /* ACKNOWLEDGE */
    p->common[VC_STATUS] = 1 | 2; /* DRIVER */
    c32[VC_DFSELECT / 4] = 1;
    if (!(c32[VC_DF / 4] & 1u)) { /* VIRTIO_F_VERSION_1 (bit 32) */
        microkit_dbg_puts("pci:   probe: the device does not offer VERSION_1\n");
        return false;
    }
    c32[VC_GFSELECT / 4] = 0;
    c32[VC_GF / 4] = 0;
    c32[VC_GFSELECT / 4] = 1;
    c32[VC_GF / 4] = 1;
    p->common[VC_STATUS] = 1 | 2 | 8; /* FEATURES_OK */
    if (!(p->common[VC_STATUS] & 8)) {
        microkit_dbg_puts("pci:   probe: the device refused the features\n");
        return false;
    }
    c16[VC_Q_SELECT / 2] = 0;
    uint16_t max = c16[VC_Q_SIZE / 2];
    if (max == 0) {
        return false;
    }
    c16[VC_Q_SIZE / 2] = (uint16_t)(max < PROBE_QSIZE ? max : PROBE_QSIZE);
    c16[VC_Q_MSIX / 2] = 0xffff; /* VIRTIO_MSI_NO_VECTOR (interrupts are not used) */
    /* 64-bit fields are written 32 bits at a time (virtio 1.x 4.1.3.1) */
    const uint8_t q_regs[3] = { VC_Q_DESC, VC_Q_AVAIL, VC_Q_USED };
    const uint64_t q_addrs[3] = { PROBE_DMA_PADDR + PROBE_DESC, PROBE_DMA_PADDR + PROBE_AVAIL,
                                  PROBE_DMA_PADDR + PROBE_USED };
    for (int i = 0; i < 3; i++) {
        c32[q_regs[i] / 4] = (uint32_t)q_addrs[i];
        c32[q_regs[i] / 4 + 1] = (uint32_t)(q_addrs[i] >> 32);
    }
    c16[VC_Q_ENABLE / 2] = 1;
    p->notify = (volatile uint16_t *)(notify_base + (uintptr_t)c16[VC_Q_NOFF / 2] * multiplier);
    p->common[VC_STATUS] = 1 | 2 | 8 | 4; /* DRIVER_OK */
    return true;
}

/* Read one 512-byte sector into PROBE_DATA. true on success */
static bool probe_read(struct probe_dev *p, uint64_t sector, uint16_t *avail_idx)
{
    uint8_t *dma = (uint8_t *)PROBE_DMA_VADDR;
    struct desc {
        uint64_t addr;
        uint32_t len;
        uint16_t flags, next;
    } *desc = (struct desc *)(dma + PROBE_DESC);
    volatile uint16_t *avail = (volatile uint16_t *)(dma + PROBE_AVAIL); /* flags, idx, ring[] */
    volatile uint16_t *used = (volatile uint16_t *)(dma + PROBE_USED);   /* flags, idx, ring[] (8 bytes each) */
    uint32_t *hdr = (uint32_t *)(dma + PROBE_HDR);
    hdr[0] = 0; /* VIRTIO_BLK_T_IN */
    hdr[1] = 0;
    *(uint64_t *)(dma + PROBE_HDR + 8) = sector;
    dma[PROBE_STATUS] = 0xff;
    desc[0] = (struct desc){ PROBE_DMA_PADDR + PROBE_HDR, 16, 1, 1 };       /* NEXT */
    desc[1] = (struct desc){ PROBE_DMA_PADDR + PROBE_DATA, 512, 1 | 2, 2 }; /* NEXT | WRITE */
    desc[2] = (struct desc){ PROBE_DMA_PADDR + PROBE_STATUS, 1, 2, 0 };    /* WRITE */
    uint16_t done = used[1];
    avail[0] = 1; /* VIRTQ_AVAIL_F_NO_INTERRUPT */
    avail[2 + (*avail_idx % PROBE_QSIZE)] = 0;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    avail[1] = ++*avail_idx;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    *p->notify = 0; /* queue 0 */
    for (uint32_t i = 0; i < 200000000u; i++) {
        if (used[1] != done) {
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            return dma[PROBE_STATUS] == 0;
        }
        __builtin_ia32_pause();
    }
    microkit_dbg_puts("pci:   probe: the read did not complete\n");
    return false;
}

/* ---- Minimal NVMe (read only; NVMe 1.x basic mechanisms) ---- */
#define NVME_CAP 0x00
#define NVME_INTMS 0x0c
#define NVME_INTMC 0x10
#define NVME_CC 0x14
#define NVME_CSTS 0x1c
#define NVME_AQA 0x24
#define NVME_ASQ 0x28
#define NVME_ACQ 0x30
#define NVME_DOORBELL 0x1000
#define NVME_CC_EN 1u
#define NVME_CC_IOSQES (6u << 16) /* I/O SQ entries are 64 bytes */
#define NVME_CC_IOCQES (4u << 20) /* I/O CQ entries are 16 bytes */
#define NVME_CSTS_RDY 1u
#define NVME_CSTS_CFS 2u
#define NVME_QSIZE 2u
/* Locations inside PROBE_DMA (queues aligned to 4KiB) */
#define NP_ASQ 0x0000u
#define NP_ACQ 0x1000u
#define NP_IOSQ 0x2000u
#define NP_IOCQ 0x3000u
#define NP_BUF 0x4000u /* identify data and the block read (up to 4KiB) */
#define NVME_LOOPS 400000000u

struct nvme_probe {
    volatile uint8_t *regs;
    uint32_t dstrd;
    uint16_t sq_tail[2], cq_head[2];
    uint8_t phase[2];
    uint16_t cid;
    uint32_t lba_size;
};

static volatile uint32_t *nvme_reg(struct nvme_probe *n, uint32_t off)
{
    return (volatile uint32_t *)(n->regs + off);
}

static bool nvme_wait_ready(struct nvme_probe *n, bool ready)
{
    for (uint32_t i = 0; i < NVME_LOOPS; i++) {
        uint32_t csts = *nvme_reg(n, NVME_CSTS);
        if (csts & NVME_CSTS_CFS) {
            microkit_dbg_puts("pci:   probe: NVMe controller fatal status\n");
            return false;
        }
        if (((csts & NVME_CSTS_RDY) != 0) == ready) {
            return true;
        }
        __builtin_ia32_pause();
    }
    microkit_dbg_puts("pci:   probe: the NVMe controller did not become ");
    microkit_dbg_puts(ready ? "ready\n" : "idle\n");
    return false;
}

static void nvme_doorbell(struct nvme_probe *n, unsigned qid, bool cq, uint16_t value)
{
    *nvme_reg(n, NVME_DOORBELL + (2u * qid + (cq ? 1u : 0u)) * (4u << n->dstrd)) = value;
}

/* Issue one command on qid (0 is admin, 1 is I/O) and wait for completion. true on success (status 0) */
static bool nvme_cmd(struct nvme_probe *n, unsigned qid, uint8_t opcode, uint32_t nsid, uint64_t prp1,
                     uint32_t cdw10, uint32_t cdw11, uint32_t cdw12)
{
    uint8_t *dma = (uint8_t *)PROBE_DMA_VADDR;
    volatile uint32_t *sqe = (volatile uint32_t *)(dma + (qid ? NP_IOSQ : NP_ASQ) + n->sq_tail[qid] * 64u);
    for (unsigned i = 0; i < 16; i++) {
        sqe[i] = 0;
    }
    uint16_t cid = ++n->cid;
    sqe[0] = (uint32_t)opcode | ((uint32_t)cid << 16);
    sqe[1] = nsid;
    sqe[6] = (uint32_t)prp1;
    sqe[7] = (uint32_t)(prp1 >> 32);
    sqe[10] = cdw10;
    sqe[11] = cdw11;
    sqe[12] = cdw12;
    n->sq_tail[qid] = (uint16_t)((n->sq_tail[qid] + 1u) % NVME_QSIZE);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    nvme_doorbell(n, qid, false, n->sq_tail[qid]);
    volatile uint32_t *cqe = (volatile uint32_t *)(dma + (qid ? NP_IOCQ : NP_ACQ) + n->cq_head[qid] * 16u);
    for (uint32_t i = 0; i < NVME_LOOPS; i++) {
        uint32_t dw3 = cqe[3];
        if (((dw3 >> 16) & 1u) == n->phase[qid]) {
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            n->cq_head[qid] = (uint16_t)(n->cq_head[qid] + 1u);
            if (n->cq_head[qid] == NVME_QSIZE) {
                n->cq_head[qid] = 0;
                n->phase[qid] ^= 1u;
            }
            nvme_doorbell(n, qid, true, n->cq_head[qid]);
            uint32_t status = (dw3 >> 17) & 0x7fffu;
            if (status != 0 || (dw3 & 0xffffu) != cid) {
                microkit_dbg_puts("pci:   probe: NVMe command ");
                put_hex(opcode, 2);
                microkit_dbg_puts(" failed, status ");
                put_hex(status, 4);
                microkit_dbg_puts("\n");
                return false;
            }
            return true;
        }
        __builtin_ia32_pause();
    }
    microkit_dbg_puts("pci:   probe: NVMe command ");
    put_hex(opcode, 2);
    microkit_dbg_puts(" did not complete\n");
    return false;
}

/* Enable the controller, identify namespace 1, and create one I/O queue pair. true on success */
static bool nvme_setup(const struct pci_device *d, struct nvme_probe *n)
{
    n->regs = 0;
    for (int i = 0; i < d->nplaced; i++) {
        if (d->placed[i].bar == 0) {
            int w = d->placed[i].addr >> 32 ? 1 : 0;
            if (d->win_vaddr[w]) {
                n->regs = (volatile uint8_t *)(d->win_vaddr[w] + (uintptr_t)(d->placed[i].addr - d->win_paddr[w]));
            }
        }
    }
    if (!n->regs) {
        microkit_dbg_puts("pci:   probe: the NVMe BAR0 is not in a window mapped for it\n");
        return false;
    }
    uint32_t cap_hi = *nvme_reg(n, NVME_CAP + 4);
    n->dstrd = cap_hi & 0xfu;
    for (int q = 0; q < 2; q++) {
        n->sq_tail[q] = 0;
        n->cq_head[q] = 0;
        n->phase[q] = 1;
    }
    n->cid = 0;
    /* Disable it, then configure the admin queues and enable */
    *nvme_reg(n, NVME_CC) = 0;
    if (!nvme_wait_ready(n, false)) {
        return false;
    }
    *nvme_reg(n, NVME_AQA) = ((NVME_QSIZE - 1u) << 16) | (NVME_QSIZE - 1u);
    *nvme_reg(n, NVME_ASQ) = (uint32_t)(PROBE_DMA_PADDR + NP_ASQ);
    *nvme_reg(n, NVME_ASQ + 4) = (uint32_t)((PROBE_DMA_PADDR + NP_ASQ) >> 32);
    *nvme_reg(n, NVME_ACQ) = (uint32_t)(PROBE_DMA_PADDR + NP_ACQ);
    *nvme_reg(n, NVME_ACQ + 4) = (uint32_t)((PROBE_DMA_PADDR + NP_ACQ) >> 32);
    *nvme_reg(n, NVME_CC) = NVME_CC_IOSQES | NVME_CC_IOCQES | NVME_CC_EN;
    if (!nvme_wait_ready(n, true)) {
        return false;
    }
    *nvme_reg(n, NVME_INTMS) = 0xffffffffu; /* mask INTx and MSI (interrupts are not used) */
    /* Identify (namespace 1): logical block size (LBADS of the LBA format FLBAS points to) */
    if (!nvme_cmd(n, 0, 0x06, 1, PROBE_DMA_PADDR + NP_BUF, 0, 0, 0)) {
        return false;
    }
    const uint8_t *id = (const uint8_t *)PROBE_DMA_VADDR + NP_BUF;
    uint8_t lbads = id[128 + 4u * (id[26] & 0xfu) + 2];
    if (lbads < 9 || lbads > 12) {
        microkit_dbg_puts("pci:   probe: unsupported NVMe block size\n");
        return false;
    }
    n->lba_size = 1u << lbads;
    /* I/O CQ and SQ (number 1; physically contiguous, no interrupts) */
    if (!nvme_cmd(n, 0, 0x05, 0, PROBE_DMA_PADDR + NP_IOCQ, ((NVME_QSIZE - 1u) << 16) | 1u, 1u, 0) ||
        !nvme_cmd(n, 0, 0x01, 0, PROBE_DMA_PADDR + NP_IOSQ, ((NVME_QSIZE - 1u) << 16) | 1u, (1u << 16) | 1u, 0)) {
        return false;
    }
    return true;
}

/* Read the logical block containing a 512-byte sector (the MBR unit), and return the sector's location in *out */
static bool nvme_read_sector(struct nvme_probe *n, uint64_t sector, const uint8_t **out)
{
    uint64_t byte = sector * 512u;
    uint64_t lba = byte / n->lba_size;
    if (!nvme_cmd(n, 1, 0x02, 1, PROBE_DMA_PADDR + NP_BUF, (uint32_t)lba, (uint32_t)(lba >> 32), 0)) {
        return false;
    }
    *out = (const uint8_t *)PROBE_DMA_VADDR + NP_BUF + (byte % n->lba_size);
    return true;
}

static void nvme_stop(struct nvme_probe *n)
{
    if (n->regs) {
        /* Unmask the interrupts before disabling (so the INTx driver can receive interrupts) */
        *nvme_reg(n, NVME_INTMC) = 0xffffffffu;
        *nvme_reg(n, NVME_CC) = 0;
        nvme_wait_ready(n, false);
    }
}

/* ---- Looking for the mark (shared by virtio-blk and NVMe) ---- */

struct probe {
    bool nvme;
    struct probe_dev v; /* virtio-blk */
    uint16_t avail_idx;
    struct nvme_probe n;
};

static bool probe_read_sector(struct probe *p, uint64_t sector, const uint8_t **out)
{
    if (p->nvme) {
        return nvme_read_sector(&p->n, sector, out);
    }
    if (!probe_read(&p->v, sector, &p->avail_idx)) {
        return false;
    }
    *out = (const uint8_t *)PROBE_DMA_VADDR + PROBE_DATA;
    return true;
}

static void probe_clear(void)
{
    for (unsigned i = 0; i < PROBE_DMA_SIZE; i++) {
        ((volatile uint8_t *)PROBE_DMA_VADDR)[i] = 0;
    }
}

/* Whether the Akatsuki mark is at the start of the data partition (MBR entry 0) */
static bool probe_marked(struct pci_device *d)
{
    struct probe p = { .nvme = !d->virtio };
    p.v.common = 0;
    p.n.regs = 0;
    bool marked = false;
    const uint8_t *data;
    probe_clear();
    bool ready = p.nvme ? nvme_setup(d, &p.n) : probe_setup(d, &p.v);
    if (ready && probe_read_sector(&p, 0, &data) && data[510] == 0x55 && data[511] == 0xaa) {
        uint32_t start = (uint32_t)data[454] | (uint32_t)data[455] << 8 | (uint32_t)data[456] << 16 |
                         (uint32_t)data[457] << 24;
        if (start != 0 && probe_read_sector(&p, start, &data)) {
            const char *m = AKATSUKI_DISK_MAGIC;
            marked = true;
            for (unsigned k = 0; m[k]; k++) {
                if (data[k] != (uint8_t)m[k]) {
                    marked = false;
                    break;
                }
            }
        }
    }
    if (p.nvme) {
        nvme_stop(&p.n);
    } else if (p.v.common) {
        probe_reset(&p.v);
    }
    probe_clear();
    return marked;
}

/*
 * If there are several candidates, pick the one with the mark and leave its BARs in the window. If none has the mark,
 * use the first candidate (the fs PD detects the missing mark, and Akatsuki powers off without booting; fs_protocol.h).
 * Returns the same as place_bars
 */
static bool choose_data_disk(struct pci_device *d)
{
    microkit_dbg_puts("pci:   ");
    put_hex(d->ncand, 1);
    microkit_dbg_puts(" candidates; looking for the Akatsuki data disk (the mark at the start of partition 0)\n");
    for (uint8_t k = 0; k < d->ncand; k++) {
        d->bus = d->cand_bus[k];
        d->dev = d->cand_dev[k];
        d->func = d->cand_func[k];
        d->bridge = d->cand_bridge[k];
        microkit_dbg_puts("pci:   candidate ");
        put_bdf(d->bus, d->dev, d->func);
        microkit_dbg_puts("\n");
        if (!place_bars(d)) {
            unplace_bars(d);
            continue;
        }
        bool marked = probe_marked(d);
        microkit_dbg_puts(marked ? "pci:   -> the Akatsuki data disk; using it\n" : "pci:   -> no Akatsuki mark; skipping it\n");
        if (marked) {
            return true;
        }
        unplace_bars(d);
    }
    microkit_dbg_puts("pci:   ERROR: no candidate has the Akatsuki mark; using the first one (Akatsuki will not use it)\n");
    d->bus = d->cand_bus[0];
    d->dev = d->cand_dev[0];
    d->func = d->cand_func[0];
    d->bridge = d->cand_bridge[0];
    return place_bars(d);
}

/* ---- 3. Interrupts ---- */

#if defined(AKATSUKI_IRQ_MSIX)
/* ---- 3'. MSI-X (IRQ_MODE=msix) ----
 *
 * Instead of relying on the chipset's INTx routing, make the device send interrupts as messages (writes to the local
 * APIC). Entry 0 of the MSI-X table gets the destination (CPU 0's local APIC, 0xFEE00000) and data (seL4 vector + 0x30;
 * IRQ_OFFSET in seL4's sel4/arch/constants.h), and the other entries stay masked (the reset default). The virtio queue
 * vectors are set to 0 by the driver (virtio_pci.c). NVMe queues use vector 0 to begin with */
#define MSIX_CTRL_ENABLE 0x8000
#define MSIX_CTRL_FUNC_MASK 0x4000
#define SEL4_IRQ_OFFSET 0x30
#define LAPIC_MSI_ADDR 0xFEE00000u

static bool setup_msix(struct pci_device *d)
{
    uint8_t cap = find_cap(d, PCI_CAP_ID_MSIX);
    if (!cap) {
        microkit_dbg_puts("pci:   ERROR: no MSI-X capability (build with IRQ_MODE=intx)\n");
        return false;
    }
    uint16_t ctrl = (uint16_t)(cfg_read(d->bus, d->dev, d->func, cap) >> 16);
    uint32_t table = cfg_read(d->bus, d->dev, d->func, (uint8_t)(cap + 4));
    uint8_t bir = table & 7u;
    uint32_t off = table & ~7u;

    /* place_bars placed the BAR holding the table in a window. Which window */
    uint64_t table_bar = 0;
    for (int i = 0; i < d->nplaced; i++) {
        if (d->placed[i].bar == bir) {
            table_bar = d->placed[i].addr;
        }
    }
    int w = table_bar >> 32 ? 1 : 0;
    if (!table_bar || !d->win_vaddr[w] || table_bar + off + 16 > d->win_paddr[w] + d->win_size[w]) {
        microkit_dbg_puts("pci:   ERROR: the MSI-X table is not in the window mapped for it (meta.py)\n");
        return false;
    }
    volatile uint32_t *entry = (volatile uint32_t *)(d->win_vaddr[w] + (uintptr_t)(table_bar - d->win_paddr[w]) + off);

    /* Mask the whole function while rewriting */
    cfg_write16(d->bus, d->dev, d->func, (uint8_t)(cap + 2), (uint16_t)(ctrl | MSIX_CTRL_ENABLE | MSIX_CTRL_FUNC_MASK));
    entry[0] = LAPIC_MSI_ADDR;                      /* destination: CPU 0 (physical destination, fixed delivery) */
    entry[1] = 0;
    entry[2] = (uint32_t)d->msi_vector + SEL4_IRQ_OFFSET;
    entry[3] = 0;                                   /* unmask */
    cfg_write16(d->bus, d->dev, d->func, (uint8_t)(cap + 2),
                (uint16_t)((ctrl | MSIX_CTRL_ENABLE) & ~MSIX_CTRL_FUNC_MASK));
    /* MSI is a bus master write. Disable INTx */
    uint32_t cmd = cfg_read(d->bus, d->dev, d->func, PCI_COMMAND) & 0xffffu;
    cfg_write(d->bus, d->dev, d->func, PCI_COMMAND,
              cmd | PCI_COMMAND_MEMORY | PCI_COMMAND_MASTER | PCI_COMMAND_INTX_DISABLE);

    microkit_dbg_puts("pci:   MSI-X: table in BAR");
    microkit_dbg_puts((const char[]){ (char)('0' + bir), '\0' });
    microkit_dbg_puts(" at ");
    put_addr(table_bar + off);
    microkit_dbg_puts(", ");
    put_hex((ctrl & 0x7ffu) + 1u, 4);
    microkit_dbg_puts(" vectors; entry 0 -> CPU vector ");
    put_hex((uint32_t)d->msi_vector + SEL4_IRQ_OFFSET, 2);
    microkit_dbg_puts(" (seL4 MSI vector ");
    put_hex(d->msi_vector, 2);
    microkit_dbg_puts(")\n");
    return true;
}
#endif

/* Identify a known chipset (0 if none) */
static const struct chipset *detect_chipset(void)
{
    for (unsigned i = 0; i < NCHIPSETS; i++) {
        const struct chipset *c = &CHIPSETS[i];
        if (cfg_read(0, c->isa_dev, c->isa_func, PCI_VENDOR) == c->isa_id) {
            return c;
        }
    }
    return 0;
}

static void route_irq(struct pci_device *d, const struct chipset *cs, uint8_t pirq_owner[4])
{
    if (d->isa_irq == 0) {
        microkit_dbg_puts("pci:   no interrupt (the driver polls)\n");
        return;
    }
    uint8_t pin = (uint8_t)((cfg_read(d->bus, d->dev, d->func, PCI_INTERRUPT) >> 8) & 0xff);
    if (pin == 0) {
        microkit_dbg_puts("pci:   no INTx pin\n");
        return;
    }
    if (!cs || d->bus != 0) {
        microkit_dbg_puts("pci:   cannot route INTx (unknown chipset, or behind a bridge); keeping the firmware routing\n");
        return;
    }
    unsigned pirq = (d->dev + (pin - 1u) + cs->pirq_addend) % 4u; /* index of the PIRQ for that chipset */
    char pirq_name = (char)(cs->pirq_first + pirq);
    if (pirq_owner[pirq] && pirq_owner[pirq] != d->isa_irq) {
        microkit_dbg_puts("pci:   ERROR: PIRQ ");
        microkit_dbg_puts((const char[]){ pirq_name, '\0' });
        microkit_dbg_puts(" is shared with another device that needs a different IRQ; move one of them to another slot\n");
        return;
    }
    pirq_owner[pirq] = d->isa_irq;
    /* bit 7 = 0: route to the ISA IRQ */
    cfg_write8(0, cs->isa_dev, cs->isa_func, (uint8_t)(cs->pirq_reg + pirq), d->isa_irq);
    /* Also set the interrupt line register (informational only) */
    cfg_write8(d->bus, d->dev, d->func, PCI_INTERRUPT, d->isa_irq);
    microkit_dbg_puts("pci:   INT");
    microkit_dbg_puts((const char[]){ (char)('A' + pin - 1), '\0' });
    microkit_dbg_puts(" -> PIRQ ");
    microkit_dbg_puts((const char[]){ pirq_name, '\0' });
    microkit_dbg_puts(" -> IOAPIC pin ");
    put_hex(d->isa_irq, 2);
    microkit_dbg_puts("\n");
}

void init(void)
{
    /* Runs before the drivers' init (higher priority than the drivers) */
    enumerate();
    const struct chipset *cs = detect_chipset();
    microkit_dbg_puts("pci: chipset: ");
    microkit_dbg_puts(cs ? cs->name : "unknown (INTx routing and the ACPI PM I/O are left as the firmware set them)");
    microkit_dbg_puts(", host bridge id ");
    put_hex(cfg_read(0, 0, 0, PCI_VENDOR), 8);
    microkit_dbg_puts("\n");
    uint8_t pirq_owner[4] = { 0 };
    for (unsigned i = 0; i < NDEVICES; i++) {
        struct pci_device *d = &DEVICES[i];
        microkit_dbg_puts("pci: ");
        microkit_dbg_puts(d->name);
        if (!d->found) {
            microkit_dbg_puts(": not found\n");
            continue;
        }
        microkit_dbg_puts(" found at ");
        put_bdf(d->bus, d->dev, d->func);
        microkit_dbg_puts(" (the driver expects ");
        put_bdf(0, d->exp_dev, 0);
        microkit_dbg_puts("), id ");
        put_hex(cfg_read(d->bus, d->dev, d->func, PCI_VENDOR), 8);
        microkit_dbg_puts("\n");
        bool placed;
        if (d->pick_marked_disk && d->ncand > 1) {
            placed = choose_data_disk(d);
        } else {
            placed = place_bars(d);
        }
        if (!placed) {
            microkit_dbg_puts("pci:   ERROR: the driver cannot use this device\n");
            continue;
        }
        if (d->virtio) {
            log_virtio_caps(d);
        }
#if defined(AKATSUKI_IRQ_MSIX)
        if (d->msi_vector) {
            if (!setup_msix(d)) {
                microkit_dbg_puts("pci:   ERROR: the driver will not get interrupts\n");
            }
            continue;
        }
#endif
        route_irq(d, cs, pirq_owner);
    }
    if (cs) {
        /* Set the ACPI PM I/O ports to 0x600 and enable decoding (used by the power PD) */
        uint32_t pmbase = cfg_read(0, cs->pm_dev, cs->pm_func, cs->pmbase_reg) & 0xffc0u;
        if (pmbase != AKATSUKI_PMBASE) {
            cfg_write(0, cs->pm_dev, cs->pm_func, cs->pmbase_reg, AKATSUKI_PMBASE | 1u);
        }
        uint8_t en_off = cs->pm_enable_reg;
        uint32_t en = (cfg_read(0, cs->pm_dev, cs->pm_func, en_off) >> (8 * (en_off & 3))) & 0xffu;
        if (!(en & cs->pm_enable_bit)) {
            cfg_write8(0, cs->pm_dev, cs->pm_func, en_off, (uint8_t)(en | cs->pm_enable_bit));
        }
        microkit_dbg_puts("pci: ACPI PM I/O at ");
        put_hex(cfg_read(0, cs->pm_dev, cs->pm_func, cs->pmbase_reg) & 0xffc0u, 4);
        microkit_dbg_puts(" (firmware ");
        put_hex(pmbase, 4);
        microkit_dbg_puts(")\n");
    }
    microkit_dbg_puts("pci: ready\n");
}

/* ---- 4. Configuration space reads and writes from drivers ---- */

static struct pci_device *device_of(microkit_channel ch)
{
    for (unsigned i = 0; i < NDEVICES; i++) {
        if (DEVICES[i].ch == ch) {
            return &DEVICES[i];
        }
    }
    return 0;
}

/*
 * Remap an address written by a driver to the address of the found device. Writes outside the driver's expected slot,
 * or to BAR registers (assigned by this PD), are not passed through (false)
 */
static bool translate(struct pci_device *d, uint32_t addr, bool write, uint32_t *out)
{
    if (!d || !d->found || !(addr & 0x80000000u)) {
        return false;
    }
    uint8_t bus = (addr >> 16) & 0xff, dev = (addr >> 11) & 0x1f, func = (addr >> 8) & 7;
    uint8_t reg = addr & 0xfc;
    if (bus != 0 || dev != d->exp_dev || func != 0) {
        return false;
    }
    if (write && reg >= PCI_BAR0 && reg < PCI_BAR0 + 24) {
        return false;
    }
    *out = cfg_addr(d->bus, d->dev, d->func, reg);
    return true;
}

static seL4_Word data_io(bool write, seL4_Word port, seL4_Word size, seL4_Word value)
{
    switch (size) {
    case 1:
        if (write) {
            microkit_x86_ioport_write_8(PCI_IOPORT, port, value);
            return 0;
        }
        return microkit_x86_ioport_read_8(PCI_IOPORT, port);
    case 2:
        if (write) {
            microkit_x86_ioport_write_16(PCI_IOPORT, port, value);
            return 0;
        }
        return microkit_x86_ioport_read_16(PCI_IOPORT, port);
    default:
        if (write) {
            microkit_x86_ioport_write_32(PCI_IOPORT, port, value);
            return 0;
        }
        return microkit_x86_ioport_read_32(PCI_IOPORT, port);
    }
}

microkit_msginfo protected(microkit_channel ch, microkit_msginfo msginfo)
{
    (void)msginfo;
    bool write = microkit_mr_get(0) == 1;
    seL4_Word port = microkit_mr_get(1);
    seL4_Word size = microkit_mr_get(2);
    seL4_Word value = microkit_mr_get(3);
    seL4_Word result = ~(seL4_Word)0;

    if (ch < MAX_CH && (size == 1 || size == 2 || size == 4)) {
        if (port == PCI_ADDR_PORT && size == 4) {
            if (write) {
                latched_addr[ch] = (uint32_t)value;
                result = 0;
            } else {
                result = latched_addr[ch];
            }
        } else if (port >= PCI_DATA_PORT && port + size <= PCI_DATA_PORT + 4) {
            uint32_t real;
            if (translate(device_of(ch), latched_addr[ch], write, &real)) {
                microkit_x86_ioport_write_32(PCI_IOPORT, PCI_ADDR_PORT, real);
                result = data_io(write, port, size, value);
            } else if (write) {
                result = 0; /* writes not passed through are discarded */
            } else {
                result = size == 4 ? 0xffffffffu : size == 2 ? 0xffffu : 0xffu; /* value when there is no device */
            }
        }
    }
    microkit_mr_set(0, result);
    return microkit_msginfo_new(0, 1);
}

void notified(microkit_channel ch)
{
    (void)ch;
}
