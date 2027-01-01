# frozen_string_literal: true
#
# Computes and prints the default VM memory (MiB) from the build results (2026-12-26; the default of QEMU_MEMORY_MIB in runtime.mk).
#
#   ruby tools/vm_memory.rb SYSTEM_FILE LOADER_IMG BUILD_DIR [--explain]
#
# Akatsuki allocates all memory at boot and never grows it afterwards (the heap uses physical memory from the start). If it boots,
# it never stops for lack of memory. Required:
#   - the total of the system description regions without fixed physical addresses (heap, archive, YJIT region, tmpfs, sDDF regions, etc.)
#   - the boot image (loader.img; seL4 copies it right after the kernel at boot, and the Microkit capDL initialiser keeps it)
#   - the zero-initialised parts of the PD ELFs (.bss; not in the boot image, allocated at boot)
#   - the kernel (about 10MiB) and kernel objects (page tables, CNodes, TCBs, etc.): 16MiB
# During boot, both the boot image loaded by the boot loader and the copy made by seL4 exist, so kernel + boot
# image x 2 is also required (usually less than the above).
# Default = required + 64MiB headroom, rounded up to 16MiB. The fixed-address DMA regions sit just below 768MiB
# (runtime/include/dma_layout.h), so at least 800MiB.
# With Mastodon (bench/mastodon; heap 560MiB), against a computed requirement of 833MiB, it booted with 832MiB and did not with 816MiB.
#
# When the files do not exist yet (e.g. make print-config before a build), estimate from heap and tmpfs (the HEAP_MIB and TMPFS_MIB
# environment variables; the previous default "heap + tmpfs + 768").

MIB = 1 << 20
KERNEL_AND_OBJECTS = 16 * MIB
MARGIN = 64 * MIB
FLOOR_MIB = 800
STEP_MIB = 16

system_file, loader, build_dir = ARGV.reject { _1.start_with?("--") }
explain = ARGV.include?("--explain")
abort "usage: ruby vm_memory.rb SYSTEM_FILE LOADER_IMG BUILD_DIR [--explain]" unless build_dir

def round_up_mib(bytes, step) = ((bytes + step * MIB - 1) / (step * MIB)) * step

unless File.exist?(system_file) && File.exist?(loader)
  heap = ENV.fetch("HEAP_MIB", "512").to_i
  tmpfs = ENV.fetch("TMPFS_MIB", "64").to_i
  puts [heap + tmpfs + 768, FLOOR_MIB].max
  exit
end

regions = 0
File.binread(system_file).scan(/<memory_region name="[^"]+" size="(0x\h+)"([^>]*)>/) do |size, rest|
  regions += size.to_i(16) unless rest.include?("phys_addr")
end

# Sum of memsz - filesz (.bss) of the PT_LOAD segments in an ELF. PD ELFs are 64-bit
def bss_bytes(path)
  data = File.binread(path, 4096)
  return 0 unless data.start_with?("\x7fELF".b) && data.getbyte(4) == 2

  phoff = data[0x20, 8].unpack1("Q<")
  phentsize, phnum = data[0x36, 4].unpack("S<S<")
  table = File.binread(path, phentsize * phnum, phoff)
  (0...phnum).sum do |i|
    type, _flags, _off, _vaddr, _paddr, filesz, memsz = table[i * phentsize, 56].unpack("L<L<Q<Q<Q<Q<Q<")
    type == 1 ? [memsz - filesz, 0].max : 0
  end
end
elfs = Dir.glob(File.join(build_dir, "*.elf")).reject { File.basename(_1).start_with?("sel4") }
bss = elfs.sum { bss_bytes(_1) }
image = File.size(loader)

need = [regions + image + bss + KERNEL_AND_OBJECTS, KERNEL_AND_OBJECTS + image * 2].max
mib = [round_up_mib(need + MARGIN, STEP_MIB), FLOOR_MIB].max
if explain
  warn format("vm_memory: regions %.1f MiB + boot image %.1f MiB + .bss %.1f MiB + kernel %d MiB = %.1f MiB; " \
              "+ margin %d MiB -> %d MiB (at least %d MiB)",
              regions.to_f / MIB, image.to_f / MIB, bss.to_f / MIB, KERNEL_AND_OBJECTS / MIB, need.to_f / MIB,
              MARGIN / MIB, mib, FLOOR_MIB)
end
puts mib
