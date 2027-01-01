/*
 * power PD: ACPI power button, power-off, and restart on failure (docs/spec.md §11.4, §11.5)
 *
 * A cloud VM "shutdown" or QEMU's system_powerdown arrives as an ACPI power button event. This PD watches the power
 * button bit (PWRBTN_STS) of the ACPI PM1 status register and notifies the Ruby PD when pressed. The Ruby PD turns it
 * into SIGTERM (same as Docker's docker stop; Puma finishes in-flight requests before stopping). When Ruby finishes,
 * the Ruby PD tells this PD (PPC), and this PD powers off or reboots the machine.
 *
 * - Registers: the ACPI PM I/O ports of ICH9 (QEMU q35). The pci PD sets PMBASE to 0x600 (pcipd.c).
 *   PM1a_STS = PMBASE + 0 (16-bit), PM1a_CNT = PMBASE + 4 (16-bit; SLP_TYP is bits 10-12, SLP_EN is bit 13)
 * - The interrupt (SCI) is not used; it is polled every 200 ms with the sDDF timer. The power button enable bit
 *   (PWRBTN_EN in PM1_EN) is set (QEMU sets the status bit only when it is set). We do not switch to ACPI mode
 *   (SMI_CMD), so no SCI occurs
 * - The S5 SLP_TYP value is 0 on q35 (_S5 in QEMU's DSDT). Real hardware would require reading _S5 from the DSDT
 *
 * Cloud Hypervisor (hardware-reduced ACPI; no PM1 registers; docs/spec.md §12.9):
 * - At startup, write PWRBTN_EN in PM1_EN and read it back; if it is not set, assume there is no PM1 and use the GED
 *   (Generic Event Device)
 * - Reading the GED register (1 byte, memory) returns the accumulated event bits and resets them to 0. Bit 3 is the
 *   power button. Its location is 2^b - 0x13000, where b is the number of physical address bits (CPUID 0x80000008)
 *   (POWER_GED_* in meta.py). The GED interrupt is not used either; it is polled with the timer
 * - Power-off writes SLP_TYP 5 and SLP_EN ((5 << 2) | (1 << 5) = 0x34) to the sleep control register at 0x600
 *   (SLEEP_CONTROL_REG in the FADT; 8-bit). For reset, if the keyboard controller (CH has one too) is not enough,
 *   write 1 to the same register (RESET_REG)
 * - Stop timeout: if the Ruby PD has not finished within the configured time after the power button press (default 10
 *   seconds; the Ruby PD passes AKATSUKI_STOP_TIMEOUT by PPC), power off (same as Docker's docker stop sending SIGKILL
 *   after 10 seconds)
 *
 * Restart on failure (Docker's restart policy; restart.h):
 * - When the Ruby PD finishes (PPC), or preemptor reports a Ruby PD exception or the watchdog (notification),
 *   power off, or wait and then reset the machine, according to the policy (AKATSUKI_RESTART; default on-failure)
 * - When stopping via the power button, always power off (in Docker too, a container stopped with docker stop is not
 *   restarted)
 * - The wait doubles with each consecutive restart (1, 2, 4, ... seconds, up to 60 seconds; same idea as Docker).
 *   If it ran longer than STABLE_NS after boot, the count is reset to 0. The count is written to the last block of the
 *   configuration area on the data disk via the fs PD (it survives reset; Cloud Hypervisor also clears CMOS on reset,
 *   so CMOS is not used)
 * - Reset is done via the keyboard controller (0xFE to I/O port 0x64) (same as Linux reboot=kbd; q35 has it too)
 */
#include <stdbool.h>
#include <stdint.h>
#include <os/sddf.h>
#include <sddf/timer/client.h>
#include <sddf/timer/config.h>
#include "restart.h"

__attribute__((__section__(".timer_client_config"))) timer_client_config_t timer_config;

/* Must match meta.py */
#define PM_IOPORT 0
#define KBC_IOPORT 1
#define PM_BASE 0x600
#define KBC_CMD 0x64
#define RUBY_CH 10
#define PREEMPT_CH 11
#define FS_CH 12

/* Written by preemptor (restart.h) */
uintptr_t restart_report_vaddr;
#define REPORT ((struct restart_report *)restart_report_vaddr)

