/*
 * Definition of the page shared by the preemptor PD and the ruby PD
 * x86_64 only.
 */
#pragma once

#include <stdint.h>
#include <sel4/sel4.h>

#define CTX_WORDS (sizeof(seL4_UserContext) / sizeof(seL4_Word))

/* Kinds of request from the ruby PD to the preemptor */
#define REQ_NONE   0
#define REQ_RESUME 1 /* resume the ruby PD with the resume context */
#define REQ_YIELD  2 /* switch now */
#define REQ_PROFILE_DUMP 3 /* print the profile (AKATSUKI_PROFILE=1) results */

struct preempt_shared {
    /* Written by the ruby PD */
    volatile uint64_t ready;
    volatile uint64_t trampoline_pc;
    volatile uint64_t trampoline_sp;
    volatile uint64_t request;

    /* Written by both */
    volatile uint64_t in_critical; /* no switching while non-zero (nesting depth) */
    volatile uint64_t pending;     /* 1 if a tick arrived while switching was disabled */

    /* Statistics written by the preemptor */
    volatile uint64_t ticks;
    volatile uint64_t preemptions;
    volatile uint64_t deferred;

    /* Watchdog (restart.h). Written by the ruby PD, read by the preemptor */
    volatile uint64_t heartbeat;      /* incremented every second by a Ruby thread (akatsuki-watchdog) */
    volatile uint64_t watchdog_ticks; /* treated as stuck if heartbeat does not change for this many ticks (10ms). 0 disables */

    /* Profile (AKATSUKI_PROFILE=1). When the ruby PD sets it to 1, the preemptor samples the ruby PD's rip every 1ms */
    volatile uint64_t profile;

    seL4_UserContext saved;  /* preemptor -> ruby: context of the interrupted thread */
    seL4_UserContext resume; /* ruby -> preemptor: context of the next thread to resume */
};

static inline void ctx_copy(seL4_UserContext *dst, const seL4_UserContext *src)
{
    volatile seL4_Word *d = (volatile seL4_Word *)dst;
    const volatile seL4_Word *s = (const volatile seL4_Word *)src;
    for (unsigned i = 0; i < CTX_WORDS; i++) {
        d[i] = s[i];
    }
}

static inline void full_fence(void)
{
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
}
