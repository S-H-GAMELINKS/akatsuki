/*
 * Akatsuki timer driver (sDDF timer protocol; docs/spec.md §12.5)
 *
 * Based on sDDF's drivers/timer/tsc_hpet/timer.c (Copyright 2025, UNSW, BSD-2-Clause), modified to also work on VMs
 * without HPET. The protocol seen by clients (preemptor, ruby, power, the NVMe driver) is the same:
 *   SDDF_TIMER_GET_TIME     current time (nanoseconds). From the TSC if its frequency is known, otherwise from
 *                           the HPET main counter
 *   SDDF_TIMER_SET_TIMEOUT  notify that channel after delta nanoseconds
 *
 * The deadline source (clockevent) is chosen at startup:
 *   If there is an HPET (QEMU q35 / i440FX), the HPET comparator 0 interrupt (IOAPIC pin 2). Same as the sDDF driver
 *   If there is no HPET (Cloud Hypervisor etc.) but the TSC frequency is known, the periodic notification of the
 *   ticker PD (pd/ticker.c).
 *     Deadlines are kept as TSC values, and the nearest is written to a shared page (../include/ticker.h). Precision
 *     is the ticker period (1ms)
 *   If neither, deadlines cannot be handled (an error is printed; GET_TIME returns 0)
 * Whether an HPET exists is checked with its capabilities register (an address with no device reads as 0 or all ones).
 */
#include <stdint.h>
#include <microkit.h>
#include <sddf/util/arch_timestamp_counter.h>
#include <sddf/util/printf.h>
#include <sddf/resources/device.h>
#include <sddf/timer/protocol.h>
#include <sddf/timer/timer_driver.h>
#include <sddf/timer/config.h>
#include <sddf/util/si_units.h>
#include "ticker.h"

/* Documents referenced:
 * 1. IA-PC HPET (High Precision Event Timers) Specification
 */

__attribute__((__section__(".device_resources"), retain, used)) device_resources_t device_resources;

typedef struct __attribute__((packed)) hpet_timer {
    uint64_t config;
    uint64_t comparator;
    uint64_t fsb_irr;
    char padding[8];
} hpet_timer_t;

/* General HPET config bits */
#define ENABLE_CNF 0
#define LEG_RT_CNF 1
/* General HPET capability bits */
#define LEG_RT_CAP 15
#define COUNT_SIZE_CAP 13
/* HPET timer config register bits */
#define TN_INT_TYPE_CNF 1
#define TN_INT_ENB_CNF 2
#define TN_TYPE_CNF 3
#define TN_SIZE_CAP 5
#define TN_32MODE_CNF 8
#define TN_FSB_EN_CNF 14

/* [1] 2.3.4: the main counter period (femtoseconds) is nonzero and at most 100 nanoseconds (0x05F5E100 femtoseconds) */
#define HPET_MAX_PERIOD_FS 0x05F5E100ull

#define HPET_GENERAL_CAP_ID_REG 0x0
#define HPET_GENERAL_CONFIG_REG 0x10
#define HPET_MAIN_COUNTER_REG 0xF0
#define HPET_TIMER0_OFFSET 0x100

/* Must match meta.py (add_x86_hpet of acacia's sDDFTimer) */
#define IRQ_CH 0
static const uintptr_t HPET_REGION = 0x50000000;

static volatile struct tick_shared *const tick = (volatile struct tick_shared *)TICK_SHARED_VADDR;

static volatile hpet_timer_t *timer_0;
static uint64_t hpet_freq = 0;
static uint64_t tsc_freq = 0;
static uint32_t mode = TICK_MODE_UNKNOWN;

#define MAX_TIMEOUTS SDDF_TIMER_MAX_CLIENTS

/* Deadline: the HPET main counter value with HPET, the TSC value with ticker */
static uint64_t timeouts[MAX_TIMEOUTS];

static volatile uint64_t *hpet_reg(uintptr_t offset)
{
    return (volatile uint64_t *)(HPET_REGION + offset);
}

static uint64_t get_hpet_ticks(void)
{
    return *hpet_reg(HPET_MAIN_COUNTER_REG);
}

/* Current value of the clock deadlines are measured against */
static uint64_t event_now(void)
{
    return mode == TICK_MODE_HPET ? get_hpet_ticks() : sddf_read_counter();
}

static uint64_t ns_to_event_ticks(uint64_t ns)
{
    return mode == TICK_MODE_HPET ? ns_to_ticks(ns, hpet_freq) : ns_to_ticks(ns, tsc_freq);
}

static void set_next(uint64_t next)
{
    if (mode == TICK_MODE_HPET) {
        if (next != UINT64_MAX) {
            timer_0->comparator = next;
        }
    } else {
        tick->deadline = next;
    }
}

static void process_timeouts(uint64_t now)
{
    uint64_t next = UINT64_MAX;
    for (int i = 0; i < MAX_TIMEOUTS; i++) {
        if (timeouts[i] <= now) {
            sddf_notify(i);
            timeouts[i] = UINT64_MAX;
        } else if (timeouts[i] < next) {
            next = timeouts[i];
        }
    }
    set_next(next);
}

