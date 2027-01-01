# frozen_string_literal: true
#
# Checks that the boot image does not reach the RAM regions with fixed physical addresses (the DMA regions in
# runtime/include/dma_layout.h and the sDDF regions placed by acacia) (2026-12-25). Called by runtime.mk after the
# Microkit build tool (`microkit`).
#
#   ruby tools/check_boot_layout.rb KERNEL_ELF LOADER_IMG SYSTEM_FILE
#
# At boot, seL4 (x86) copies the boot image (loader.img; the ELF of the Microkit capDL initialiser) right after the kernel and keeps that range
# for the initialiser (try_boot_sys in src/arch/x86/kernel/boot_sys.c: ui_p_regs.start = ki_p_reg.end).
# The initialiser creates the fixed-address regions from free memory containing those addresses, so if the boot image reaches
# them, it cannot boot. If it does, stop and show how much is missing (make the app and archive smaller, or raise dma_layout.h and
# paddr_top in acacia_sddf).

PAGE = 0x1000
# Upper limit of physical addresses treated as RAM regions (above it are PCI windows and MMIO; 0xD000_0000 in meta.py etc.)
RAM_LIMIT = 0xC000_0000

def load_segments(path)
  data = File.binread(path)
  abort "check_boot_layout: #{path} is not an ELF file" unless data[0, 4] == "\x7fELF".b
  elf64 = data.getbyte(4) == 2
  if elf64
    phoff = data[0x20, 8].unpack1("Q<")
    phentsize, phnum = data[0x36, 4].unpack("S<S<")
  else
    phoff = data[0x1c, 4].unpack1("L<")
    phentsize, phnum = data[0x2a, 4].unpack("S<S<")
  end
  Array.new(phnum) do |i|
    h = data[phoff + i * phentsize, phentsize]
    if elf64
      type, _flags, _off, vaddr, paddr, _filesz, memsz = h.unpack("L<L<Q<Q<Q<Q<Q<")
    else
      type, _off, vaddr, paddr, _filesz, memsz = h.unpack("L<L<L<L<L<L<")
    end
    { type: type, vaddr: vaddr, paddr: paddr, memsz: memsz }
  end.select { |s| s[:type] == 1 && s[:memsz].positive? } # PT_LOAD
end

def round_up(v) = (v + PAGE - 1) / PAGE * PAGE

kernel, loader, system = ARGV
abort "usage: ruby check_boot_layout.rb KERNEL_ELF LOADER_IMG SYSTEM_FILE" unless kernel && loader && system

kernel_end = round_up(load_segments(kernel).map { |s| s[:paddr] + s[:memsz] }.max)
segs = load_segments(loader)
image_size = round_up(segs.map { |s| s[:vaddr] + s[:memsz] }.max) - segs.map { |s| s[:vaddr] }.min / PAGE * PAGE
image_end = kernel_end + image_size

fixed = File.binread(system).scan(/<memory_region name="([^"]+)"[^>]*phys_addr="(0x\h+)"/).filter_map do |name, paddr|
  p = paddr.to_i(16)
  [name, p] if p < RAM_LIMIT
end
abort "check_boot_layout: no fixed RAM regions in #{system}" if fixed.empty?
name, lowest = fixed.min_by { _2 }

mib = ->(v) { format("%.1f MiB", v / 1048576.0) }
if image_end > lowest
  abort "check_boot_layout: the boot image (kernel up to #{mib.(kernel_end)}, then #{mib.(image_size)}) ends at " \
        "#{mib.(image_end)}, beyond the fixed memory region #{name} at #{mib.(lowest)} " \
        "(runtime/include/dma_layout.h). Make the application smaller, or move the fixed regions up."
end
puts "check_boot_layout: boot image ends at #{mib.(image_end)}, below #{name} at #{mib.(lowest)} " \
     "(#{mib.(lowest - image_end)} to spare)"
