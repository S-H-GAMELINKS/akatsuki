/*
 * preemptor PD (parent): forcibly switches threads of the child ruby PD
 *
 *   - ticks come from sDDF timer deadlines (preemptor is an sDDF timer client)
 *   - if switching is disabled in the ruby PD, only record a pending switch without touching the TCB. While switching
 *     is disabled, the ruby PD may be blocked waiting on the PD's notification (idle, waiting on the tx queue). With
 *     one core, the ruby PD is not running while preemptor runs, so in_critical can be read directly
 */
#include <stdint.h>
#include <os/sddf.h>
#include <sddf/timer/client.h>
#include <sddf/timer/config.h>
#include "preempt.h"
#include "restart.h"
#include "akatsuki_config.h" /* AKATSUKI_CPUS */

/* Must match meta.py */
#define RUBY_CH 10
#define POWER_CH 11
#define RUBY_CHILD_ID 0
#define TICK_NS (10ULL * 1000 * 1000) /* 10ms */

#define RUBY_TCB (BASE_TCB_CAP + RUBY_CHILD_ID)

__attribute__((__section__(".timer_client_config"))) timer_client_config_t timer_config;

uintptr_t shared_vaddr;
#define SHARED ((struct preempt_shared *)shared_vaddr)
/* Shared memory used to tell the power PD why it stopped (restart.h) */
uintptr_t restart_report_vaddr;
#define REPORT ((struct restart_report *)restart_report_vaddr)

/* The ruby PD has stopped (fault, or stopped by the watchdog). No more switching (rewriting the TCB would make it run
 * again) */
static int ruby_dead;
/* Watchdog: the last heartbeat seen and the number of ticks it did not change */
static uint64_t wd_last;
static uint64_t wd_stalled;

static void put_hex64(uint64_t x)
{
    char buf[19];
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = 0; i < 16; i++) {
        unsigned d = (x >> (60 - 4 * i)) & 0xf;
        buf[2 + i] = d < 10 ? '0' + d : 'a' + d - 10;
    }
    buf[18] = '\0';
    microkit_dbg_puts(buf);
}

static int check(seL4_Error err, const char *what)
{
    if (err != seL4_NoError) {
        microkit_dbg_puts("preemptor: ");
        microkit_dbg_puts(what);
        microkit_dbg_puts(" failed\n");
        return -1;
    }
    return 0;
}

static void preempt(void)
{
    struct preempt_shared *s = SHARED;
    if (!s->ready || ruby_dead) {
        return;
    }
#if AKATSUKI_CPUS > 1
    /* With multiple cores (CPUS in runtime.mk) the ruby PD may be running on another core, so stop it before reading
     * (if the ruby PD entered a no-switch section after the read, we would switch in the middle of that section) */
    if (check(seL4_TCB_Suspend(RUBY_TCB), "suspend")) {
        return;
    }
    full_fence();
    if (s->in_critical) {
        s->pending = 1;
        s->deferred++;
        full_fence();
        check(seL4_TCB_Resume(RUBY_TCB), "resume");
        return;
    }
#else
    /* With one core, the ruby PD is stopped while preemptor runs, so it can be read directly */
    if (s->in_critical) {
        s->pending = 1;
        s->deferred++;
        return;
    }
    if (check(seL4_TCB_Suspend(RUBY_TCB), "suspend")) {
        return;
    }
#endif
    seL4_UserContext regs;
    if (check(seL4_TCB_ReadRegisters(RUBY_TCB, seL4_False, 0, CTX_WORDS, &regs), "read registers")) {
        check(seL4_TCB_Resume(RUBY_TCB), "resume");
        return;
    }
    ctx_copy(&s->saved, &regs);
    regs.rip = s->trampoline_pc;
    regs.rsp = (s->trampoline_sp & ~0xfULL) - 8; /* function-entry alignment (same as arch_redirect in arch.h) */
    s->in_critical = 1;
    s->pending = 0;
    s->preemptions++;
    full_fence();
    check(seL4_TCB_WriteRegisters(RUBY_TCB, seL4_True, 0, CTX_WORDS, &regs), "write registers");
}

