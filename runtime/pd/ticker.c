/*
 * ticker PD: watches deadlines instead of the timer driver on VMs without HPET (docs/spec.md §12.5;
 * ../include/ticker.h)
 *
 * The seL4 MCS scheduling context is replenished periodically via Microkit's period / budget (meta.py). Under MCS,
 * seL4_Yield means "treat the remaining budget as used up and sleep until the next replenishment", so this PD wakes
 * once per period. It keeps looping inside init() and never enters Microkit's receive wait (there is nothing to
 * receive). Once the timer driver decides to use HPET (TICK_MODE_HPET), it returns from init() and never wakes again.
 */
#include <stdint.h>
#include <microkit.h>
#include <sddf/util/arch_timestamp_counter.h>
#include <sddf/util/printf.h>
#include "ticker.h"

static volatile struct tick_shared *const shared = (volatile struct tick_shared *)TICK_SHARED_VADDR;

void init(void)
{
    for (;;) {
        seL4_Yield();
        uint32_t mode = shared->mode;
        if (mode == TICK_MODE_HPET || mode == TICK_MODE_NONE) {
            return;
        }
        if (mode != TICK_MODE_TICKER) {
            continue; /* wait for the timer driver to initialise */
        }
        shared->wakeups++;
        uint64_t deadline = shared->deadline;
        if (deadline != UINT64_MAX && sddf_read_counter() >= deadline) {
            shared->notifies++;
            microkit_notify(TICKER_CH);
        }
    }
}

void notified(microkit_channel ch)
{
    (void)ch;
}
