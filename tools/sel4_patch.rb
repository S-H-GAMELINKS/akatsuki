# frozen_string_literal: true
#
# Applies small fixes to the seL4 kernel (sel4_32.elf of x86_64_generic debug, smp-debug, release, smp-release in
# Microkit SDK 2.4.0) so that it boots on VMMs other than QEMU (Cloud Hypervisor etc.) (docs/spec.md §12.10). runtime.mk
# applies them to the kernel that the Microkit build tool (`microkit`) copies into the build directory (the SDK files are
# not modified).
#
#   ruby tools/sel4_patch.rb build/sel4_32.elf
#
# 1. Test the flags of ACPI MADT CPUs (Local APIC and Local x2APIC) with "bit 0 (Enabled) set" instead of "== 1".
#    seL4 (acpi_madt_scan in src/plat/pc99/machine/acpi.c) counts only CPUs whose flags are exactly 1.
#    Cloud Hypervisor sets Online Capable (bit 1) in addition to Enabled (create_madt in vmm/src/cpu.rs),
#    so seL4 finds no CPU and stops with "No CPUs detected". Linux looks only at bit 0. In machine code:
#      cmpl $0x1, madt_entry+N(%rip)  83 3d <disp32> 01     ->  testb $0x1, madt_entry+N(%rip)  f6 05 <disp32> 01
#      jne  skip                      75 xx / 0f 85 <rel32>  ->  je   skip                        74 xx / 0f 84 <rel32>
#    The instruction lengths are the same, so disp32 (relative to the next instruction) and branch targets stay valid. flags is 32 bits,
#    but bit 0 can be read from the low byte (little endian).
#
# 2. Use the TSC frequency if the VMM reports it through CPUID 0x40000010 (EAX in kHz; a KVM VMM convention, also used by Linux).
#    seL4 (tsc_init in src/plat/pc99/machine/hardware.c) reads an MSR on some Intel models and otherwise measures with the PIT
#    (i8254 on port 0x40). Cloud Hypervisor has no PIT, so pit_wait_wraparound never returns
#    (it stops after "Mapping kernel window is done"). Replace the start of tsc_init (the part that builds and compares the model table) with:
#      If EAX of CPUID 0x40000000 (max leaf) is >= 0x40000010 and EAX of CPUID 0x40000010 is nonzero, return kHz / 1000.
#      Otherwise, set up the original function frame (rbp, r13, r12, rbx, 0x58 bytes) and jump to the original PIT measurement.
#    The MSR path (some real Intel machines) is no longer used, but the PIT path can measure too (QEMU takes the PIT path anyway).
#    The MCS kernel does not measure the APIC frequency (does not use the PIT) if it can use TSC deadline for the local APIC timer.
#
# Checks that each original byte sequence is found exactly once. Fails if not found because the SDK changed
# (silently continuing without patching would make it hard to see why it does not boot outside QEMU). Does nothing if already patched.

def hex(s) = [s.delete(" ")].pack("H*")

# New start of tsc_init for 2. Replaces ORIG_LEN bytes (from the original start up to just before the PIT measurement)
# and fills the rest with int3
TSC_ORIG_HEAD = hex("48b8 1e000000 1a000000 55 4889e5 4155 4154 53 4883ec58 48894598 803d")
TSC_ORIG_PIT = hex("be34000000 bf43000000") # mov $0x34,%esi; mov $0x43,%edi (out8(PIT_MODE, 0x34) in pit_init)
TSC_ORIG_LEN = 0xb5

def tsc_code
  orig = hex("5b 55 4889e5 4155 4154 53 4883ec58") # pop rbx; original function frame
  fast = hex("5b 31d2 b9e8030000 f7f1 c3")         # pop rbx; xor edx,edx; mov ecx,1000; div ecx; ret
  max_leaf = hex("53 b800000040 0fa2 3d10000040") # push rbx; mov $0x40000000,%eax; cpuid; cmp $0x40000010,%eax
  tsc_leaf = hex("b810000040 0fa2 85c0")          # mov $0x40000010,%eax; cpuid; test %eax,%eax
  # The jb / jz (2 bytes) target orig follows fast. Relative distances are counted from the instruction after the branch
  to_orig_from_jz = fast.bytesize
  to_orig_from_jb = tsc_leaf.bytesize + 2 + fast.bytesize
  code = max_leaf + [0x72, to_orig_from_jb].pack("Cc") + tsc_leaf + [0x74, to_orig_from_jz].pack("Cc") + fast + orig
  jmp_end = code.bytesize + 5
  code += [0xe9, TSC_ORIG_LEN - jmp_end].pack("Cl<") # jmp to the original PIT measurement
  raise "tsc_init patch too long" if code.bytesize > TSC_ORIG_LEN
  code + ("\xcc".b * (TSC_ORIG_LEN - code.bytesize))
