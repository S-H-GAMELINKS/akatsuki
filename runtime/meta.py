# acacia metaprogram that generates the Akatsuki system description (called by runtime.mk)
#
# The pci PD enumerates PCI devices and sets them to fixed physical addresses and IOAPIC pins (keep in sync with DEVICES
# in pcipd.c). The disk is NVMe or virtio-blk (--blk; BLK_DRIVER in runtime.mk). Cloud VM disks are often virtio-blk
#
# Layout:
#   ethernet_driver (180) ─ net_virt_tx (179) / net_virt_rx (178) ─ net_copy (170) ─┐
#   serial_driver (200) ─ serial_virt_tx / rx (199) ────────────────────────────────┤
#   timer_driver (254, passive) ─┬─ preemptor (150, parent) ────────────────────────┤
#                                └───────────────────────────── ruby (100, child of preemptor)
#   ticker (254, MCS period 1ms) ─notify→ timer_driver (deadlines on VMs without HPET; include/ticker.h)
#   fs (119) ───────────────────────── PPC ─────────────────────────────────────────┤
#   rtc (120; CMOS RTC) ────────────── PPC ─────────────────────────────────────────┘
#   blk_driver (190, NVMe or virtio-blk) ─ blk_virt (185) ─ fs (119; puts /rails/storage on a FAT volume)
#   pci (220) <─PPC─ ethernet_driver, blk_driver, rng (PCI configuration space; pci_redirect.h)
#   rng (125; virtio-rng, polling) <─PPC─ ruby (random seed and reseeding)
#   power (118; ACPI power button and S5) <─notify─> ruby (SIGTERM and power off)
#   power ─PPC→ fs (stores the restart count in the data disk's config area; restart.h)
#
# Microkit cannot give the same I/O port to two PDs, so the PCI configuration space I/O ports (0xCF8-0xCFF)
# are held only by the pci PD. The virtio-net and NVMe drivers call the pci PD with PPC (pcipd.c, pci_redirect.h).
#
# The fs PD is an in-memory writable file system (fsserver.c). The ruby PD writes a request into shared memory
# (fs_shared) and calls it with PPC. PPC can only go from lower to higher priority, so it is higher than the ruby PD
# (100).
#
# The ruby PD is an sDDF net client and runs lwIP inside the PD (sDDFLWIP).
# The network device is QEMU's virtio-net (PCI). The x86_64 settings are the same as sDDF's echo server example.
import argparse
import os
import re
import sys
from typing import Optional

from acacia import Channel, Map, MemoryRegion, ProtectionDomain, SchedulingProperties, System
from acacia.arch import x86_64
from acacia.irq import IrqIoapic, IrqMsi
from acacia.x86 import IOPort

from acacia_sddf import BOARDS, sDDFBlk, sDDFEthernet, sDDFLWIP, sDDFSerial, sDDFTimer



def read_dma_layout():
    """Addresses of the DMA regions with fixed physical addresses (include/dma_layout.h; read from there so C and
    Python use the same values)"""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "include", "dma_layout.h")
    with open(path) as f:
        found = dict(re.findall(r"^#define AKATSUKI_(\w+)_PADDR\s+(0x[0-9A-Fa-f]+)ul\b", f.read(), re.M))
    return {k: int(v, 16) for k, v in found.items()}


DMA_PADDR = read_dma_layout()

# Keep in sync with AKATSUKI_STACK_SIZE in sys.h
RUBY_STACK_SIZE = 0x200000
# The sizes of the Ruby PD memory (heap) and the fs PD's in-memory writable area (fs_data) come from --heap-mib and
# --tmpfs-mib (HEAP_MIB and TMPFS_MIB in runtime.mk; on the C side, AKATSUKI_HEAP_SIZE and AKATSUKI_TMPFS_SIZE in
# build/config/akatsuki_config.h). The heap starts at 0x4000_0000 (all other ruby PD regions are below it)
HEAP_VADDR = 0x40000000
SHARED_VADDR = 0x30000000
# Archive (app, gems, CRuby standard library; ruby_archive.cpio in runtime.mk). Keep in sync with include/archive.h.
# Embedding it in the ELF uses one capDL initialiser slot per 4KiB page, and at hundreds of MiB (Mastodon is about
# 330MiB) it runs out of slots (OutOfSlots). So it is a memory region that Microkit fills from a file (prefill_path),
# mapped with 2MiB pages. Placed above the heap (up to 64GiB)
ARCHIVE_VADDR = 0x80_0000_0000
LARGE_PAGE = 0x20_0000
# Region for YJIT machine code (executable; mem.c hands it out for mmap(PROT_NONE) reservations; keep in sync with
# include/jit.h). Size is --jit-mib (JIT_MIB in runtime.mk; memory.jit in akatsuki.yaml). Placed between the heap (up to
# 64GiB) and the archive
JIT_VADDR = 0x60_0000_0000
# Timestamp recording along the network path (big enough for struct net_trace in include/net_trace.h: 5 PDs x 16384
# entries x 16 bytes)
NET_TRACE_SIZE = 0x200000


