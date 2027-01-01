/*
 * virtio PCI transport (the virtio_transport_* functions used by sDDF's virtio drivers; docs/spec.md §12.7)
 *
 * Replaces sDDF's virtio/transport/pci.c (Copyright 2025, UNSW, BSD-2-Clause). The sDDF one hard-codes QEMU's layout:
 * it expects the register BAR at 0x60000000, with common at +0, ISR at +0x1000, device at +0x2000, notify at +0x3000
 * (QEMU's virtio modern BAR layout), and transitional device IDs (virtio-net is 0x1000). Cloud Hypervisor puts all of
 * them at other offsets within BAR0 (common +0, ISR +0x2000, device +0x4000, notify +0x6000), with modern IDs (0x1040 +
 * type).
 *
 * Here, following the virtio 1.x rules (4.1.4 Virtio Structure PCI Capabilities), the BAR and offset of each structure
 * are read from the capabilities in PCI configuration space. The pci PD (pcipd.c) placed the BARs inside this device's
 * window (VIRTIO_WINDOW_SIZE bytes of physical address, all the same size), so the capability offset is added to the
 * low bits of the BAR register value (the position within the window), and accessed through the window address visible
 * to this PD (VIRTIO_WINDOW_VADDR; must match meta.py).
 *
 * Configuration space is accessed with the slot the driver hard-codes (pci_bus / pci_dev / pci_func of device_handle).
 * I/O port operations become PPCs to the pci PD via pci_redirect.h, and the pci PD remaps them to the device it found.
 *
 * With MSI-X (enabled by the pci PD; IRQ_MODE=msix), MSI-X vector 0 is set for each queue, and the ISR is not read;
 * instead it answers "queue changed" (the ISR is not used with MSI-X). The rng PD's device (polling) stays on INTx.
 */
#include <stdbool.h>
#include <stdint.h>
#include <microkit.h>
#include <sddf/util/printf.h>
#include <sddf/virtio/transport/common.h>
#include <sddf/virtio/transport/pci.h>
#include <sddf/resources/device.h>

/* Must match VIRTIO_WINDOW_VADDR / VIRTIO_WINDOW_SIZE in meta.py and WIN in pcipd.c.
 * Two windows: one for 32-bit BARs (below 4GiB) and one for 64-bit BARs (above 4GiB) */
#define VIRTIO_WINDOW_VADDR 0x60000000ul
#define VIRTIO_WINDOW64_VADDR 0x60100000ul
#define VIRTIO_WINDOW_SIZE 0x100000ul

#define PCI_ADDR_PORT_ID 1
#define PCI_ADDR_PORT_ADDR 0xCF8
#define PCI_DATA_PORT_ID 2
#define PCI_DATA_PORT_ADDR 0xCFC

#define PCI_VENDOR 0x00
#define PCI_COMMAND 0x04
#define PCI_BAR0 0x10
#define PCI_CAP_PTR 0x34
#define PCI_STATUS_CAP_LIST 0x10
#define PCI_CAP_ID_MSIX 0x11
#define MSIX_CTRL_ENABLE (1u << 15)
#define VIRTIO_PCI_MODERN_ID_BASE 0x1040

/* ---- PCI configuration space (I/O ports; become PPCs to the pci PD via pci_redirect.h) ---- */

uint32_t pci_compute_port_address(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off)
{
    return BIT(31) | ((uint32_t)bus << 16) | ((uint32_t)dev << 11) | ((uint32_t)func << 8) | (off & 0xFC);
}

uint32_t pci_x86_read_32(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off)
{
    microkit_x86_ioport_write_32(PCI_ADDR_PORT_ID, PCI_ADDR_PORT_ADDR, pci_compute_port_address(bus, dev, func, off));
    return microkit_x86_ioport_read_32(PCI_DATA_PORT_ID, PCI_DATA_PORT_ADDR);
}

void pci_x86_write_8(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint8_t data)
{
    microkit_x86_ioport_write_32(PCI_ADDR_PORT_ID, PCI_ADDR_PORT_ADDR, pci_compute_port_address(bus, dev, func, off));
    microkit_x86_ioport_write_8(PCI_DATA_PORT_ID, PCI_DATA_PORT_ADDR + (off & 3), data);
}

void pci_x86_write_16(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint16_t data)
{
    microkit_x86_ioport_write_32(PCI_ADDR_PORT_ID, PCI_ADDR_PORT_ADDR, pci_compute_port_address(bus, dev, func, off));
    microkit_x86_ioport_write_16(PCI_DATA_PORT_ID, PCI_DATA_PORT_ADDR + (off & 2), data);
}