#define PM1_STS (PM_BASE + 0)
#define PM1_EN (PM_BASE + 2)
#define PM1_CNT (PM_BASE + 4)
#define PWRBTN_STS (1u << 8)
#define PWRBTN_EN (1u << 8)
#define SLP_TYP_SHIFT 10
#define SLP_TYP_MASK (7u << SLP_TYP_SHIFT)
#define SLP_EN (1u << 13)
#define S5_SLP_TYP 0u

/* Cloud Hypervisor GED and sleep control registers (must match POWER_GED_* in meta.py) */
#define GED_VADDR 0x33000000ul /* candidate for b = GED_BITS_MIN; then every 0x1000 */
#define GED_BITS_MIN 39u
#define GED_BITS_MAX 46u
#define GED_POWER_BUTTON 0x08u
#define SLEEP_CONTROL (PM_BASE + 0)
#define SLEEP_S5 ((5u << 2) | (1u << 5))
#define RESET_VALUE 1u

enum button_source {
    BUTTON_PM1,  /* ACPI PM1 (QEMU q35 and pc, ordinary chipsets) */
    BUTTON_GED,  /* hardware-reduced ACPI GED (Cloud Hypervisor) */
    BUTTON_NONE, /* neither found (cannot be stopped with the power button) */
};
static enum button_source source = BUTTON_NONE;
static volatile uint8_t *ged;

#define POLL_NS (200ull * 1000 * 1000)
#define NS_PER_SEC (1000ull * 1000 * 1000)
/* If it stops after running longer than this, reset the consecutive restart count to 0 (treated as a different failure
 * from stopping on every boot) */
#define STABLE_NS (60ull * NS_PER_SEC)
#define BACKOFF_MAX_SEC 60

static bool requested;
/* Stop timeout (same as the default 10 seconds of Docker's docker stop; the Ruby PD passes AKATSUKI_STOP_TIMEOUT by PPC
 * at startup; 0 means no timeout). Counted from the power button press; when it expires, power off (corresponds to
 * Docker's SIGKILL) */
static uint64_t stop_timeout_ns = 10 * NS_PER_SEC;
static uint64_t stop_deadline_ns;

/* Restart policy. The Ruby PD passes it at startup (if it stops before that, the default on-failure, unlimited) */
static uint64_t restart_policy = RESTART_ON_FAILURE;
static uint64_t restart_max;
static uint64_t boot_ns;
static bool ended;           /* accepted that the Ruby PD stopped (ignore later ones) */
static bool stable_checked;  /* ran longer than STABLE_NS, so the consecutive restart count was reset to 0 */
static uint64_t restart_at_ns; /* if nonzero, reset at this time */

static void put_dec(uint64_t v)
{
    char buf[24];
    int i = (int)sizeof(buf) - 1;
    buf[i] = '\0';
    do {
        buf[--i] = (char)('0' + v % 10);
        v /= 10;
    } while (v && i > 0);
    microkit_dbg_puts(&buf[i]);
}

static void put_hex(uint64_t x)
{
    char buf[19];
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = 0; i < 16; i++) {
        unsigned d = (x >> (60 - 4 * i)) & 0xf;
        buf[2 + i] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
    }
    buf[18] = '\0';
    microkit_dbg_puts(buf);
}

static uint64_t now_ns(void)
{
    return sddf_timer_time_now(timer_config.driver_id);
}

static void cpuid(uint32_t leaf, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d)
{
    __asm__ volatile("cpuid" : "=a"(*a), "=b"(*b), "=c"(*c), "=d"(*d) : "a"(leaf), "c"(0));
}

/* Number of physical address bits (bits 0-7 of EAX of CPUID 0x80000008). 0 if unknown */
static unsigned phys_addr_bits(void)
{
    uint32_t a, b, c, d;
    cpuid(0x80000000u, &a, &b, &c, &d);
    if (a < 0x80000008u) {
        return 0;
    }
    cpuid(0x80000008u, &a, &b, &c, &d);
    return a & 0xff;
}

/* Decide where to watch the power button. Called after the pci PD (higher priority, its init finishes first) sets
 * PMBASE to 0x600 */