/*
 * Profiling (AKATSUKI_PROFILE=1; prints the counts at the end)
 * Every 1ms, read the ruby PD's rip and count it by 16-byte address. With one core, the ruby PD is stopped while
 * preemptor runs, so its registers can be read directly (when it is waiting in the kernel, this is the address of that
 * call)
 */
#define PROF_TICK_NS (1000ULL * 1000) /* 1ms */
#define PROF_SUBTICKS (TICK_NS / PROF_TICK_NS)
#define PROF_SLOTS 65536
#define PROF_PROBES 64
static struct {
    uint64_t addr;
    uint64_t count;
} prof[PROF_SLOTS];
static uint64_t prof_samples, prof_lost;
static unsigned prof_subtick;

static void profile_sample(void)
{
    struct preempt_shared *s = SHARED;
    if (!s->ready || ruby_dead) {
        return;
    }
    seL4_UserContext regs;
    if (seL4_TCB_ReadRegisters(RUBY_TCB, seL4_False, 0, 1, &regs) != seL4_NoError) {
        return;
    }
    uint64_t addr = regs.rip & ~0xfULL;
    prof_samples++;
    uint64_t h = ((addr >> 4) * 0x9E3779B97F4A7C15ULL) >> 48; /* 16 bits = PROF_SLOTS */
    for (unsigned i = 0; i < PROF_PROBES; i++) {
        unsigned k = (unsigned)((h + i) & (PROF_SLOTS - 1));
        if (prof[k].addr == addr && prof[k].count) {
            prof[k].count++;
            return;
        }
        if (!prof[k].count) {
            prof[k].addr = addr;
            prof[k].count = 1;
            return;
        }
    }
    prof_lost++;
}

static void profile_dump(void)
{
    microkit_dbg_puts("prof: samples=");
    microkit_dbg_put32((uint32_t)prof_samples);
    microkit_dbg_puts(" lost=");
    microkit_dbg_put32((uint32_t)prof_lost);
    microkit_dbg_puts("\n");
    for (unsigned k = 0; k < PROF_SLOTS; k++) {
        if (prof[k].count) {
            microkit_dbg_puts("prof ");
            put_hex64(prof[k].addr);
            microkit_dbg_puts(" ");
            microkit_dbg_put32((uint32_t)prof[k].count);
            microkit_dbg_puts("\n");
        }
    }
    microkit_dbg_puts("prof: end\n");
}

static void resume_ruby(void)
{
    struct preempt_shared *s = SHARED;
    if (ruby_dead) {
        return;
    }
    if (check(seL4_TCB_Suspend(RUBY_TCB), "suspend")) {
        return;
    }
    seL4_UserContext regs;
    ctx_copy(&regs, &s->resume);
    s->pending = 0;
    s->in_critical = 0;
    full_fence();
    check(seL4_TCB_WriteRegisters(RUBY_TCB, seL4_True, 0, CTX_WORDS, &regs), "write registers");
}

static void print_stats(void)
{
    struct preempt_shared *s = SHARED;
    microkit_dbg_puts("preemptor: ticks=");
    microkit_dbg_put32(s->ticks);
    microkit_dbg_puts(" preemptions=");
    microkit_dbg_put32(s->preemptions);
    microkit_dbg_puts(" deferred=");
    microkit_dbg_put32(s->deferred);
    microkit_dbg_puts("\n");
}

/* Tell the power PD that the ruby PD has stopped (the power PD restarts it according to policy; restart.h) */
static void report_failure(uint64_t reason, uint64_t detail, uint64_t ip)
{
    ruby_dead = 1;
    REPORT->detail = detail;
    REPORT->ip = ip;
    full_fence();
    REPORT->reason = reason;
    full_fence();
    microkit_notify(POWER_CH);
}

/*
 * Watchdog: a Ruby thread (akatsuki-watchdog in ruby_main.c) increments heartbeat every second. If it does not change
 * for the configured time (AKATSUKI_WATCHDOG_TIMEOUT seconds), the Ruby threads are considered stuck: an infinite loop
 * in C (holding the GVL), an infinite loop in a no-switch section (lwIP etc.), or a scheduler deadlock
 */