void pci_x86_write_32(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off, uint32_t data)
{
    microkit_x86_ioport_write_32(PCI_ADDR_PORT_ID, PCI_ADDR_PORT_ADDR, pci_compute_port_address(bus, dev, func, off));
    microkit_x86_ioport_write_32(PCI_DATA_PORT_ID, PCI_DATA_PORT_ADDR, data);
}

/* ---- Structure locations (found in probe; one PD handles only one device) ---- */

static virtio_pci_common_cfg_t *common_cfg;
static volatile uint8_t *isr_cfg;
static void *device_cfg;
static volatile uint8_t *notify_base;
static uint32_t notify_multiplier;
/* Per-queue notify address offset (virtio_transport_queue_notify) */
#define NOTIFY_OFF_CACHE 16
static uint16_t notify_off_cache[NOTIFY_OFF_CACHE];
static uint32_t notify_off_known; /* if bit i is set, notify_off_cache[i] has been read */
static bool msix;
static uint32_t device_type; /* virtio device type (1: net, 2: blk, 4: rng) */
/* Features written by the driver (select 0, 1). Cloud Hypervisor returns 0 when driver_feature is read back, so
 * remember the written value */
static uint32_t driver_features_written[2];

static uint32_t cfg_read(virtio_device_handle_t *h, uint8_t off)
{
    return pci_x86_read_32(h->pci_bus, h->pci_dev, h->pci_func, off);
}

/* Transitional ID (virtio 1.x 4.1.2.1). 0 for unknown types */
static uint16_t transitional_id(uint32_t type)
{
    switch (type) {
    case 1: return 0x1000; /* net */
    case 2: return 0x1001; /* block */
    case 3: return 0x1003; /* console */
    case 4: return 0x1005; /* entropy */
    default: return 0;
    }
}

static const char *cfg_name(uint8_t type)
{
    switch (type) {
    case VIRTIO_PCI_CAP_COMMON_CFG: return "common";
    case VIRTIO_PCI_CAP_NOTIFY_CFG: return "notify";
    case VIRTIO_PCI_CAP_ISR_CFG: return "isr";
    default: return "device";
    }
}

/* Address in this PD of the structure a capability (bar, offset, length) points to. 0 if outside the window */
static void *structure_vaddr(virtio_device_handle_t *h, uint8_t type, uint8_t bar, uint32_t offset, uint32_t length)
{
    if (bar >= 6) {
        return 0;
    }
    uint32_t lo = cfg_read(h, (uint8_t)(PCI_BAR0 + 4 * bar));
    uint32_t hi = (lo & 0x7u) == 0x4u && bar < 5 ? cfg_read(h, (uint8_t)(PCI_BAR0 + 4 * bar + 4)) : 0;
    uint64_t in_window = (lo & ~0xfu) & (VIRTIO_WINDOW_SIZE - 1);
    if ((lo & 1u) || in_window + offset + length > VIRTIO_WINDOW_SIZE) {
        sddf_printf("VIRTIO|ERR: %s structure (BAR%u at 0x%x%08x + 0x%x, 0x%x bytes) is outside the window "
                    "the pci PD set up\n", cfg_name(type), bar, hi, lo & ~0xfu, offset, length);
        return 0;
    }
    return (void *)((hi ? VIRTIO_WINDOW64_VADDR : VIRTIO_WINDOW_VADDR) + in_window + offset);
}

static bool find_msix_enabled(virtio_device_handle_t *h)
{
    for (uint8_t off = (uint8_t)(cfg_read(h, PCI_CAP_PTR) & 0xfc), guard = 0; off && guard < 48; guard++) {
        uint32_t v = cfg_read(h, off);
        if ((v & 0xff) == PCI_CAP_ID_MSIX) {
            return ((v >> 16) & MSIX_CTRL_ENABLE) != 0;
        }
        off = (uint8_t)((v >> 8) & 0xfc);
    }
    return false;
}

