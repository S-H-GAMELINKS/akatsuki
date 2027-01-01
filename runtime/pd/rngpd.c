/*
 * rng PD: virtio-rng (PCI) driver (docs/spec.md Q-8, §9.3)
 *
 * Passes entropy from the host (on QEMU, the host's /dev/urandom by default) to the Ruby PD. The Ruby PD mixes it into
 * the ChaCha20 key for the startup seed and later reseeds (ruby/random.c), so as not to rely only on CPU instructions
 * (RDSEED, RDRAND).
 *
 * - PCI configuration space is accessed through the virtio PCI transport (virtio_pci.c). As with the other virtio
 *   drivers, this becomes a PPC to the pci PD (pci_redirect.h), and the hard-coded slot (RNG_PCI_DEV) is remapped to
 *   the device the pci PD found. The pci PD places the registers in the window (1MiB from 0x60000000), and the
 *   transport finds them from the capabilities
 * - Interrupts are not used. Requests come only when the Ruby PD asks, and they are small, so we wait for the response
 *   (polling). The device is asked not to raise interrupts (VIRTQ_AVAIL_F_NO_INTERRUPT)
 * - If there is no device, 0 bytes are returned (the Ruby PD continues with CPU instructions only)
 *
 * PPC arguments (message registers): 0 = number of bytes wanted (up to RNG_MAX).
 * Return values: 0 = number of bytes returned, 1.. = data (8 bytes each)
 */
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <microkit.h>
#include <sddf/resources/device.h>
#include <sddf/virtio/transport/common.h>
#include <sddf/virtio/transport/pci.h>
#include <sddf/virtio/queue.h>
#include <dma_layout.h>

/* Must match meta.py */
#define RNG_DMA_VADDR 0x20000000ul
#define RNG_DMA_PADDR AKATSUKI_RNG_DMA_PADDR /* dma_layout.h */
#define RNG_PCI_DEV 6 /* slot the driver hard-codes (exp_dev in DEVICES in pcipd.c) */

/* virtio-rng (virtio 1.0 transitional PCI ID). QEMU writes the class as PCI_CLASS_OTHERS (0x00ff),
 * so it is class 0x00, subclass 0xff */
#define VIRTIO_RNG_PCI_DEV_ID 0x1005
#define VIRTIO_DEVICE_ID_RNG 4
#define RNG_PCI_CLASS 0x00
#define RNG_PCI_SUBCLASS 0xff
#define VIRTIO_F_VERSION_1_HIGH (1u << 0) /* feature bit 32 */

#define QUEUE_MAX 8
#define BUF_OFFSET 0x1000
#define RNG_MAX 64 /* upper limit returned per PPC (8 message registers) */

/* Functions of the virtio PCI transport (virtio/transport/pci.c). Not in a header, so declared here */
uint32_t pci_x86_read_32(uint8_t bus, uint8_t dev, uint8_t func, uint8_t off);

/* Read by the virtio transport (only magic is checked) */
device_resources_t device_resources = { .magic = { 's', 'D', 'D', 'F', 0x1 } };

static virtio_device_handle_t dev;
static bool ready;
static uint16_t qnum;
static uint16_t last_used;
static volatile struct virtq_desc *desc;
static volatile struct virtq_avail *avail;
static volatile struct virtq_used *used;
static volatile uint8_t *buf;

static void barrier(void)
{
    __asm__ __volatile__("mfence" ::: "memory");
}

static uint64_t rdtsc(void)
{
    uint32_t lo, hi;
    __asm__ __volatile__("rdtsc" : "=a"(lo), "=d"(hi));
    return ((uint64_t)hi << 32) | lo;
}