static void detect_button(void)
{
    /* PM1: enable the power button and read it back. QEMU (ICH9, PIIX4) sets the status bit only when the enable bit is
     * set. The interrupt (SCI) does not occur because ACPI mode (SCI_EN in PM1_CNT) is not enabled (polled with the
     * timer) */
    uint16_t en = microkit_x86_ioport_read_16(PM_IOPORT, PM1_EN);
    microkit_x86_ioport_write_16(PM_IOPORT, PM1_EN, (uint16_t)(en | PWRBTN_EN));
    if (microkit_x86_ioport_read_16(PM_IOPORT, PM1_EN) & PWRBTN_EN) {
        /* Discard presses from before boot (status bits are cleared by writing 1) */
        microkit_x86_ioport_write_16(PM_IOPORT, PM1_STS, PWRBTN_STS);
        source = BUTTON_PM1;
        microkit_dbg_puts("power: watching the ACPI power button (PM1 at 0x600)\n");
        return;
    }
    /* No PM1: use the GED of hardware-reduced ACPI (Cloud Hypervisor) */
    unsigned bits = phys_addr_bits();
    if (bits >= GED_BITS_MIN && bits <= GED_BITS_MAX) {
        ged = (volatile uint8_t *)(GED_VADDR + (uintptr_t)(bits - GED_BITS_MIN) * 0x1000);
        (void)*ged; /* discard events accumulated before boot (reading resets them to 0) */
        source = BUTTON_GED;
        microkit_dbg_puts("power: no ACPI PM1; watching the ACPI GED power button at ");
        put_hex((1ull << bits) - 0x13000);
        microkit_dbg_puts(" (Cloud Hypervisor)\n");
        return;
    }
    source = BUTTON_NONE;
    microkit_dbg_puts("power: no ACPI PM1 and no known GED (physical address bits ");
    put_dec(bits);
    microkit_dbg_puts("); the power button does not work\n");
}

/* Whether the power button was pressed (clears the pressed mark) */
static bool button_pressed(void)
{
    switch (source) {
    case BUTTON_PM1: {
        uint16_t sts = microkit_x86_ioport_read_16(PM_IOPORT, PM1_STS);
        if (sts & PWRBTN_STS) {
            microkit_x86_ioport_write_16(PM_IOPORT, PM1_STS, PWRBTN_STS);
            return true;
        }
        return false;
    }
    case BUTTON_GED:
        return (*ged & GED_POWER_BUTTON) != 0;
    default:
        return false;
    }
}

void init(void)
{
    if (!timer_config_check_magic(&timer_config)) {
        microkit_dbg_puts("power: timer config is missing\n");
        return;
    }
    boot_ns = now_ns();
    detect_button();
    sddf_timer_set_timeout(timer_config.driver_id, POLL_NS);
}

/*
 * Consecutive restart count etc. (restart.h). Kept on the data disk; reads and writes are requested from the fs PD by
 * PPC (the fs PD has higher priority). Read once when first needed and keep a copy (the copy is updated on writes too)
 */
static bool state_loaded;
static uint64_t state[3]; /* count, reason, detail */

static void restart_state_load(void)
{
    if (state_loaded) {
        return;
    }
    microkit_msginfo reply = microkit_ppcall(FS_CH, microkit_msginfo_new(FS_RESTART_GET, 0));
    if (microkit_msginfo_get_count(reply) >= 3) {
        for (int i = 0; i < 3; i++) {
            state[i] = microkit_mr_get(i);
        }
    }
    state_loaded = true;
}

static uint64_t restart_count_get(void)
{
    restart_state_load();
    return state[0];
}

static void restart_state_set(uint64_t count, uint64_t reason, uint64_t detail)
{
    restart_state_load();
    if (state[0] == count && state[1] == reason && state[2] == detail) {
        return; /* do not write if unchanged (no disk write on every normal power-off) */
    }
    microkit_mr_set(0, count);
    microkit_mr_set(1, reason);
    microkit_mr_set(2, detail);
    microkit_msginfo reply = microkit_ppcall(FS_CH, microkit_msginfo_new(FS_RESTART_SET, 3));
    if (microkit_msginfo_get_label(reply) != 0) {
        microkit_dbg_puts("power: cannot write the restart state to the data disk\n");
    }
    state[0] = count;
    state[1] = reason;
    state[2] = detail;
}