class PrefilledMemoryRegion(MemoryRegion):
    """Memory region filled with file contents (Microkit's prefill_path and page_size; acacia lacks them, so they are
    added to the XML)"""

    def __init__(self, sdf: System, name: str, path: str, page_size: int):
        self.prefill_path = os.path.abspath(path)
        self.page_size = page_size
        size = os.path.getsize(self.prefill_path)
        super().__init__(sdf, name, (size + page_size - 1) // page_size * page_size)

    def render(self, system_root):
        super().render(system_root)
        mr = system_root[-1]
        mr.set("prefill_path", self.prefill_path)
        mr.set("page_size", hex(self.page_size))

# Keep in sync with preemptor.c / sched.c
RUBY_CHILD_ID = 0
PREEMPT_CH = 10

# fs PD (keep in sync with fsserver.c, fsclient.c, fs_protocol.h)
FS_CH = 11  # channel number on the ruby PD side
FS_SHARED_SIZE = 0x20000  # big enough for struct fs_shared (about 65KiB)
FS_SHARED_VADDR = 0x31000000
FS_DATA_VADDR = 0x50000000

# rtc PD (keep in sync with rtc.c, services.c)
RTC_CH = 12  # channel number on the ruby PD side
RTC_IOPORT_ID = 0

# pci PD (keep in sync with pcipd.c, pci_redirect.h)
PCI_CH = 60  # channel number on each driver PD side
PCI_IOPORT_ID = 0

# rng PD (keep in sync with rngpd.c, rngclient.c)
RNG_CH = 13  # channel number on the ruby PD side
RNG_DMA_PADDR = DMA_PADDR["RNG_DMA"]  # queue and receive buffer (include/dma_layout.h)
RNG_DMA_VADDR = 0x2000_0000

# power PD (keep in sync with power.c, services.c). ACPI PM I/O ports (the pci PD sets PMBASE to 0x600)
POWER_CH = 14  # channel number on the ruby PD side
POWER_PD_RUBY_CH = 10  # channel number on the power PD side
POWER_PM_BASE = 0x600
POWER_IOPORT_ID = 0
POWER_KBC_IOPORT_ID = 1  # keyboard controller (0x64). Used to reset the machine
# Cloud Hypervisor power button (ACPI GED; keep in sync with power.c). The GED register (1 byte) is at 2^b - 0x13000,
# where b is the number of physical address bits (from the top 1MiB of CH, one page each is assigned to the device
# manager, CPUs and GED in that order; verified with the v55 DSDT). b is at most CH's default limit of 46 and varies by
# host, so all candidates b = 39-46 are mapped, and the power PD picks one with CPUID 0x80000008
POWER_GED_VADDR = 0x3300_0000  # candidate for b = 39; then every 0x1000
POWER_GED_BITS = range(39, 47)
POWER_GED_OFFSET = 0x13000

# Failure recovery (keep in sync with restart.h, preemptor.c, power.c)
PREEMPT_POWER_CH = 11  # channel number on both the preemptor and power PD sides (the preemptor reports faults and watchdog)
POWER_FS_CH = 12  # channel number on the power PD side (asks the fs PD via PPC to store the restart count on the data disk)
FS_POWER_CH = 20  # channel number on the fs PD side (POWER_CH in fsserver.c)
RESTART_REPORT_VADDR = 0x3200_0000

# ticker PD (watches deadlines on VMs without HPET; keep in sync with include/ticker.h, pd/ticker.c, pd/timer.c;
# docs/spec.md §12.5). Wakes from seL4_Yield every MCS period (microseconds). It does not use its budget (sleeps right away),
# but the budget must exceed the MCS minimum
TICK_SHARED_VADDR = 0x5100_0000
TICKER_DRIVER_CH = 61  # channel number on the timer driver side (below 62 in Microkit)
TICKER_CH = 0  # channel number on the ticker PD side
TICKER_PERIOD_US = 1000
TICKER_BUDGET_US = 100

# MSI-X (docs/spec.md §12.3; IRQ_MODE=msix in runtime.mk). seL4 delivers MSI vector X as CPU interrupt number
# X + 0x30 (IRQ_OFFSET), so the pci PD writes that value into the device's MSI-X table (keep in sync with DEVICES in
# pcipd.c). The BAR holding the MSI-X table is also placed in the window, so the window is shown to the pci PD
NET_MSI_VECTOR = 3
BLK_MSI_VECTOR = 4

# Device resource windows (docs/spec.md §12.6; keep in sync with DEVICES in pcipd.c and virtio_pci.c). The number and
# size of BARs and what is in which BAR differ by VMM (QEMU's virtio has registers in a 16KiB BAR4 and the MSI-X table
# in BAR1; Cloud Hypervisor has both in a 512KiB BAR0), so a physical address window is set per device and the pci PD
# lays out the needed BARs in it. There are 2 windows (for 32-bit BARs and for 64-bit BARs). Some VMMs can move a BAR
# only within the range of its type (Cloud Hypervisor cannot move 64-bit BARs below 4GiB, and can move 32-bit BARs only
# to free places). The 32-bit window starts at 0xD000_0000 (inside the 32-bit PCI range of both QEMU q35 and Cloud
# Hypervisor, where firmware and VMM do not use it), and the 64-bit window at 64GiB (above RAM; reachable with 37 or
# more physical address bits. seL4 gives up to 2^47 as device memory). Drivers see the 2 windows at VIRTIO_WINDOW_VADDR
# and VIRTIO_WINDOW64_VADDR. The NVMe driver uses 16KiB of BAR0 (64-bit per the NVMe spec) fixed at 0x2000_0000 and
# places the DMA regions right after it, so the NVMe 64-bit window is 16KiB (the pci PD places BAR0 at the start of the
# window). Only the pci PD sees the 32-bit window
VIRTIO_WINDOW_SIZE = 0x10_0000
VIRTIO_WINDOW_VADDR = 0x6000_0000
VIRTIO_WINDOW64_VADDR = 0x6010_0000
NVME_WINDOW64_SIZE = 0x4000
# Physical addresses of (32-bit window, 64-bit window)
DISK_WINDOW_PADDR = (0xD000_0000, 0x10_0000_0000)  # virtio-blk or NVMe (only one of them)
NET_WINDOW_PADDR = (0xD010_0000, 0x10_0010_0000)
RNG_WINDOW_PADDR = (0xD020_0000, 0x10_0020_0000)
# Window visible to the pci PD (to write the MSI-X table)
PCI_NET_WINDOW_VADDR = (0x4000_0000, 0x4010_0000)
PCI_DISK_WINDOW_VADDR = (0x4020_0000, 0x4030_0000)
# When there are several virtio-blk or NVMe devices, the pci PD reads the start of each and picks the data disk with the
# Akatsuki mark (PROBE_DMA_* in pcipd.c; queue and buffer for the data read; include/dma_layout.h)
PCI_PROBE_DMA_PADDR = DMA_PADDR["PROBE_DMA"]
PCI_PROBE_DMA_VADDR = 0x4040_0000
PCI_PROBE_DMA_SIZE = 0x6000


def add_virtio_windows(sdf: System, name: str, paddrs, driver: ProtectionDomain, pci: Optional[ProtectionDomain],
                       pci_vaddrs=None):
    """Show the 2 windows of a virtio device to the driver (and to the pci PD when MSI-X is used)"""
    for (suffix, paddr, vaddr, i) in (("", paddrs[0], VIRTIO_WINDOW_VADDR, 0),
                                      ("64", paddrs[1], VIRTIO_WINDOW64_VADDR, 1)):
        mr = MemoryRegion(sdf, f"{name}_window{suffix}", VIRTIO_WINDOW_SIZE, paddr=paddr, cached=False)
        driver.add_map(Map(mr, vaddr, "rw"))
        if pci is not None:
            pci.add_map(Map(mr, pci_vaddrs[i], "rw"))


def add_pci_client(driver: ProtectionDomain, pci: ProtectionDomain, pci_ch: int, sdf: System):
    """Lets the driver PD call the pci PD with PPC (PCI configuration space reads and writes).
    The channel number on the pci PD side (pci_ch) identifies the driver (matches ch in DEVICES in pcipd.c)"""
    Channel(sdf, Channel.End(driver, can_pp=True, can_notify=False, ch_id=PCI_CH),
            Channel.End(pci, can_notify=False, ch_id=pci_ch))


def add_device_irq(driver: ProtectionDomain, irq_mode: str, pin: int, ioapic_vector: int, slot: int,
                   msi_vector: int, msi_handle: int, irq_id: int):
    """Driver interrupt. msix: MSI (pcidev is the slot the driver expects; no IOMMU is used, so seL4 only records it).
    intx: IOAPIC pin (the pci PD routes the chipset PIRQ to this pin). Either way the driver receives it on a channel number"""
    if irq_mode == "msix":
        driver.add_irq(IrqMsi(pci_bus=0, pci_device=slot, pci_func=0, vector=msi_vector, handle=msi_handle, id=irq_id))
    else:
        driver.add_irq(IrqIoapic(ioapic_id=0, pin=pin, vector=ioapic_vector, id=irq_id))


def add_x86_virtio_net(ethernet: sDDFEthernet, sdf: System, pci: ProtectionDomain, irq_mode: str):
    """Resources of QEMU's virtio-net (PCI). Same as sDDF's echo server example (examples/echo_server/meta.py).
    PCI configuration space I/O ports are not passed (the pci PD is used)"""
    hw_net_rings = MemoryRegion(sdf, "hw_net_rings", 65536, paddr=DMA_PADDR["NET_RINGS"], cached=False)
    ethernet.driver.add_map(Map(hw_net_rings, 0x7000_0000, "rw"))

    # The pci PD places the register BAR (and MSI-X table) in this window (DEVICES in pcipd.c, virtio_pci.c).
    # 0xFE000000 in the sDDF example is assigned by firmware and changes with the slot, other devices or the VMM
    add_virtio_windows(sdf, "virtio_net", NET_WINDOW_PADDR, ethernet.driver, pci if irq_mode == "msix" else None,
                       PCI_NET_WINDOW_VADDR)
    add_device_irq(ethernet.driver, irq_mode, pin=11, ioapic_vector=1, slot=2, msi_vector=NET_MSI_VECTOR, msi_handle=0,
                   irq_id=16)


def add_x86_nvme(blk: sDDFBlk, sdf: System, pci: ProtectionDomain, irq_mode: str):
    """Resources of QEMU's NVMe (PCI slot 4). Same as sDDF's blk example (x86_64 NVMe in examples/blk/meta.py).
    The addresses are hard-coded in the NVMe driver (drivers/blk/nvme/nvme.h).
    PCI configuration space I/O ports are not passed (the pci PD is used)"""
    # acacia lays out automatically placed regions (queues etc.) from the PD's map_start_vaddr (default 0x20000000), but
    # the NVMe driver uses 0x20000000-0x20280000 fixed for registers and DMA regions.
    # Start automatic placement at 0x30000000, and also move the region sDDFBlk placed at creation (storage_info) there
    blk.driver.map_start_vaddr = 0x3000_0000
    blk.driver_info_map.vaddr = 0x3000_0000
    # Physical addresses are in include/dma_layout.h (the patched driver uses the same addresses; tools/sddf_nvme.rb)
    dma_regions = [
        ("nvme_admin_sq", DMA_PADDR["NVME_ASQ"], 0x20100000, 0x1000),
        ("nvme_admin_cq", DMA_PADDR["NVME_ACQ"], 0x20101000, 0x1000),
        ("nvme_io_sq", DMA_PADDR["NVME_IO_SQ"], 0x20102000, 0x1000),
        ("nvme_io_cq", DMA_PADDR["NVME_IO_CQ"], 0x20103000, 0x1000),
        ("nvme_identify", DMA_PADDR["NVME_IDENTIFY"], 0x20104000, 0x2000),
        ("nvme_prp_list", DMA_PADDR["NVME_PRP_LIST"], 0x20200000, 0x80000),
    ]
    for name, paddr, vaddr, size in dma_regions:
        mr = MemoryRegion(sdf, name, size, paddr=paddr, cached=False)
        blk.driver.add_map(Map(mr, vaddr, "rw"))
    # The pci PD places BAR0 at the start of this window (DEVICES in pcipd.c. 0xFEBD4000 in the sDDF example is the
    # address firmware assigns when only NVMe is attached, and it changes in configurations that also have virtio-net)
    nvme_bar0 = MemoryRegion(sdf, "nvme_bar0", NVME_WINDOW64_SIZE, paddr=DISK_WINDOW_PADDR[1], cached=False)
    blk.driver.add_map(Map(nvme_bar0, 0x20000000, "rw"))
    # The MSI-X table is inside BAR0 (0x2000 on QEMU's NVMe). If it were in another 32-bit BAR it would go in the 32-bit
    # window. Show both windows to the pci PD (to write the MSI-X table; with several NVMe devices it reads each to pick
    # the data disk)
    pci.add_map(Map(nvme_bar0, PCI_DISK_WINDOW_VADDR[1], "rw"))
    nvme_window = MemoryRegion(sdf, "nvme_window", VIRTIO_WINDOW_SIZE, paddr=DISK_WINDOW_PADDR[0], cached=False)
    pci.add_map(Map(nvme_window, PCI_DISK_WINDOW_VADDR[0], "rw"))
    # vector must be unique system-wide (virtio-net uses 1). The driver receives it on channel number 17, so the value
    # is arbitrary
    add_device_irq(blk.driver, irq_mode, pin=10, ioapic_vector=2, slot=4, msi_vector=BLK_MSI_VECTOR, msi_handle=1,
                   irq_id=17)


def add_x86_virtio_blk(blk: sDDFBlk, sdf: System, pci: ProtectionDomain, irq_mode: str):
    """Resources of QEMU's virtio-blk (PCI). Same as sDDF's blk example (x86_64 virtio in examples/blk/meta.py).
    The addresses are hard-coded in the virtio-blk driver (drivers/blk/virtio/block.c) and the virtio PCI transport
    (VADDR_COMMON etc. in virtio/transport/pci.c).
    PCI configuration space I/O ports are not passed (the pci PD is used)"""
    # As with NVMe, keep automatically placed regions away from the addresses the driver uses fixed (0x20200000 onwards)
    blk.driver.map_start_vaddr = 0x3000_0000
    blk.driver_info_map.vaddr = 0x3000_0000
    # Physical addresses are in include/dma_layout.h (the patched driver uses the same addresses;
    # tools/sddf_virtio_blk.rb)
    requests = MemoryRegion(sdf, "virtio_blk_requests", 0x10000, paddr=DMA_PADDR["BLK_REQUESTS"])
    blk.driver.add_map(Map(requests, 0x2020_0000, "rw"))
    metadata = MemoryRegion(sdf, "virtio_blk_metadata", 0x10000, paddr=DMA_PADDR["BLK_METADATA"])
    blk.driver.add_map(Map(metadata, 0x2021_0000, "rw"))
    # The pci PD places the register BAR (and MSI-X table) in this window (DEVICES in pcipd.c; same address as the NVMe
    # window). Also shown to the pci PD (to write the MSI-X table; with several virtio-blk devices it reads each to pick
    # the data disk)
    add_virtio_windows(sdf, "virtio_blk", DISK_WINDOW_PADDR, blk.driver, pci, PCI_DISK_WINDOW_VADDR)
    # The driver receives it on channel number 17. vector must be unique system-wide (virtio-net uses 1)
    add_device_irq(blk.driver, irq_mode, pin=10, ioapic_vector=2, slot=3, msi_vector=BLK_MSI_VECTOR, msi_handle=1,
                   irq_id=17)


def generate(
    sdf: System, board, sdf_file: str, output_dir: str, blk_driver: str, heap_size: int, fs_data_size: int,
    irq_mode: str = "msix", archive_path: str = "ruby_archive.cpio", jit_size: int = 48 << 20
):
    preemptor = ProtectionDomain(sdf, "preemptor", "preemptor.elf", priority=150)
    ruby = ProtectionDomain(sdf, "ruby", "ruby.elf", priority=100, stack_size=RUBY_STACK_SIZE)
    preemptor.add_child_pd(ruby, child_id=RUBY_CHILD_ID)

    heap = MemoryRegion(sdf, "heap", heap_size)
    ruby.add_map(Map(heap, HEAP_VADDR, "rw", setvar_vaddr="heap_vaddr"))

    archive = PrefilledMemoryRegion(sdf, "ruby_archive", archive_path, LARGE_PAGE)
    ruby.add_map(Map(archive, ARCHIVE_VADDR, "r"))

    # YJIT machine code (write and execute. W^X would correspond to YJIT's mprotect, but Akatsuki's mprotect does
    # nothing)
    jit = MemoryRegion(sdf, "jit", jit_size)
    ruby.add_map(Map(jit, JIT_VADDR, "rwx"))

    shared = MemoryRegion(sdf, "preempt_shared", 0x1000)
    preemptor.add_map(Map(shared, SHARED_VADDR, "rw", setvar_vaddr="shared_vaddr"))
    ruby.add_map(Map(shared, SHARED_VADDR, "rw", setvar_vaddr="shared_vaddr"))
    Channel(sdf, Channel.End(ruby, ch_id=PREEMPT_CH), Channel.End(preemptor, ch_id=PREEMPT_CH))

    # Writable file system
    # Priority is higher than the power PD (118) (the power PD asks it via PPC to read/write the restart count). Lower
    # than the blk virtualiser (185)
    fs = ProtectionDomain(sdf, "fs", "fsserver.elf", priority=119)
    fs_shared = MemoryRegion(sdf, "fs_shared", FS_SHARED_SIZE)
    fs.add_map(Map(fs_shared, FS_SHARED_VADDR, "rw", setvar_vaddr="fs_shared_vaddr"))
    ruby.add_map(Map(fs_shared, FS_SHARED_VADDR, "rw", setvar_vaddr="fs_shared_vaddr"))
    fs_data = MemoryRegion(sdf, "fs_data", fs_data_size)
    fs.add_map(Map(fs_data, FS_DATA_VADDR, "rw", setvar_vaddr="fs_data_vaddr"))
    Channel(sdf, Channel.End(ruby, can_pp=True, can_notify=False, ch_id=FS_CH), Channel.End(fs, can_notify=False))

    # Wall clock (docs/spec.md Q-25). Only this PD touches the x86 CMOS RTC (I/O ports 0x70-0x71)
    rtc = ProtectionDomain(sdf, "rtc", "rtc.elf", priority=120)
    rtc.add_ioport(IOPort(0x70, 2, RTC_IOPORT_ID))
    Channel(sdf, Channel.End(ruby, can_pp=True, can_notify=False, ch_id=RTC_CH), Channel.End(rtc, can_notify=False))

    serial = sDDFSerial(
        sdf,
        board.serial.compatible,
        board.serial.node_path,
        driver_prio=200,
        virt_tx_prio=199,
        allow_rx=True,
        enable_color=False,
    )
    serial.add_client(ruby)

    timer = sDDFTimer(sdf, board.timer.compatible, board.timer.node_path)
    timer.add_client(preemptor)
    timer.add_client(ruby)
    # On VMs without HPET (Cloud Hypervisor, etc.), the timer driver checks deadlines on the ticker PD's periodic
    # notifications. If HPET exists, the ticker PD stays asleep after the first few periods (it checks the mode the
    # timer driver writes in the shared page)
    ticker = ProtectionDomain(
        sdf, "ticker", "ticker.elf",
        scheduling=SchedulingProperties(priority=254, period=TICKER_PERIOD_US, budget=TICKER_BUDGET_US),
    )
    tick_shared = MemoryRegion(sdf, "tick_shared", 0x1000)
    timer.driver.add_map(Map(tick_shared, TICK_SHARED_VADDR, "rw"))
    ticker.add_map(Map(tick_shared, TICK_SHARED_VADDR, "rw"))
    Channel(sdf, Channel.End(ticker, ch_id=TICKER_CH), Channel.End(timer.driver, ch_id=TICKER_DRIVER_CH))

    # Power (ACPI power button to SIGTERM; S5 when Ruby finishes). The power button is polled with the timer (no
    # interrupt). Accepts both PM1 (QEMU) and GED (Cloud Hypervisor)
    power = ProtectionDomain(sdf, "power", "power.elf", priority=118)
    power.add_ioport(IOPort(POWER_PM_BASE, 8, POWER_IOPORT_ID))
    for i, bits in enumerate(POWER_GED_BITS):
        ged = MemoryRegion(sdf, f"power_ged{bits}", 0x1000, paddr=(1 << bits) - POWER_GED_OFFSET, cached=False)
        power.add_map(Map(ged, POWER_GED_VADDR + i * 0x1000, "r"))
    timer.add_client(power)
    # The fs PD waits with a deadline for the data disk to become ready (with an unusable partition table, the blk
    # virtualiser never reports ready)
    timer.add_client(fs)
    # At boot the ruby PD tells it via PPC the deadline for stopping and the restart policy, and notifies it via PPC
    # when done (the power PD's priority is higher than the ruby PD's)
    Channel(sdf, Channel.End(ruby, can_pp=True, ch_id=POWER_CH), Channel.End(power, ch_id=POWER_PD_RUBY_CH))
    # Failure recovery (restart.h): the preemptor (parent of the ruby PD) reports ruby PD faults and the watchdog to the
    # power PD. The power PD has the fs PD store the restart count on the data disk (PPC; the fs PD's priority is
    # higher. CMOS is not used because Cloud Hypervisor's reset erases it) and resets via the keyboard controller
    power.add_ioport(IOPort(0x64, 1, POWER_KBC_IOPORT_ID))
    report = MemoryRegion(sdf, "restart_report", 0x1000)
    preemptor.add_map(Map(report, RESTART_REPORT_VADDR, "rw", setvar_vaddr="restart_report_vaddr"))
    power.add_map(Map(report, RESTART_REPORT_VADDR, "r", setvar_vaddr="restart_report_vaddr"))
    Channel(sdf, Channel.End(preemptor, ch_id=PREEMPT_POWER_CH), Channel.End(power, ch_id=PREEMPT_POWER_CH))
    Channel(sdf, Channel.End(power, can_pp=True, can_notify=False, ch_id=POWER_FS_CH),
            Channel.End(fs, can_notify=False, ch_id=FS_POWER_CH))

    ethernet = sDDFEthernet(
        sdf,
        board.ethernet.compatible,
        board.ethernet.node_path,
        driver_prio=180,
        virt_tx_prio=179,
        virt_rx_prio=178,
    )
    # Increase the driver PDs' budgets (2026-12-24). acacia_sddf uses a budget of 100µs and a period of 400µs, like the
    # sDDF examples. On KVM, each VM exit for device notifications and interrupt handling (PIO and MMIO reads and
    # writes) takes time, so the budget ran out and the PD waited until the next period. An external network round trip
    # was about 0.33 ms (about 5x Docker). A 900µs budget per 1ms period is rarely
    # used up, and even spinning leaves 10% for the Ruby PD. Making it larger once seemed to keep DHCP from finishing in
    # tests without KVM (QEMU TCG), but that was because the Ruby PD discarded receive notifications that arrived while
    # networking was being set up (net_poll in ruby/net.c; fixed)
    ethernet.driver.scheduling = SchedulingProperties(priority=180, budget=900, period=1000)
    # PCI configuration space. I/O ports 0xCF8-0xCFF are held only by the pci PD
    pci = ProtectionDomain(sdf, "pci", "pcipd.elf", priority=220)
    pci.add_ioport(IOPort(0xCF8, 8, PCI_IOPORT_ID))
    # Queue and buffer for the data read, used by the pci PD to pick the data disk when there are several disks
    # (PROBE_DMA_* in pcipd.c; for both virtio-blk and NVMe. NVMe queues are aligned to 4KiB, so 6 pages)
    probe_dma = MemoryRegion(sdf, "pci_probe_dma", PCI_PROBE_DMA_SIZE, paddr=PCI_PROBE_DMA_PADDR)
    pci.add_map(Map(probe_dma, PCI_PROBE_DMA_VADDR, "rw"))
    add_x86_virtio_net(ethernet, sdf, pci, irq_mode)
    add_pci_client(ethernet.driver, pci, 1, sdf)

    # Disk (NVMe or virtio-blk). The fs PD uses the first partition (/rails/storage)
    blk = sDDFBlk(sdf, board.blk.compatible, board.blk.node_path, driver_prio=190, virt_prio=185)
    if blk_driver == "virtio":
        add_x86_virtio_blk(blk, sdf, pci, irq_mode)
    else:
        add_x86_nvme(blk, sdf, pci, irq_mode)
        timer.add_client(blk.driver)  # the NVMe driver waits for the controller to become ready using the timer
    add_pci_client(blk.driver, pci, 2, sdf)

    # virtio-rng (host entropy; ruby/random.c mixes it into the seed and reseeding). No interrupts (polling).
    # Called from the ruby PD with PPC, so its priority is higher than the ruby PD (100). Boots even without the device
    rng = ProtectionDomain(sdf, "rng", "rngpd.elf", priority=125)
    rng_dma = MemoryRegion(sdf, "virtio_rng_dma", 0x2000, paddr=RNG_DMA_PADDR)
    rng.add_map(Map(rng_dma, RNG_DMA_VADDR, "rw"))
    # The pci PD places the register BAR in this window (DEVICES in pcipd.c, virtio_pci.c)
    add_virtio_windows(sdf, "virtio_rng", RNG_WINDOW_PADDR, rng, None)
    add_pci_client(rng, pci, 3, sdf)
    Channel(sdf, Channel.End(ruby, can_pp=True, can_notify=False, ch_id=RNG_CH), Channel.End(rng, can_notify=False))
    blk.add_client(fs, partition_number=0)
    # PD that copies received packets into a region dedicated to the ruby PD (so the driver's DMA region is not visible
    # to the ruby PD)
    copier = ProtectionDomain(
        sdf, "net_copy", "network_copy.elf", scheduling=SchedulingProperties(priority=170, budget=20000)
    )
    ethernet.add_client(ruby, copier=copier)
    sDDFLWIP(ethernet, ruby)

    # Timestamp recording along the network path (for measurement; include/net_trace.h; recorded only with
    # AKATSUKI_NET_TRACE=1)
    net_trace = MemoryRegion(sdf, "net_trace", NET_TRACE_SIZE)
    for pd in (ruby, ethernet.virt_tx, ethernet.driver, ethernet.virt_rx, copier):
        m = pd.create_automap(net_trace, "rw")
        m.setvar_vaddr = "net_trace_vaddr"

    # To send line-by-line output from PDs (pd/dbg_line.c) to the sDDF serial with the release kernel
    # (KERNEL_CONFIG=release in runtime.mk), these PDs are also made serial clients (2026-12-24; runtime.mk writes the
    # settings into each ELF's .dbg_serial_config). The debug kernel uses the same layout (so the tested and benchmarked
    # layouts match between debug and release). The ruby PD was added first, so input (serial_virt_rx) still goes to the
    # ruby PD (the first client). The pci PD has higher priority than the serial virtualiser (to configure PCI at the
    # very start of boot), so the priority check is disabled
    for pd in (preemptor, power, fs, rtc, rng):
        serial.add_client(pd)
    serial.add_client(pci, override_prio_check=True)

    sdf.make_config_structs()
    sdf.write_xml_file(os.path.join(output_dir, sdf_file))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--board", required=True, choices=[b.name for b in BOARDS])
    parser.add_argument("--output", required=True)
    parser.add_argument("--sdf", required=True)
    parser.add_argument("--blk", choices=["nvme", "virtio"], default="nvme")
    parser.add_argument("--heap-mib", type=int, default=512)
    parser.add_argument("--tmpfs-mib", type=int, default=64)
    parser.add_argument("--jit-mib", type=int, default=48)
    parser.add_argument("--irq", choices=["msix", "intx"], default="msix")
    parser.add_argument("--archive", default="ruby_archive.cpio")
    args = parser.parse_args()

    board = next(filter(lambda b: b.name == args.board, BOARDS))
    if board.arch != x86_64:
        sys.exit("Akatsuki targets x86_64 only")
    sdf = System(board.arch, board.paddr_top, None)
    generate(sdf, board, args.sdf, args.output, args.blk, args.heap_mib << 20, args.tmpfs_mib << 20, args.irq,
             args.archive, args.jit_mib << 20)
