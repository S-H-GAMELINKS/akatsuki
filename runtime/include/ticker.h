/*
 * Definition of the page shared by the timer driver (pd/timer.c) and the ticker PD (pd/ticker.c) (docs/spec.md §12.5;
 * keep in sync with meta.py)
 *
 * On VMs without HPET (Cloud Hypervisor, etc.) there is no timer device whose interrupts a user-space PD can receive
 * (no PIT, HPET or RTC periodic interrupt, and the local APIC timer is used by the seL4 kernel). So the seL4 MCS
 * scheduler is used as the clock: the ticker PD has a period (TICKER_PERIOD_US) and a small budget, gives up its
 * budget with seL4_Yield and sleeps until the next replenishment (next period). The kernel keeps the replenishment
 * time with the local APIC timer (TSC deadline).
 * Each time it wakes, it compares the nearest deadline written by the timer driver (a TSC value) with the current TSC,
 * and notifies the timer driver if it has passed.
 * Deadline precision is coarsened by the period (up to TICKER_PERIOD_US late).
 */
#pragma once

#include <stdint.h>

#define TICK_SHARED_VADDR 0x51000000ul
/* Channel number on the timer driver side (does not overlap client numbers acacia assigns automatically; below 62 in Microkit) */
#define TICKER_DRIVER_CH 61
/* Channel number on the ticker PD side */
#define TICKER_CH 0
/* Same value as the ticker PD's period (microseconds) in meta.py */
#define TICKER_PERIOD_US 1000

#define TICK_MODE_UNKNOWN 0 /* before timer driver initialisation */
#define TICK_MODE_HPET 1    /* uses HPET interrupts. No ticker needed */
#define TICK_MODE_TICKER 2  /* checks deadlines at the ticker period */
#define TICK_MODE_NONE 3    /* neither HPET nor TSC frequency (deadlines cannot be handled) */

struct tick_shared {
    volatile uint32_t mode;
    uint32_t reserved;
    /* Nearest deadline (a TSC value). UINT64_MAX means none. Written by the timer driver, read by the ticker */
    volatile uint64_t deadline;
    /* Counted by the ticker (approximate; for display) */
    volatile uint64_t wakeups;
    volatile uint64_t notifies;
};
