/*
 * Wraps notified of the sDDF network PDs (rx/tx virtualisers, driver, copier) and records entry and exit timestamps
 * (for measurement; include/net_trace.h; NET_TRACE_PD is passed with -D). The sDDF sources are not changed; at compile
 * time notified is renamed to sddf_real_notified (runtime.mk)
 */
#include <stdint.h>
#include <microkit.h>
#include "net_trace.h"

uintptr_t net_trace_vaddr; /* setvar_vaddr in meta.py */

void sddf_real_notified(microkit_channel ch);

void notified(microkit_channel ch)
{
    net_trace_put(net_trace_vaddr, NET_TRACE_PD, NET_TRACE_ENTRY, ch);
    sddf_real_notified(ch);
    net_trace_put(net_trace_vaddr, NET_TRACE_PD, NET_TRACE_EXIT, ch);
}
