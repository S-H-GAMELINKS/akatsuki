# frozen_string_literal: true
#
# Copies the sDDF NVMe driver (nvme.c in drivers/blk/nvme and the headers it reads) and fixes the physical addresses of the DMA regions.
# Called by runtime.mk. The sDDF files are not modified.
#
#   ruby tools/sddf_nvme.rb SDDF_DRIVER_DIR OUT_DIR
#
# On x86, sDDF hard-codes the queues, identify data and PRP tables at 0x5EDF0000- and 0x5F800000 (about 1.5GiB), so VMs
# smaller than 2GiB could not boot (2026-12-25). Use the addresses in runtime/include/dma_layout.h (runtime.mk passes it with
# -include; add_x86_nvme in meta.py places them at the same addresses). nvme.c includes its headers as "nvme.h" (searched
# relative to nvme.c), so copy all .c and .h files in the directory.
#
# Checks that each original string occurs exactly once, and stops otherwise (so we notice when sDDF changes).

REPLACEMENTS = {
  "nvme.h" => [
    ["#else /* ARM / x86 */\n" \
     "#define NVME_ASQ_PADDR        0x5EDF0000\n" \
     "#define NVME_ACQ_PADDR        0x5EDF1000\n" \
     "#define NVME_IO_SQ_PADDR      0x5EDF2000\n" \
     "#define NVME_IO_CQ_PADDR      0x5EDF3000\n" \
     "#define NVME_IDENTIFY_PADDR   0x5EDF4000\n" \
     "#define NVME_PRP_LIST_PADDR   0x5F800000\n",
     "#else /* ARM / x86 */\n" \
     "/* Akatsuki: runtime/include/dma_layout.h */\n" \
     "#define NVME_ASQ_PADDR        AKATSUKI_NVME_ASQ_PADDR\n" \
     "#define NVME_ACQ_PADDR        AKATSUKI_NVME_ACQ_PADDR\n" \
     "#define NVME_IO_SQ_PADDR      AKATSUKI_NVME_IO_SQ_PADDR\n" \
     "#define NVME_IO_CQ_PADDR      AKATSUKI_NVME_IO_CQ_PADDR\n" \
     "#define NVME_IDENTIFY_PADDR   AKATSUKI_NVME_IDENTIFY_PADDR\n" \
     "#define NVME_PRP_LIST_PADDR   AKATSUKI_NVME_PRP_LIST_PADDR\n"],
  ],
}.freeze

src, out = ARGV
abort "usage: ruby sddf_nvme.rb SDDF_DRIVER_DIR OUT_DIR" unless src && out
Dir.mkdir(out) unless Dir.exist?(out)
Dir.glob("*.{c,h}", base: src).sort.each do |name|
  text = File.binread(File.join(src, name)) # any encoding (some files contain non-ASCII characters)
  (REPLACEMENTS[name] || []).each do |from, to|
    n = text.scan(from).size
    abort "sddf_nvme: #{name}: expected once, found #{n}: #{from.lines.first.strip}" unless n == 1
    text = text.sub(from) { to }
  end
  path = File.join(out, name)
  File.binwrite(path, text) unless File.exist?(path) && File.binread(path) == text
end
REPLACEMENTS.each_key { |name| abort "sddf_nvme: #{name} is missing in #{src}" unless File.exist?(File.join(src, name)) }
puts "sddf_nvme: #{out}: DMA paddrs"
