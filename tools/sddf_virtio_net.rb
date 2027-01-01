# frozen_string_literal: true
#
# Copies the sDDF virtio-net driver (drivers/network/virtio/common/ethernet.c and ethernet.h) and fixes it so that it also
# works with virtio 1.x devices (Cloud Hypervisor) (docs/spec.md §12.7). Called by runtime.mk. The sDDF files are not modified.
#
#   ruby tools/sddf_virtio_net.rb SDDF_DRIVER_DIR OUT_DIR
#
# Fixes:
# 1. Feature bits: sDDF passes feature *numbers* (VIRTIO_NET_F_MAC = 5, VIRTIO_F_VERSION_1 = 32) directly as values to
#    virtio_transport_set_driver_features. As a result it actually accepts bits 0 and 2 (CSUM, GUEST_CSUM)
#    and does not accept VERSION_1 (bit 32). Convert the numbers to bits (accept only MAC and VERSION_1)
# 2. virtio header: with VERSION_1 the header is 12 bytes (including num_buffers; virtio 1.x 5.1.6). sDDF's is the
#    legacy 10-byte one. It worked because QEMU answers with 10 bytes to drivers that do not accept VERSION_1, but Cloud
#    Hypervisor always uses 12 bytes and stops with "DescriptorInvalidHeader". Add num_buffers and set it to 0 when sending
# 4. Device notification (queue notify): do not notify if the device has set VIRTQ_USED_F_NO_NOTIFY in the used ring (virtio
#    2.7.10; same as the Linux driver). A notification exits the VM and costs 26-29µs each, and QEMU sets this flag on the
#    receive queue while it has enough receive buffers. The sDDF driver notified every time (measured 2026-12-24)
# 3. Header table size: headers are indexed by descriptor number (0 to queue size - 1), but the table is only
#    half the queue size (the transmit table can overlap the receive table). Allocate the full queue size
# 5. Zero the queue region (hw_ring_buffer; a region with a fixed physical address, so seL4 does not zero it) before use.
#    The sDDF driver uses it without zeroing, but a machine reset (power PD restart) does not clear RAM, so the used ring
#    idx etc. from the previous boot remain and no longer match the driver's used_head (starting at 0). Print stale values if found
# 6. Notification for returned receive buffers: each time the sDDF driver finishes providing receive buffers, it asks
#    virt_rx to "notify me when you return some". So for every received packet a chain of notifications copy -> virt_rx ->
#    driver followed, and the low-priority Ruby PD could only run afterwards (about 6µs per round trip; 2026-12-24,
#    AKATSUKI_NET_TRACE). Ask only when fewer than half the buffers are with the device, and take back returned buffers
#    on every receive interrupt (rx_provide). When asking, re-check the queue afterwards as the sDDF protocol requires.
#    Which PD touches what is unchanged
# 7. Transmit completion interrupts: set VIRTQ_AVAIL_F_NO_INTERRUPT on the transmit queue (virtio 2.7.7; same as the Linux
#    driver) so that finished transmissions raise no interrupt. Each round trip brought two interrupts (transmit completion and
#    receive), and under KVM each cost an interrupt injection and a driver wakeup (2026-12-24, AKATSUKI_NET_TRACE). Sent buffers
#    are reclaimed on every transmit notification (virt_tx) and every receive interrupt (tx_return). When buffers given to
#    the device but not yet reclaimed reach TX_IRQ_OUTSTANDING (32), re-enable the interrupt and reclaim again after
#    clearing the flag (for those finished meanwhile).
#    At most 31 remain unreclaimed, so the client's buffers (512) never run out
# 8. Physical address of the queue region: on x86, sDDF hard-codes 0x7a000000 (about 1.9GiB), so VMs smaller than 2GiB
#    could not boot. Use AKATSUKI_NET_RINGS_PADDR in runtime/include/dma_layout.h (runtime.mk passes it with -include;
#    hw_net_rings in meta.py is placed at the same address)
#
# Checks that each original string occurs exactly once, and stops otherwise (so we notice when sDDF changes).