static void power_off(void)
{
    restart_at_ns = 0;
    restart_state_set(0, FAIL_NONE, 0); /* the next power-on is a fresh boot */
    microkit_dbg_puts("power: powering off (ACPI S5)\n");
    if (source == BUTTON_GED) {
        /* hardware-reduced ACPI: sleep control register */
        microkit_x86_ioport_write_8(PM_IOPORT, SLEEP_CONTROL, SLEEP_S5);
    } else {
        uint16_t cnt = microkit_x86_ioport_read_16(PM_IOPORT, PM1_CNT);
        cnt = (uint16_t)((cnt & ~SLP_TYP_MASK) | (S5_SLP_TYP << SLP_TYP_SHIFT) | SLP_EN);
        microkit_x86_ioport_write_16(PM_IOPORT, PM1_CNT, cnt);
    }
    /* Reaching here means power-off failed (e.g. hardware with a different S5 SLP_TYP) */
    microkit_dbg_puts("power: the machine did not power off\n");
}

static void reset_machine(void)
{
    restart_at_ns = 0;
    microkit_dbg_puts("power: resetting the machine\n");
    /* Wait for the keyboard controller input buffer to empty, then write the reset command (0xFE) */
    for (int i = 0; i < 100000 && (microkit_x86_ioport_read_8(KBC_IOPORT, KBC_CMD) & 0x02); i++) {
    }
    microkit_x86_ioport_write_8(KBC_IOPORT, KBC_CMD, 0xFE);
    if (source == BUTTON_GED) {
        /* RESET_REG of hardware-reduced ACPI (1 to 0x600 on Cloud Hypervisor) */
        microkit_x86_ioport_write_8(PM_IOPORT, SLEEP_CONTROL, RESET_VALUE);
    }
    microkit_dbg_puts("power: the machine did not reset\n");
}

/*
 * The Ruby PD has stopped. reason is a FAIL_* from restart.h. Decide whether to power off, or wait and then reset
 */
static void ruby_ended(uint64_t reason, uint64_t detail, uint64_t ip)
{
    if (ended) {
        return;
    }
    ended = true;
    uint64_t up = now_ns() - boot_ns;
    microkit_dbg_puts("power: the ruby PD stopped: ");
    microkit_dbg_puts(fail_reason_name(reason));
    if (reason == FAIL_EXIT) {
        microkit_dbg_puts(" (status ");
        put_dec(detail);
        microkit_dbg_puts(")");
    } else if (ip) {
        microkit_dbg_puts(" (ip ");
        put_hex(ip);
        microkit_dbg_puts(")");
    }
    microkit_dbg_puts(", up ");
    put_dec(up / NS_PER_SEC);
    microkit_dbg_puts(" s\n");

    if (requested) {
        microkit_dbg_puts("power: stopped by the power button; not restarting\n");
        power_off();
        return;
    }
    if (reason == FAIL_NO_DISK) {
        /* Configuration error (data disk not attached, or the wrong one). Rebooting will not fix it */
        microkit_dbg_puts("power: no Akatsuki data disk; not restarting (attach the disk made by akatsuki disk create)\n");
        power_off();
        return;
    }
    bool failed = reason != FAIL_NONE;
    if (restart_policy == RESTART_NO || (restart_policy == RESTART_ON_FAILURE && !failed)) {
        power_off();
        return;
    }
    uint64_t count = restart_count_get();
    if (up >= STABLE_NS) {
        count = 0; /* it ran for a while, so this is not a consecutive failure */
    }
    if (restart_max && count >= restart_max) {
        microkit_dbg_puts("power: giving up after ");
        put_dec(count);
        microkit_dbg_puts(" restarts in a row (AKATSUKI_RESTART=on-failure:N)\n");
        power_off();
        return;
    }
    count++;
    restart_state_set(count, reason, detail);
    uint64_t delay = count - 1 < 6 ? (1ull << (count - 1)) : BACKOFF_MAX_SEC;
    if (delay > BACKOFF_MAX_SEC) {
        delay = BACKOFF_MAX_SEC;
    }
    microkit_dbg_puts("power: restarting in ");
    put_dec(delay);
    microkit_dbg_puts(" s (restart ");
    put_dec(count);
    microkit_dbg_puts(" in a row)\n");
    restart_at_ns = now_ns() + delay * NS_PER_SEC;
}