bool virtio_transport_probe(device_resources_t *device_resources, virtio_device_handle_t *h, uint32_t device_id)
{
    (void)device_resources;
    device_type = device_id;
    uint32_t id = cfg_read(h, PCI_VENDOR);
    uint16_t vendor = id & 0xffff, device = id >> 16;
    if (vendor != VIRTIO_PCI_VEN_ID ||
        (device != VIRTIO_PCI_MODERN_ID_BASE + device_id && device != transitional_id(device_id))) {
        LOG_VIRTIO_ERR("PCI device @ %u:%u.%u is 0x%04x:0x%04x, not a virtio device of type %u\n", h->pci_bus,
                       h->pci_dev, h->pci_func, vendor, device, device_id);
        return false;
    }
    if (!((cfg_read(h, PCI_COMMAND) >> 16) & PCI_STATUS_CAP_LIST)) {
        LOG_VIRTIO_ERR("virtio device without capabilities (legacy only); not supported\n");
        return false;
    }

    common_cfg = 0;
    isr_cfg = 0;
    device_cfg = 0;
    notify_base = 0;
    notify_multiplier = 0;
    notify_off_known = 0;
    uint8_t off = (uint8_t)(cfg_read(h, PCI_CAP_PTR) & 0xfc);
    for (int guard = 0; off && guard < 48; guard++) {
        uint32_t v0 = cfg_read(h, off);
        uint8_t next = (uint8_t)((v0 >> 8) & 0xfc);
        if ((v0 & 0xff) == PCI_CAP_ID_VNDR) {
            uint8_t type = (uint8_t)(v0 >> 24);
            uint8_t bar = (uint8_t)(cfg_read(h, (uint8_t)(off + 4)) & 0xff);
            uint32_t offset = cfg_read(h, (uint8_t)(off + 8));
            uint32_t length = cfg_read(h, (uint8_t)(off + 12));
            /* If there are several of the same type, use the first (in the device's preferred order) (4.1.4) */
            switch (type) {
            case VIRTIO_PCI_CAP_COMMON_CFG:
                if (!common_cfg) {
                    common_cfg = structure_vaddr(h, type, bar, offset, length);
                }
                break;
            case VIRTIO_PCI_CAP_NOTIFY_CFG:
                if (!notify_base) {
                    notify_base = structure_vaddr(h, type, bar, offset, length);
                    notify_multiplier = cfg_read(h, (uint8_t)(off + 16));
                }
                break;
            case VIRTIO_PCI_CAP_ISR_CFG:
                if (!isr_cfg) {
                    isr_cfg = structure_vaddr(h, type, bar, offset, length);
                }
                break;
            case VIRTIO_PCI_CAP_DEVICE_CFG:
                if (!device_cfg) {
                    device_cfg = structure_vaddr(h, type, bar, offset, length);
                }
                break;
            default:
                break;
            }
        }
        off = next;
    }
    if (!common_cfg || !notify_base || !isr_cfg) {
        LOG_VIRTIO_ERR("PCI device @ %u:%u.%u: missing virtio structures (common %p, notify %p, isr %p)\n",
                       h->pci_bus, h->pci_dev, h->pci_func, (void *)common_cfg, (void *)notify_base, (void *)isr_cfg);
        return false;
    }
    msix = find_msix_enabled(h);
    /*
     * The locations are printed by the pci PD ("pci:   virtio: common BAR0+0x0, ..."). Not printed here: sDDF's net
     * driver has a small MCS budget (100µs every 400µs), and on KVM every character exits the VM, so the budget runs
     * out while writing a long line and other PDs' output gets mixed into the middle of it. Define
     * AKATSUKI_VIRTIO_VERBOSE when investigating
     */
#ifdef AKATSUKI_VIRTIO_VERBOSE
    sddf_printf("VIRTIO|INFO: device 0x%04x: common +0x%lx, notify +0x%lx (x%u), isr +0x%lx, device +0x%lx in the "
                "window; interrupts by %s\n", device, (uintptr_t)common_cfg - VIRTIO_WINDOW_VADDR,
                (uintptr_t)notify_base - VIRTIO_WINDOW_VADDR, notify_multiplier,
                (uintptr_t)isr_cfg - VIRTIO_WINDOW_VADDR,
                device_cfg ? (uintptr_t)device_cfg - VIRTIO_WINDOW_VADDR : 0, msix ? "MSI-X (vector 0)" : "INTx");
#else
    (void)device;
    (void)msix;
#endif
    return true;
}

void *virtio_transport_get_device_config(virtio_device_handle_t *h)
{
    (void)h;
    return device_cfg;
}

/*
 * The virtio rules (3.1.1) say the driver writes status bits cumulatively (adding ACKNOWLEDGE, DRIVER, FEATURES_OK,
 * DRIVER_OK in order). sDDF's virtio-net and virtio-blk drivers overwrite one bit at a time
 * (ending with only DRIVER_OK). QEMU still works with that, but Cloud Hypervisor starts the device only when the status
 * has exactly those four bits, so it does not work. So anything other than 0 (reset) is ORed into the current value
 */
