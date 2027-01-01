# frozen_string_literal: true
#
# Copies and fixes the sDDF network virtualisers (network/components/virt_rx.c and virt_tx.c) (called by runtime.mk). The sDDF
# files are not modified. Which PD touches what (region assignment) is unchanged.
#
#   ruby tools/sddf_net_virt.rb SDDF_COMPONENTS_DIR OUT_DIR
#
# Fixes:
# 1. Notification for returned receive buffers (virt_rx): each time sDDF's virt_rx finishes passing buffers returned by the
#    client (copy) to the driver, it asks copy to "notify me when you return some". So for every received packet a chain of
#    notifications copy -> virt_rx followed, and the low-priority Ruby PD could only run afterwards (about 5µs per round
#    trip; 2026-12-24, AKATSUKI_NET_TRACE).
#    Ask copy only when the driver is asking for buffers (the notify flag of the driver's free queue; the driver asks only when
#    fewer than half its buffers are with the device, see 6 in tools/sddf_virtio_net.rb). Buffers returned while not asking are
#    taken the next time this PD runs (the driver notifies it every time a packet is received). The driver starts asking
#    when it uses receive buffers (= when it notifies this PD of a receive), so this PD always sees the request the next time it runs.
#    When asking, re-check the queue afterwards as the sDDF protocol requires
# 2. Notification for sent transmit buffers (virt_tx): each time sDDF's virt_tx finishes passing buffers returned by the
#    driver to the client, it asks the driver to "notify me when you return some". So on every receive interrupt (transmit
#    completions arrive with the same interrupt) a chain driver -> virt_tx followed, and the low-priority Ruby PD could
#    only run afterwards (about 5.6µs per round trip).
#    Ask only when the client's buffers on hand (the length of the client's free queue) are below a quarter. Buffers returned
#    while not asking are taken the next time this PD runs (the client notifies it every time it sends). The client's buffers
#    on hand decrease only when the client sends (= when it notifies this PD of a transmit), so this PD always sees the
#    decrease the next time it runs. When asking, re-check the queue afterwards
#
# Checks that each original string occurs exactly once, and stops otherwise (so we notice when sDDF changes).

REPLACEMENTS = {
  "virt_rx.c" => [
    ["            net_request_signal_free(&state.rx_queue_clients[client]);\n" \
     "            reprocess = false;\n" \
     "\n" \
     "            if (!net_queue_empty_free(&state.rx_queue_clients[client])) {\n" \
     "                net_cancel_signal_free(&state.rx_queue_clients[client]);\n" \
     "                reprocess = true;\n" \
     "            }\n",
     "            reprocess = false;\n" \
     "            /* Akatsuki: ask the client to signal returned buffers only while the driver asks for buffers\n" \
     "             * (otherwise they are picked up the next time this PD runs: every received packet notifies it) */\n" \
     "            if (net_require_signal_free(&state.rx_queue_drv)) {\n" \
     "                net_request_signal_free(&state.rx_queue_clients[client]);\n" \
     "                if (!net_queue_empty_free(&state.rx_queue_clients[client])) {\n" \
     "                    net_cancel_signal_free(&state.rx_queue_clients[client]);\n" \
     "                    reprocess = true;\n" \
     "                }\n" \
     "            } else {\n" \
     "                net_cancel_signal_free(&state.rx_queue_clients[client]);\n" \
     "            }\n"],
  ],
  "virt_tx.c" => [
    ["        net_request_signal_free(&state.tx_queue_drv);\n" \
     "        reprocess = false;\n" \
     "\n" \
     "        if (!net_queue_empty_free(&state.tx_queue_drv)) {\n" \
     "            net_cancel_signal_free(&state.tx_queue_drv);\n" \
     "            reprocess = true;\n" \
     "        }\n",
     "        reprocess = false;\n" \
     "        /* Akatsuki: ask the driver to signal completed buffers only while a client has less than a quarter of its\n" \
     "         * buffers (otherwise they are picked up the next time this PD runs: every client transmit notifies it) */\n" \
     "        bool clients_low = false;\n" \
     "        for (int c = 0; c < config.num_clients; c++) {\n" \
     "            if (net_queue_length(state.tx_queue_clients[c].free) < state.tx_queue_clients[c].capacity / 4) {\n" \
     "                clients_low = true;\n" \
     "            }\n" \
     "        }\n" \
     "        if (clients_low) {\n" \
     "            net_request_signal_free(&state.tx_queue_drv);\n" \
     "            if (!net_queue_empty_free(&state.tx_queue_drv)) {\n" \
     "                net_cancel_signal_free(&state.tx_queue_drv);\n" \
     "                reprocess = true;\n" \
     "            }\n" \
     "        } else {\n" \
     "            net_cancel_signal_free(&state.tx_queue_drv);\n" \
     "        }\n"],
  ],
}.freeze

src, out = ARGV
abort "usage: ruby sddf_net_virt.rb SDDF_COMPONENTS_DIR OUT_DIR" unless src && out
Dir.mkdir(out) unless Dir.exist?(out)
REPLACEMENTS.each do |name, edits|
  text = File.read(File.join(src, name))
  edits.each do |from, to|
    n = text.scan(from).size
    abort "sddf_net_virt: #{name}: expected once, found #{n}: #{from.strip.lines.first}" unless n == 1
    text = text.sub(from) { to }
  end
  path = File.join(out, name)
  File.write(path, text) unless File.exist?(path) && File.read(path) == text
end
puts "sddf_net_virt: #{out}: lazy RX buffer signals (virt_rx), lazy TX completion signals (virt_tx)"
