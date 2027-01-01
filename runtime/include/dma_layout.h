/*
 * DMA regions with fixed physical addresses (2026-12-25). meta.py reads this file and creates regions at the same addresses
 * (keep definitions in the form "#define AKATSUKI_NAME_PADDR 0x..."). On the C side, rngpd.c and pcipd.c include it,
 * and the sDDF drivers (virtio-net, virtio-blk, NVMe) use patched copies (tools/sddf_virtio_net.rb, sddf_virtio_blk.rb,
 * sddf_nvme.rb).
 *
 * On x86, Microkit 2.4.0 cannot pass a PD the physical address of a region whose placement it chooses (setvar's
 * region_paddr does not work). So the addresses stay fixed, but they were moved low so they do not depend on the VM's
 * memory size. They used to be at 0x5EDF0000-0x5FFFFFFF and 0x7A000000 (about 1.5-1.9GiB), and VMs smaller than 2GiB
 * could not boot.
 *
 * Placement: below the range where acacia places the sDDF DMA regions (downward from acacia_sddf's x86_64 paddr_top =
 * 0x30000000). At boot seL4 copies the boot image (contents of loader.img) right after the kernel (1MiB + about
 * 10MiB), so from 1MiB to the end of "kernel + boot image" is unusable. runtime.mk checks with
 * ../../tools/check_boot_layout.rb that the boot image does not reach these regions (up to about 740MiB). The VM
 * needs at least 768MiB of memory.
 */
#pragma once

#define AKATSUKI_NET_RINGS_PADDR     0x2F000000ul /* virtio-net queues and headers (64KiB) */
#define AKATSUKI_BLK_REQUESTS_PADDR  0x2F010000ul /* virtio-blk requests (64KiB) */
#define AKATSUKI_BLK_METADATA_PADDR  0x2F020000ul /* virtio-blk queues and headers (64KiB) */
#define AKATSUKI_RNG_DMA_PADDR       0x2F030000ul /* virtio-rng queue and receive buffer (8KiB) */
#define AKATSUKI_PROBE_DMA_PADDR     0x2F040000ul /* queue and data used by the pci PD to choose the data disk (24KiB) */
#define AKATSUKI_NVME_ASQ_PADDR      0x2F050000ul /* NVMe admin submission queue (4KiB) */
#define AKATSUKI_NVME_ACQ_PADDR      0x2F051000ul /* NVMe admin completion queue (4KiB) */
#define AKATSUKI_NVME_IO_SQ_PADDR    0x2F052000ul /* NVMe I/O submission queue (4KiB) */
#define AKATSUKI_NVME_IO_CQ_PADDR    0x2F053000ul /* NVMe I/O completion queue (4KiB) */
#define AKATSUKI_NVME_IDENTIFY_PADDR 0x2F054000ul /* NVMe identify data (8KiB) */
#define AKATSUKI_NVME_PRP_LIST_PADDR 0x2F080000ul /* NVMe PRP list (512KiB) */