void virtio_transport_set_status(virtio_device_handle_t *h, uint8_t status)
{
    (void)h;
    uint8_t before = common_cfg->device_status;
    common_cfg->device_status = status ? (uint8_t)(before | status) : 0;
    /* When FEATURES_OK is set, print VERSION_1 among the negotiated features (virtio 1.x negotiation; confirms the sDDF
     * driver fix). Not printed for the net driver, whose small MCS budget cuts lines in the middle (same reason as the
     * probe output above) */
    if ((status & VIRTIO_DEVICE_STATUS_FEATURES_OK) && !(before & VIRTIO_DEVICE_STATUS_FEATURES_OK) &&
        device_type != 1) {
        bool v1 = (driver_features_written[1] & 1u) != 0;
        sddf_printf("VIRTIO|INFO: type %u: VERSION_1 %s, features %s\n", (unsigned)device_type,
                    v1 ? "accepted" : "NOT accepted",
                    (common_cfg->device_status & VIRTIO_DEVICE_STATUS_FEATURES_OK) ? "ok" : "refused");
    }
}

uint8_t virtio_transport_get_status(virtio_device_handle_t *h)
{
    (void)h;
    return common_cfg->device_status;
}

uint32_t virtio_transport_get_device_features(virtio_device_handle_t *h, uint32_t select)
{
    (void)h;
    common_cfg->device_feature_select = select;
    return common_cfg->device_feature;
}

uint32_t virtio_transport_get_driver_features(virtio_device_handle_t *h, uint32_t select)
{
    (void)h;
    /* Cloud Hypervisor returns 0 when driver_feature is read back, so return the written value */
    return select < 2 ? driver_features_written[select] : 0;
}

void virtio_transport_set_driver_features(virtio_device_handle_t *h, uint32_t select, uint32_t driver_features)
{
    (void)h;
    common_cfg->driver_feature_select = select;
    common_cfg->driver_feature = driver_features;
    if (select < 2) {
        driver_features_written[select] = driver_features;
    }
}

uint16_t virtio_transport_queue_get_capacity(virtio_device_handle_t *h, uint32_t select)
{
    (void)h;
    common_cfg->queue_select = select;
    return common_cfg->queue_size;
}

bool virtio_transport_queue_setup(virtio_device_handle_t *h, uint32_t select, uint16_t size, uint64_t desc,
                                  uint64_t driver, uint64_t device)
{
    uint16_t hw_max_capacity = virtio_transport_queue_get_capacity(h, select);
    if (size > hw_max_capacity) {
        LOG_VIRTIO_ERR("Requested queue size %u is larger than host's max %u!\n", size, hw_max_capacity);
        return false;
    }
    common_cfg->queue_select = select;
    if (msix) {
        /* Report queue changes to MSI-X table entry 0 (after reset it is "no vector") */
        common_cfg->queue_msix_vector = 0;
        if (common_cfg->queue_msix_vector != 0) {
            sddf_printf("VIRTIO|ERROR: queue %u: the device refused MSI-X vector 0\n", (unsigned)select);
        }
    }
    common_cfg->queue_size = size;
    common_cfg->queue_desc = desc;
    common_cfg->queue_driver = driver;
    common_cfg->queue_device = device;
    common_cfg->queue_enable = 1;
    return true;
}

/*
 * Per-queue notify address offset (queue_notify_off; a fixed value per queue). Read only the first time (2026-12-24).
 * Previously every notify wrote queue_select and read queue_notify_off. Each common configuration access
 * exits to the VMM (QEMU user space), but a notify write alone is handled inside KVM (QEMU's ioeventfd).
 * In one external network round trip, each tx notify took about 27µs (ext_roundtrip in bench/micro)
 */

void virtio_transport_queue_notify(virtio_device_handle_t *h, uint32_t select)
{
    (void)h;
    uint16_t q_off;
    if (select < NOTIFY_OFF_CACHE && (notify_off_known & (1u << select))) {
        q_off = notify_off_cache[select];
    } else {
        common_cfg->queue_select = select;
        q_off = common_cfg->queue_notify_off;
        if (select < NOTIFY_OFF_CACHE) {
            notify_off_cache[select] = q_off;
            notify_off_known |= 1u << select;
        }
    }
    *(volatile uint16_t *)(notify_base + (uintptr_t)q_off * notify_multiplier) = (uint16_t)select;
}

uint32_t virtio_transport_read_isr(virtio_device_handle_t *h)
{
    (void)h;
    if (msix) {
        return VIRTIO_IRQ_VQUEUE;
    }
    return *isr_cfg; /* cleared on read */
}

void virtio_transport_write_isr(virtio_device_handle_t *h, uint32_t isr)
{
    /* The ISR is cleared on read and writes have no meaning (sDDF's drivers write it, so accept and discard) */
    (void)h;
    (void)isr;
}