static void setup(void)
{
    dev.device_resources = &device_resources;
    dev.pci_bus = 0;
    dev.pci_dev = RNG_PCI_DEV;
    dev.pci_func = 0;
    dev.pci_class_code = RNG_PCI_CLASS;
    dev.pci_subclass = RNG_PCI_SUBCLASS;
    dev.pci_vendor_id = VIRTIO_PCI_VEN_ID;
    dev.pci_device_id = VIRTIO_RNG_PCI_DEV_ID;
    /* virtio_transport_probe stops on an assert if there is no device, so check first
     * (the pci PD returns 0xffffffff for the configuration space of devices it did not find) */
    if ((pci_x86_read_32(0, RNG_PCI_DEV, 0, 0) & 0xffff) == 0xffff ||
        !virtio_transport_probe(&device_resources, &dev, VIRTIO_DEVICE_ID_RNG)) {
        microkit_dbg_puts("rng: no virtio-rng device; the ruby PD uses only the CPU's entropy\n");
        return;
    }

    /* Initialisation sequence (virtio 1.2 section 3.1.1). Status bits accumulate */
    uint8_t status = 0;
    virtio_transport_set_status(&dev, 0);
    status |= VIRTIO_DEVICE_STATUS_ACKNOWLEDGE;
    virtio_transport_set_status(&dev, status);
    status |= VIRTIO_DEVICE_STATUS_DRIVER;
    virtio_transport_set_status(&dev, status);

    /* The only feature used is VIRTIO_F_VERSION_1 (if present) */
    uint32_t high = virtio_transport_get_device_features(&dev, 1);
    virtio_transport_set_driver_features(&dev, 0, 0);
    virtio_transport_set_driver_features(&dev, 1, high & VIRTIO_F_VERSION_1_HIGH);
    status |= VIRTIO_DEVICE_STATUS_FEATURES_OK;
    virtio_transport_set_status(&dev, status);
    if (!(virtio_transport_get_status(&dev) & VIRTIO_DEVICE_STATUS_FEATURES_OK)) {
        microkit_dbg_puts("rng: the device did not accept the features\n");
        virtio_transport_set_status(&dev, VIRTIO_DEVICE_STATUS_FAILED);
        return;
    }

    /* Queue 0 (requestq). Descriptor table, avail and used at the start of the DMA region; the receive buffer at
     * BUF_OFFSET */
    uint16_t cap = virtio_transport_queue_get_capacity(&dev, 0);
    qnum = cap < QUEUE_MAX ? cap : QUEUE_MAX;
    if (qnum == 0) {
        microkit_dbg_puts("rng: the device has no queue\n");
        return;
    }
    uintptr_t base = RNG_DMA_VADDR;
    size_t desc_off = 0;
    size_t avail_off = desc_off + 16u * qnum;
    size_t used_off = (avail_off + 6u + 2u * qnum + 3u) & ~(size_t)3;
    memset((void *)base, 0, BUF_OFFSET);
    desc = (volatile struct virtq_desc *)(base + desc_off);
    avail = (volatile struct virtq_avail *)(base + avail_off);
    used = (volatile struct virtq_used *)(base + used_off);
    buf = (volatile uint8_t *)(base + BUF_OFFSET);
    avail->flags = VIRTQ_AVAIL_F_NO_INTERRUPT;
    if (!virtio_transport_queue_setup(&dev, 0, qnum, RNG_DMA_PADDR + desc_off, RNG_DMA_PADDR + avail_off,
                                      RNG_DMA_PADDR + used_off)) {
        microkit_dbg_puts("rng: cannot set up the queue\n");
        return;
    }
    status |= VIRTIO_DEVICE_STATUS_DRIVER_OK;
    virtio_transport_set_status(&dev, status);
    last_used = used->idx;
    ready = true;
    microkit_dbg_puts("rng: virtio-rng ready (polled)\n");
}

/* Receive len bytes (up to RNG_MAX) from the device into buf. Returns the number of bytes received */
static size_t fetch(size_t len)
{
    if (!ready) {
        return 0;
    }
    desc[0].addr = RNG_DMA_PADDR + BUF_OFFSET;
    desc[0].len = (uint32_t)len;
    desc[0].flags = VIRTQ_DESC_F_WRITE; /* the device writes */
    desc[0].next = 0;
    avail->ring[avail->idx % qnum] = 0;
    barrier();
    avail->idx = avail->idx + 1;
    barrier();
    virtio_transport_queue_notify(&dev, 0);

    /* Wait for the response (it can be delayed when host entropy is short, so there is a limit) */
    uint64_t start = rdtsc();
    while (used->idx == last_used) {
        if (rdtsc() - start > 20000000000ull) {
            microkit_dbg_puts("rng: virtio-rng did not answer; disabling it\n");
            ready = false;
            return 0;
        }
        __asm__ __volatile__("pause");
    }
    barrier();
    uint32_t got = used->ring[last_used % qnum].len;
    last_used = last_used + 1;
    return got < len ? got : len;
}

void init(void)
{
    /* The pci PD's init (enumeration and BAR assignment) has higher priority, so it has already finished */
    setup();
}

microkit_msginfo protected(microkit_channel ch, microkit_msginfo msginfo)
{
    (void)ch;
    (void)msginfo;
    size_t want = (size_t)microkit_mr_get(0);
    if (want > RNG_MAX) {
        want = RNG_MAX;
    }
    size_t got = fetch(want);
    uint64_t words[RNG_MAX / 8] = { 0 };
    for (size_t i = 0; i < got; i++) {
        ((uint8_t *)words)[i] = buf[i];
        buf[i] = 0; /* do not leave it in the DMA region */
    }
    microkit_mr_set(0, got);
    for (size_t i = 0; i < (got + 7) / 8; i++) {
        microkit_mr_set(1 + i, words[i]);
    }
    return microkit_msginfo_new(0, 1 + (got + 7) / 8);
}

void notified(microkit_channel ch)
{
    (void)ch;
}
