/*
 * Timestamp recording along the network path (for measurement, e.g. ext_roundtrip in bench/micro;
 * AKATSUKI_NET_TRACE=1)
 *
 * A shared region (net_trace in meta.py) is visible to the ruby PD and the network PDs (tx/rx virtualisers, driver, copier).
 * Each PD has its own record ring (TSC timestamp and event number), so PDs never contend for writes.
 * sDDF PDs record entry and exit of notified (pd/net_trace_wrap.c wraps sDDF's notified). The ruby PD records around sends
 * and waits (net.c, services.c). At exit the ruby PD sorts everything by time and prints the time between each event pair
 * (net_trace_report in net.c)
 */
#pragma once

#include <stdint.h>

#define NET_TRACE_RING 16384 /* power of 2 */

/* PD numbers */
#define NET_TRACE_RUBY 0
#define NET_TRACE_VIRT_TX 1
#define NET_TRACE_DRIVER 2
#define NET_TRACE_VIRT_RX 3
#define NET_TRACE_COPY 4
#define NET_TRACE_PDS 5

/* Event kinds (event number is (PD << 16) | (kind << 8) | channel) */
#define NET_TRACE_ENTRY 1 /* entry of notified */
#define NET_TRACE_EXIT 2  /* exit of notified */
#define NET_TRACE_SEND 3  /* ruby: after sending and notifying */
#define NET_TRACE_WAIT 4  /* ruby: before waiting for a notification */
#define NET_TRACE_WAKE 5  /* ruby: after waking on a notification */
#define NET_TRACE_RECV 6  /* ruby: after reading received data */

struct net_trace_entry {
    uint64_t tsc;
    uint32_t ev;
    uint32_t pad;
};

struct net_trace_ring {
    volatile uint64_t count; /* number written (ring position is count % NET_TRACE_RING) */
    uint64_t pad[7];
    struct net_trace_entry e[NET_TRACE_RING];
};

struct net_trace {
    volatile uint64_t enabled; /* set to 1 by the ruby PD */
    uint64_t pad[7];
    struct net_trace_ring ring[NET_TRACE_PDS];
};

static inline uint64_t net_trace_tsc(void)
{
    uint32_t lo, hi;
    __asm__ __volatile__("rdtsc" : "=a"(lo), "=d"(hi));
    return ((uint64_t)hi << 32) | lo;
}

static inline void net_trace_put(uintptr_t vaddr, unsigned pd, unsigned kind, unsigned ch)
{
    if (!vaddr) {
        return;
    }
    struct net_trace *t = (struct net_trace *)vaddr;
    if (!t->enabled) {
        return;
    }
    struct net_trace_ring *r = &t->ring[pd];
    uint64_t i = r->count;
    r->e[i & (NET_TRACE_RING - 1)].tsc = net_trace_tsc();
    r->e[i & (NET_TRACE_RING - 1)].ev = (pd << 16) | (kind << 8) | (ch & 0xff);
    r->count = i + 1;
}
