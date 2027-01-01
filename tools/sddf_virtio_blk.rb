# frozen_string_literal: true
#
# Copies the sDDF virtio-blk driver (drivers/blk/virtio/block.c) and fixes it to accept VIRTIO_F_VERSION_1 as the virtio 1.x
# specification requires (docs/spec.md §12.7). Called by runtime.mk. The sDDF files are not modified.
#
#   ruby tools/sddf_virtio_blk.rb SDDF_DRIVER_DIR OUT_DIR
#
# The sDDF driver writes 0 to the driver features (accepts nothing). Not accepting VERSION_1 while talking through the
# virtio 1.x (modern) transport (runtime/pd/virtio_pci.c) violates the specification (virtio 1.x 6.1; the device may
# refuse). It worked because QEMU and Cloud Hypervisor do not refuse, but with a strict VMM FEATURES_OK is never set.
# Accept VERSION_1 only when the device offers it (other features are still not accepted). VERSION_1 does not change
# the layout of the request header or the config space (x86 is little-endian)
#
# Also, use the addresses in runtime/include/dma_layout.h for the physical addresses of the request and header regions (sDDF
# hard-codes 0x5fdf0000 and 0x5fff0000 on x86, about 1.5GiB, so VMs smaller than 2GiB could not boot) (runtime.mk passes it with -include;
# meta.py places them at the same addresses)
#
# Checks that the original string occurs exactly once, and stops otherwise (so we notice when sDDF changes).

REPLACEMENTS = {
  "block.c" => [
    ["    virtio_transport_set_driver_features(&dev, 1, 0);\n",
     "    /* Akatsuki: accept VIRTIO_F_VERSION_1 when the device offers it (virtio 1.x, 6.1) */\n" \
     "    virtio_transport_set_driver_features(&dev, 1,\n" \
     "                                         virtio_transport_get_device_features(&dev, 1) &\n" \
     "                                             (1u << (VIRTIO_F_VERSION_1 - 32)));\n"],
    ["    requests_paddr = 0x5fdf0000;\n",
     "    requests_paddr = AKATSUKI_BLK_REQUESTS_PADDR; /* Akatsuki: runtime/include/dma_layout.h */\n"],
    ["    virtio_headers_paddr = (uintptr_t)0x5fff0000;\n",
     "    virtio_headers_paddr = (uintptr_t)AKATSUKI_BLK_METADATA_PADDR; /* Akatsuki: runtime/include/dma_layout.h */\n"],
  ],
}.freeze

src, out = ARGV
abort "usage: ruby sddf_virtio_blk.rb SDDF_DRIVER_DIR OUT_DIR" unless src && out
Dir.mkdir(out) unless Dir.exist?(out)
REPLACEMENTS.each do |name, edits|
  text = File.read(File.join(src, name))
  edits.each do |from, to|
    n = text.scan(from).size
    abort "sddf_virtio_blk: #{name}: expected once, found #{n}: #{from.strip}" unless n == 1
    text = text.sub(from) { to }
  end
  path = File.join(out, name)
  File.write(path, text) unless File.exist?(path) && File.read(path) == text
end
puts "sddf_virtio_blk: #{out}: accept VIRTIO_F_VERSION_1, DMA paddrs"