static bool hpet_present(void)
{
    uint64_t capability = *hpet_reg(HPET_GENERAL_CAP_ID_REG);
    uint64_t period_fs = capability >> 32;
    if (capability == 0 || capability == UINT64_MAX || period_fs == 0 || period_fs > HPET_MAX_PERIOD_FS) {
        return false;
    }
    /* The main counter is 64-bit and comparator 0 can route its interrupt to IOAPIC pin 2 (LegacyReplacementRoute) */
    if (!(capability & BIT(COUNT_SIZE_CAP)) || !(capability & BIT(LEG_RT_CAP))) {
        sddf_printf("TIMER DRIVER|INFO: HPET without a 64-bit counter or legacy routing; not used\n");
        return false;
    }
    hpet_freq = FS_IN_S / period_fs;
    return true;
}

static bool hpet_init(void)
{
    volatile uint64_t *general_config_reg = hpet_reg(HPET_GENERAL_CONFIG_REG);
    *general_config_reg = 0;

    timer_0 = (volatile hpet_timer_t *)(HPET_REGION + HPET_TIMER0_OFFSET);
    uint64_t t0_cfg = timer_0->config;
    if (!(t0_cfg & BIT(TN_SIZE_CAP))) {
        sddf_printf("TIMER DRIVER|INFO: HPET comparator 0 is not 64-bit; not used\n");
        return false;
    }
    t0_cfg &= ~BIT(TN_FSB_EN_CNF);  /* do not deliver via FSB (MSI) */
    t0_cfg &= ~BIT(TN_INT_TYPE_CNF); /* edge */
    t0_cfg |= BIT(TN_INT_ENB_CNF);   /* raise interrupts */
    t0_cfg &= ~BIT(TN_32MODE_CNF);   /* 64-bit comparator */
    t0_cfg &= ~BIT(TN_TYPE_CNF);     /* not periodic */
    timer_0->config = t0_cfg;

    *hpet_reg(HPET_MAIN_COUNTER_REG) = 0;
    *general_config_reg |= BIT(ENABLE_CNF);
    /* LegacyReplacementRoute: the comparator 0 interrupt always arrives at IOAPIC pin 2 */
    *general_config_reg |= BIT(LEG_RT_CNF);
    return true;
}

void init(void)
{
    for (int i = 0; i < MAX_TIMEOUTS; i++) {
        timeouts[i] = UINT64_MAX;
    }
    tsc_freq = sddf_read_freq();

    if (hpet_present() && hpet_init()) {
        mode = TICK_MODE_HPET;
        microkit_deferred_irq_ack(IRQ_CH);
        if (tsc_freq) {
            sddf_printf("TIMER DRIVER|INFO: clocksource TSC (%lu kHz), clockevent HPET\n", tsc_freq / 1000);
        } else {
            sddf_printf("TIMER DRIVER|INFO: clocksource HPET (TSC frequency unknown; reading the time is slower), "
                        "clockevent HPET\n");
        }
    } else if (tsc_freq) {
        mode = TICK_MODE_TICKER;
        tick->deadline = UINT64_MAX;
        sddf_printf("TIMER DRIVER|INFO: no HPET; clocksource TSC (%lu kHz), clockevent ticker PD (%u us period)\n",
                    tsc_freq / 1000, TICKER_PERIOD_US);
    } else {
        mode = TICK_MODE_NONE;
        sddf_printf("TIMER DRIVER|ERROR: no HPET and the TSC frequency is unknown; timeouts will not fire\n");
    }
    tick->mode = mode;
}

seL4_MessageInfo_t protected(microkit_channel ch, microkit_msginfo msginfo)
{
    switch (microkit_msginfo_get_label(msginfo)) {
    case SDDF_TIMER_GET_TIME: {
        uint64_t ns = 0;
        if (tsc_freq) {
            ns = ticks_to_ns(sddf_read_counter(), tsc_freq);
        } else if (mode == TICK_MODE_HPET) {
            ns = ticks_to_ns(get_hpet_ticks(), hpet_freq);
        }
        microkit_mr_set(0, ns);
        return microkit_msginfo_new(0, 1);
    }
    case SDDF_TIMER_SET_TIMEOUT: {
        if (mode == TICK_MODE_NONE || ch >= MAX_TIMEOUTS) {
            return microkit_msginfo_new(0, 0);
        }
        uint64_t now = event_now();
        timeouts[ch] = now + ns_to_event_ticks(microkit_mr_get(0));
        process_timeouts(now);
        return microkit_msginfo_new(0, 0);
    }
    default:
        return microkit_msginfo_new(0, 0);
    }
}

void notified(microkit_channel ch)
{
    if (ch == IRQ_CH && mode == TICK_MODE_HPET) {
        microkit_deferred_irq_ack(IRQ_CH);
    } else if (ch != TICKER_DRIVER_CH || mode != TICK_MODE_TICKER) {
        return;
    }
    process_timeouts(event_now());
}