static void watchdog_tick(void)
{
    struct preempt_shared *s = SHARED;
    uint64_t limit = s->watchdog_ticks;
    uint64_t hb = s->heartbeat;
    if (!limit || ruby_dead || hb != wd_last) {
        wd_last = hb;
        wd_stalled = 0;
        return;
    }
    if (++wd_stalled < limit) {
        return;
    }
    /* Stop it, then record where it stopped */
    seL4_UserContext regs = { 0 };
    check(seL4_TCB_Suspend(RUBY_TCB), "suspend");
    check(seL4_TCB_ReadRegisters(RUBY_TCB, seL4_False, 0, CTX_WORDS, &regs), "read registers");
    microkit_dbg_puts("preemptor: watchdog: Ruby threads have not run for ");
    microkit_dbg_put32((uint32_t)(limit * TICK_NS / 1000000000ULL));
    microkit_dbg_puts(" s (in_critical=");
    microkit_dbg_put32((uint32_t)s->in_critical);
    microkit_dbg_puts(" ip=");
    put_hex64(regs.rip);
    microkit_dbg_puts("); stopped the ruby PD\n");
    print_stats();
    report_failure(FAIL_WATCHDOG, 0, regs.rip);
}

void init(void)
{
    microkit_dbg_puts("preemptor: starting\n");
    if (!timer_config_check_magic(&timer_config)) {
        microkit_dbg_puts("preemptor: timer config is missing\n");
        return;
    }
    sddf_timer_set_timeout(timer_config.driver_id, TICK_NS);
}

void notified(microkit_channel ch)
{
    struct preempt_shared *s = SHARED;
    if (ch == timer_config.driver_id) {
        if (s->profile) {
            /* Count every 1ms; switching and the watchdog still run every 10ms */
            sddf_timer_set_timeout(timer_config.driver_id, PROF_TICK_NS);
            profile_sample();
            if (++prof_subtick < PROF_SUBTICKS) {
                return;
            }
            prof_subtick = 0;
        } else {
            sddf_timer_set_timeout(timer_config.driver_id, TICK_NS);
        }
        s->ticks++;
        /* Statistics (print_stats) are printed only on failure, not periodically (the serial line is also the rails
         * console screen, and PD debug output interrupts it without going through terminal handling (tty.c)) */
        watchdog_tick();
        preempt();
    } else if (ch == RUBY_CH) {
        uint64_t req = s->request;
        s->request = REQ_NONE;
        if (req == REQ_RESUME) {
            resume_ruby();
        } else if (req == REQ_YIELD) {
            preempt();
        } else if (req == REQ_PROFILE_DUMP) {
            s->profile = 0;
            profile_dump();
        }
    } else {
        microkit_dbg_puts("preemptor: unexpected channel\n");
    }
}

seL4_Bool fault(microkit_child child, microkit_msginfo msginfo, microkit_msginfo *reply_msginfo)
{
    (void)child;
    (void)reply_msginfo;
    seL4_Word label = microkit_msginfo_get_label(msginfo);
    uint64_t ip = 0;
    microkit_dbg_puts("preemptor: ruby faulted, label=");
    microkit_dbg_put32(label);
    if (label == seL4_Fault_VMFault) {
        ip = microkit_mr_get(seL4_VMFault_IP);
        microkit_dbg_puts(" addr=");
        put_hex64(microkit_mr_get(seL4_VMFault_Addr));
        microkit_dbg_puts(" ip=");
        put_hex64(ip);
    } else if (label == seL4_Fault_UserException) {
        ip = microkit_mr_get(seL4_UserException_FaultIP);
        microkit_dbg_puts(" ip=");
        put_hex64(ip);
    }
    microkit_dbg_puts("\n");
    print_stats();
    /* Do not reply (the ruby PD stays stopped). The power PD decides whether to restart */
    report_failure(FAIL_FAULT, label, ip);
    return seL4_False;
}
