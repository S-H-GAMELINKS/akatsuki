/*
 * A small file that only calls sddf_lwip_init
 *
 * If net.c called it directly, gcc would keep the callee's declaration, including its argument types, in net.c's debug info.
 * Then timer_client_config_t would appear in two places, services.c and net.c, and acacia would treat them as
 * "different types with the same name" and stop. This file is compiled without debug info, like lwIP (Makefile).
 */
#include <stddef.h>
#include <sddf/network/lib_sddf_lwip.h>
#include "lwip/netif.h"

void akatsuki_lwip_init(void *lwip_config, void *net_config, void *timer_config, net_queue_handle_t rx,
                        net_queue_handle_t tx, sddf_lwip_netif_status_callback_fn netif_callback)
{
    sddf_lwip_init(lwip_config, net_config, timer_config, rx, tx, NULL, NULL, netif_callback, NULL, NULL, NULL);
    /*
     * Do not generate checksums on the loopback interface (127.0.0.1) (2026-12-24). Data is only handed over inside the same
     * Ruby PD, so it cannot be corrupted (Linux does not compute them on loopback either). In a 64KB response round trip,
     * checksum computation was 20% of the time (tcp_roundtrip_64KB in bench/micro). Receive checks are not done
     * on any interface anyway (lwipopts.h)
     */
    struct netif *lo = netif_find("lo0");
    if (lo) {
        NETIF_SET_CHECKSUM_CTRL(lo, NETIF_CHECKSUM_DISABLE_ALL);
    }
}