end

def count(data, pattern)
  n = 0
  pos = 0
  while (i = data.index(pattern, pos))
    n += 1
    pos = i + 1
  end
  n
end

# The MADT compare instruction. The position of madt_entry (disp32) differs by kernel configuration (debug and smp-debug; CPUS in runtime.mk),
# so search with those 4 bytes as wildcards and check that the surrounding instruction bytes identify exactly one location
def madt(name, cmp_after, jump_from, jump_to)
  { name:, from: /\x83\x3d(.{4})#{Regexp.escape(hex(cmp_after + jump_from))}/mn,
    to: /\xf6\x05(.{4})#{Regexp.escape(hex(cmp_after + jump_to))}/mn,
    to_bytes: ->(disp) { hex("f605") + disp + hex(cmp_after + jump_to) }, note: "flags == 1 -> flags & 1" }
end

PATCH_SETS = {
  "debug" => [
    madt("MADT Local x2APIC flags", "01", "75a2", "74a2"),
    madt("MADT Local APIC flags", "01", "0f8542ffffff", "0f8442ffffff"),
  ],
  # The release kernel compiles the Local APIC test the other way round (je after cmpl $0x1 jumps to the counting side),
  # so change je to jne (jump to the counting side when bit 0 is set)
  "release" => [
    madt("MADT Local x2APIC flags", "01", "75cb", "74cb"),
    madt("MADT Local APIC flags", "01", "747a", "757a"),
  ],
}.freeze

path = ARGV.fetch(0) { abort "usage: ruby sel4_patch.rb KERNEL_ELF" }
data = File.binread(path).b
changed = false

# Which kernel variant: pick the set where, for every fix, either the original or the patched bytes occur exactly once
found = ->(p) { data.scan(p[:from]).size + data.scan(p[:to]).size == 1 }
kind, patches = PATCH_SETS.find { |_, ps| ps.all?(&found) }
abort "sel4_patch: the MADT code of #{path} matches no known kernel (Microkit SDK 2.4.0 x86_64 debug or release?)" unless kind
puts "sel4_patch: #{kind} kernel"

patches.each do |p|
  from_n = data.scan(p[:from]).size
  if data.scan(p[:to]).size == 1 && from_n.zero?
    puts "sel4_patch: #{p[:name]}: already applied"
    next
  end
  abort "sel4_patch: #{p[:name]}: expected the original bytes once in #{path}, found #{from_n} " \
        "(is this the Microkit SDK 2.4.0 x86_64 debug or smp-debug kernel?)" unless from_n == 1
  m = p[:from].match(data)
  data[m.begin(0), m[0].bytesize] = p[:to_bytes].(m[1])
  changed = true
  puts "sel4_patch: #{p[:name]}: #{p[:note]}"
end

code = tsc_code
if count(data, code) == 1
  puts "sel4_patch: tsc_init: already applied"
else
  n = count(data, TSC_ORIG_HEAD)
  at = data.index(TSC_ORIG_HEAD)
  unless n == 1 && data.byteslice(at + TSC_ORIG_LEN, TSC_ORIG_PIT.bytesize) == TSC_ORIG_PIT
    abort "sel4_patch: tsc_init: the original code was not found once in #{path} (found #{n}; " \
          "is this the Microkit SDK 2.4.0 x86_64 debug or smp-debug kernel?)"
  end
  data[at, TSC_ORIG_LEN] = code
  changed = true
  puts "sel4_patch: tsc_init: use the VMM's TSC frequency (CPUID 0x40000010) before the PIT"
end

File.binwrite(path, data) if changed