REPLACEMENTS = {
  "ethernet.h" => [
    ["    uint16_t csum_offset; /* Offset after that to place checksum */\n",
     "    uint16_t csum_offset; /* Offset after that to place checksum */\n" \
     "    uint16_t num_buffers; /* Akatsuki: VIRTIO_F_VERSION_1 header (12 bytes) */\n"],
  ],
  "ethernet.c" => [
    ["virtio_transport_set_driver_features(&dev, 0, VIRTIO_NET_F_MAC);",
     "virtio_transport_set_driver_features(&dev, 0, BIT(VIRTIO_NET_F_MAC)); /* Akatsuki: a bit, not its number */"],
    ["virtio_transport_set_driver_features(&dev, 1, VIRTIO_F_VERSION_1);",
     "virtio_transport_set_driver_features(&dev, 1, BIT(VIRTIO_F_VERSION_1 - 32)); /* Akatsuki: a bit, not its number */"],
    ["            hdr->csum_offset = 0;\n",
     "            hdr->csum_offset = 0;\n            hdr->num_buffers = 0; /* Akatsuki */\n"],
    ["size_t tx_headers_size = ((tx_q_driver_capacity / 2) * sizeof(virtio_net_hdr_t));",
     "size_t tx_headers_size = (tx_q_driver_capacity * sizeof(virtio_net_hdr_t)); /* Akatsuki: indexed by descriptor */"],
    ["size_t rx_headers_size = ((rx_q_driver_capacity / 2) * sizeof(virtio_net_hdr_t));",
     "size_t rx_headers_size = (rx_q_driver_capacity * sizeof(virtio_net_hdr_t)); /* Akatsuki: indexed by descriptor */"],
    ["        virtio_transport_queue_notify(&dev, VIRTIO_NET_RX_QUEUE);",
     "        __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Akatsuki: honour VIRTQ_USED_F_NO_NOTIFY (virtio 2.7.10) */\n" \
     "        if (!(rx_virtq.used->flags & VIRTQ_USED_F_NO_NOTIFY))\n" \
     "            virtio_transport_queue_notify(&dev, VIRTIO_NET_RX_QUEUE);"],
    ["        virtio_transport_queue_notify(&dev, VIRTIO_NET_TX_QUEUE);",
     "        __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Akatsuki: honour VIRTQ_USED_F_NO_NOTIFY (virtio 2.7.10) */\n" \
     "        if (!(tx_virtq.used->flags & VIRTQ_USED_F_NO_NOTIFY))\n" \
     "            virtio_transport_queue_notify(&dev, VIRTIO_NET_TX_QUEUE);"],
    ["        net_request_signal_free(&rx_queue);\n" \
     "        reprocess = false;\n" \
     "\n" \
     "        if (!net_queue_empty_free(&rx_queue) && !virtio_avail_full(&rx_virtq, &rx_ialloc_desc)) {\n" \
     "            net_cancel_signal_free(&rx_queue);\n" \
     "            reprocess = true;\n" \
     "        }\n",
     "        reprocess = false;\n" \
     "        /* Akatsuki: ask virt_rx to signal returned buffers only when the device has less than half of them\n" \
     "         * (otherwise they are picked up at the next RX interrupt; handle_irq calls rx_provide) */\n" \
     "        if ((uint16_t)(rx_virtq.avail->idx - rx_virtq.used_head) < rx_virtq.num / 4) {\n" \
     "            net_request_signal_free(&rx_queue);\n" \
     "            if (!net_queue_empty_free(&rx_queue) && !virtio_avail_full(&rx_virtq, &rx_ialloc_desc)) {\n" \
     "                net_cancel_signal_free(&rx_queue);\n" \
     "                reprocess = true;\n" \
     "            }\n" \
     "        } else {\n" \
     "            net_cancel_signal_free(&rx_queue);\n" \
     "        }\n"],
    ["        tx_return();\n        tx_provide();\n        rx_return();\n",
     "        tx_return();\n        tx_provide();\n        rx_return();\n" \
     "        rx_provide(); /* Akatsuki: take the buffers virt_rx returned without a signal */\n"],
    ["    ialloc_init(&rx_ialloc_desc, rx_descriptors, rx_q_driver_capacity);\n",
     "    /* Akatsuki: clear the virtqueues left by the previous boot (a machine reset keeps RAM) */\n" \
     "    if (rx_virtq.used->idx || rx_virtq.avail->idx || tx_virtq.used->idx || tx_virtq.avail->idx) {\n" \
     "        sddf_dprintf(\"ETH|INFO: virtqueues left by the previous boot (rx used %u avail %u, tx used %u avail %u); \"\n" \
     "                     \"clearing them\\n\", rx_virtq.used->idx, rx_virtq.avail->idx, tx_virtq.used->idx,\n" \
     "                     tx_virtq.avail->idx);\n" \
     "    }\n" \
     "    for (size_t i = 0; i < HW_RING_SIZE / sizeof(uint64_t); i++) {\n" \
     "        ((volatile uint64_t *)hw_ring_buffer_vaddr)[i] = 0;\n" \
     "    }\n" \
     "    ialloc_init(&rx_ialloc_desc, rx_descriptors, rx_q_driver_capacity);\n"],
    ["    ialloc_init(&tx_ialloc_desc, tx_descriptors, tx_q_driver_capacity);\n",
     "    ialloc_init(&tx_ialloc_desc, tx_descriptors, tx_q_driver_capacity);\n" \
     "    tx_virtq.avail->flags = VIRTQ_AVAIL_F_NO_INTERRUPT; /* Akatsuki: see tx_irq_mode */\n"],
    ["static void handle_irq()\n",
     "/* Akatsuki: interrupts for completed transmissions only while many buffers are outstanding; completed buffers are\n" \
     " * otherwise reclaimed on every transmit request and every RX interrupt */\n" \
     "#define TX_IRQ_OUTSTANDING 32\n" \
     "static void tx_irq_mode(void)\n" \
     "{\n" \
     "    uint16_t outstanding = (uint16_t)(tx_virtq.avail->idx - tx_virtq.used_head);\n" \
     "    if (outstanding >= TX_IRQ_OUTSTANDING) {\n" \
     "        if (tx_virtq.avail->flags & VIRTQ_AVAIL_F_NO_INTERRUPT) {\n" \
     "            tx_virtq.avail->flags = 0;\n" \
     "            __atomic_thread_fence(__ATOMIC_SEQ_CST);\n" \
     "            tx_return(); /* the ones completed while interrupts were off */\n" \
     "        }\n" \
     "    } else {\n" \
     "        tx_virtq.avail->flags = VIRTQ_AVAIL_F_NO_INTERRUPT;\n" \
     "    }\n" \
     "}\n" \
     "\n" \
     "static void handle_irq()\n"],
    ["        rx_provide(); /* Akatsuki: take the buffers virt_rx returned without a signal */\n",
     "        rx_provide(); /* Akatsuki: take the buffers virt_rx returned without a signal */\n" \
     "        tx_irq_mode(); /* Akatsuki */\n"],
    ["    } else if (ch == config.virt_tx.id) {\n        tx_provide();\n",
     "    } else if (ch == config.virt_tx.id) {\n" \
     "        tx_return(); /* Akatsuki: reclaim completed buffers (no TX completion interrupts; tx_irq_mode) */\n" \
     "        tx_provide();\n" \
     "        tx_irq_mode(); /* Akatsuki */\n"],
    ["    hw_ring_buffer_paddr = 0x7a000000;\n",
     "    hw_ring_buffer_paddr = AKATSUKI_NET_RINGS_PADDR; /* Akatsuki: runtime/include/dma_layout.h */\n"],
  ],
}.freeze

src, out = ARGV
abort "usage: ruby sddf_virtio_net.rb SDDF_DRIVER_DIR OUT_DIR" unless src && out
Dir.mkdir(out) unless Dir.exist?(out)
REPLACEMENTS.each do |name, edits|
  text = File.read(File.join(src, name))
  edits.each do |from, to|
    n = text.scan(from).size
    abort "sddf_virtio_net: #{name}: expected once, found #{n}: #{from.strip}" unless n == 1
    text = text.sub(from) { to }
  end
  path = File.join(out, name)
  File.write(path, text) unless File.exist?(path) && File.read(path) == text
end
puts "sddf_virtio_net: #{out}: feature bits, VERSION_1 header (12 bytes), header tables, NO_NOTIFY, cleared virtqueues, lazy RX buffer signals, no TX completion interrupts, ring paddr"
