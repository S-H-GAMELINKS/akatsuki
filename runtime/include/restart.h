/*
 * Failure recovery (docs/spec.md §11.5): protocol between PDs
 *
 * Equivalent to Docker's restart policy. When the Ruby PD stops, the power PD restarts (resets) the machine.
 * Rather than recreating only the Ruby PD, the whole machine reboots (lwIP, fs PD and driver state all start fresh).
 *
 *   Ruby exited with non-zero status ─ ruby PD ─ PPC (POWER_OP_EXIT) ───┐
 *   fatal error in glue code,        ─ ruby PD ─ PPC (POWER_OP_PANIC) ──┤
 *   out of memory                                                       │
 *   CPU fault (bad memory access)    ─ preemptor (parent) fault() ──────┼→ power PD: per policy, wait, then reset
 *   Ruby threads cannot run          ─ preemptor watchdog ──────────────┘   (or power off)
 *
 * The restart count and reason are stored in the last block of the data disk's config area (FS_RESTART_BLOCK in
 * fs_protocol.h; survives a reset). The power PD owns it and asks the fs PD to read/write it via PPC (it used to be in CMOS,
 * but Cloud Hypervisor recreates the VM on reset and CMOS is lost too). The booted Ruby PD reads it from the power PD,
 * logs it and sets the environment variable AKATSUKI_RESTART_COUNT (RestartCount in docker inspect).
 */
#pragma once

#include <stdint.h>

/* Reason for stopping (values recorded by the power PD and on the data disk) */
#define FAIL_NONE 0     /* exited normally (status 0) */
#define FAIL_EXIT 1     /* Ruby exited with non-zero status. detail = exit status */
#define FAIL_FAULT 2    /* CPU fault. detail = seL4 fault label, ip = address of the faulting instruction */
#define FAIL_WATCHDOG 3 /* watchdog: Ruby threads could not run for the set time. ip = instruction address at that time */
#define FAIL_PANIC 4    /* fatal error in glue code (failed lwIP assertion, etc.) */
#define FAIL_OOM 5      /* out of memory (mem.c; like the OOM killer at Docker's memory limit) */
#define FAIL_NO_DISK 6  /* no Akatsuki data disk (no mark; fs_protocol.h). A configuration error, so no restart */

static inline const char *fail_reason_name(uint64_t reason)
{
    switch (reason) {
    case FAIL_NONE:
        return "normal exit";
    case FAIL_EXIT:
        return "non-zero exit status";
    case FAIL_FAULT:
        return "CPU fault";
    case FAIL_WATCHDOG:
        return "watchdog timeout";
    case FAIL_PANIC:
        return "runtime panic";
    case FAIL_OOM:
        return "out of memory";
    case FAIL_NO_DISK:
        return "no Akatsuki data disk";
    default:
        return "unknown";
    }
}

/* Restart policy (environment variable AKATSUKI_RESTART; same names as Docker's --restart) */
#define RESTART_NO 0         /* no: power off when stopped */
#define RESTART_ON_FAILURE 1 /* on-failure[:N] (default): restart only when stopped abnormally */
#define RESTART_ALWAYS 2     /* always / unless-stopped: restart unless stopped by the power button */

/* PPCs of the power PD (from the ruby PD; label) */
#define POWER_OP_INIT 0  /* mr0 = deadline when not stopping (seconds), mr1 = policy, mr2 = max restarts (0 = unlimited) */
#define POWER_OP_EXIT 1  /* mr0 = exit status. The ruby PD does nothing after this */
#define POWER_OP_PANIC 2 /* fatal error. mr0 = reason (FAIL_PANIC, FAIL_OOM or FAIL_NO_DISK). The ruby PD does nothing after this */
#define POWER_OP_RESTART_GET 3 /* -> mr0 = consecutive restart count, mr1 = reason for the last stop, mr2 = detail */

/* PPCs of the rtc PD (label) */
#define RTC_OP_TIME 0 /* mr0 = UNIX time */

/* PPCs of the fs PD (from the power PD; label). The restart state lives on the data disk (FS_RESTART_BLOCK in fs_protocol.h) */
#define FS_RESTART_GET 1 /* -> mr0 = consecutive restart count, mr1 = reason for the last stop, mr2 = detail */
#define FS_RESTART_SET 2 /* writes mr0-mr2 (returns after writing to disk) */

/* What the preemptor reports to the power PD (shared memory; written by the preemptor, read by the power PD) */
struct restart_report {
    volatile uint64_t reason;
    volatile uint64_t detail;
    volatile uint64_t ip;
};