void notified(microkit_channel ch)
{
    if (ch == timer_config.driver_id) {
        if (button_pressed()) {
            if (restart_at_ns) {
                /* If pressed while waiting to restart, cancel the restart and power off */
                microkit_dbg_puts("power: ACPI power button pressed while waiting to restart\n");
                requested = true;
                power_off();
            } else if (ended) {
                microkit_dbg_puts("power: power button pressed after the ruby PD stopped\n");
                power_off();
            } else if (!requested) {
                requested = true;
                if (stop_timeout_ns) {
                    stop_deadline_ns = now_ns() + stop_timeout_ns;
                }
                microkit_dbg_puts("power: ACPI power button pressed; asking the ruby PD to stop\n");
                microkit_notify(RUBY_CH);
            } else {
                microkit_dbg_puts("power: power button pressed again; still stopping\n");
            }
        }
        /* If the Ruby PD has not stopped by the deadline (has not reported finishing), power off */
        if (requested && !ended && stop_deadline_ns && now_ns() >= stop_deadline_ns) {
            microkit_dbg_puts("power: the ruby PD did not stop within the stop timeout; powering off anyway\n");
            ended = true;
            power_off();
            stop_deadline_ns = 0;
        }
        if (restart_at_ns && now_ns() >= restart_at_ns) {
            reset_machine();
        }
        /* After running for a while, reset the consecutive restart count to 0 (the count persists on disk, so that if
         * the whole VMM is stopped afterwards and booted again, it does not say "restarted after failure") */
        if (!stable_checked && !ended && now_ns() - boot_ns >= STABLE_NS) {
            stable_checked = true;
            if (restart_count_get() != 0) {
                restart_state_set(0, FAIL_NONE, 0);
            }
        }
        sddf_timer_set_timeout(timer_config.driver_id, POLL_NS);
    } else if (ch == PREEMPT_CH) {
        /* preemptor: a CPU exception in the Ruby PD, or the watchdog */
        ruby_ended(REPORT->reason, REPORT->detail, REPORT->ip);
    }
}

static const char *policy_name(uint64_t p)
{
    return p == RESTART_NO ? "no" : p == RESTART_ALWAYS ? "always" : "on-failure";
}

/* PPC from the Ruby PD (POWER_OP_* in restart.h) */
microkit_msginfo protected(microkit_channel ch, microkit_msginfo msginfo)
{
    if (ch != RUBY_CH) {
        return microkit_msginfo_new(0, 0);
    }
    switch (microkit_msginfo_get_label(msginfo)) {
    case POWER_OP_INIT: {
        uint64_t sec = microkit_mr_get(0);
        stop_timeout_ns = sec * NS_PER_SEC;
        restart_policy = microkit_mr_get(1);
        restart_max = microkit_mr_get(2);
        microkit_dbg_puts("power: stop timeout ");
        put_dec(sec);
        microkit_dbg_puts(sec ? " s" : " (wait forever)");
        microkit_dbg_puts(", restart policy ");
        microkit_dbg_puts(policy_name(restart_policy));
        if (restart_max) {
            microkit_dbg_puts(":");
            put_dec(restart_max);
        }
        microkit_dbg_puts("\n");
        break;
    }
    case POWER_OP_EXIT: {
        uint64_t status = microkit_mr_get(0);
        ruby_ended(status ? FAIL_EXIT : FAIL_NONE, status, 0);
        break;
    }
    case POWER_OP_PANIC: {
        uint64_t r = microkit_mr_get(0);
        ruby_ended(r == FAIL_OOM || r == FAIL_NO_DISK ? r : FAIL_PANIC, 0, 0);
        break;
    }
    case POWER_OP_RESTART_GET:
        /* Read whether the started Ruby PD stopped due to a failure last time (AKATSUKI_RESTART_COUNT) */
        restart_state_load();
        for (int i = 0; i < 3; i++) {
            microkit_mr_set(i, state[i]);
        }
        return microkit_msginfo_new(0, 3);
    default:
        break;
    }
    return microkit_msginfo_new(0, 0);
}
