/*
 * Public interface of the scheduler inside the ruby PD
 *
 * It contains no seL4 types, so it can be included both by thread.c, which uses musl's internal headers,
 * and by other files that use only musl's public headers.
 *
 * The scheduler handles only the kernel-equivalent part (thread start and exit, futex, waiting).
 * pthread features such as mutexes and condition variables use musl's own (futex-based) implementation as is.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

/* Maximum number of threads (SCHED_MAX_THREADS; limits.threads in akatsuki.yaml; MAX_THREADS in runtime.mk) */
#include "akatsuki_config.h"

/* Initializes the scheduler and registers the caller as the first thread (CRuby's main thread) */
void sched_init(void);
/* Tells the preemptor we are ready and starts forced switching */
void sched_start(void);
/* True after sched_start */
bool sched_active(void);

/* No-switch section (nestable) */
void sched_critical_enter(void);
void sched_critical_exit(void);
int sched_in_critical(void);

/*
 * Creates a new thread (instead of clone). It starts at entry(arg) with the given stack and TLS (fs_base).
 * The tid is written to set_tid before the thread starts running (equivalent of CLONE_PARENT_SETTID).
 * clear_tid is the address to write 0 to and wake via futex on exit (equivalent of CLONE_CHILD_CLEARTID).
 * Returns the thread number (tid) on success, -1 if there is no free slot.
 */
int sched_spawn(void (*entry)(void *), void *arg, uintptr_t stack_top, uintptr_t fs_base,
                volatile int *set_tid, volatile int *clear_tid);

/* tid of the current thread (the main thread is 1) */
int sched_current_tid(void);

/* futex (same meaning as Linux futex(2); returns 0 / -errno) */
long sched_futex_wait(volatile int *addr, int val, uint64_t deadline_ns);
long sched_futex_wake(volatile int *addr, int count);
long sched_futex_requeue(volatile int *addr, int wake, volatile int *addr2, int move);

/*
 * I/O wait (poll, epoll, stdin, eventfd). Blocks the current thread until the state changes or the deadline.
 * Returns 0 (woken), -ETIMEDOUT, or -EINTR (tkill'ed)
 */
long sched_wait_io(uint64_t deadline_ns);
/* Wakes all threads waiting for I/O (writes to an eventfd, stdin input) */
void sched_wake_io(void);
/* Same, but called from inside a no-switch section (lwIP callbacks etc.) */
void sched_wake_io_locked(void);

/* Sleeps until the deadline (nanosleep). Returns 0 or -EINTR */
long sched_sleep_until(uint64_t deadline_ns);

/* Yields to other threads */
void sched_thread_yield(void);

/* Interrupts the wait of thread tid with -EINTR (instead of tkill; no signal handler is called) */
long sched_interrupt(int tid);

/*
 * Terminates the current thread (SYS_exit). Writes 0 to clear_tid and wakes it, then leaves. Does not return.
 * If unmap_size is nonzero, frees [unmap_base, unmap_base + unmap_size) just before leaving
 * (for __unmapself, where a detached thread frees its own stack; no preemption between the free and the switch)
 */
__attribute__((noreturn)) void sched_exit_thread(void *unmap_base, unsigned long unmap_size);

/* Statistics */
uint64_t sched_switch_count(void);
/* Of those, the ones through the preemptor (preemption, or the other thread did not stop by yielding) */
uint64_t sched_slow_switch_count(void);
/* Number of times idle waited for a notification (no runnable thread) */
uint64_t sched_idle_wait_count(void);
/* Profiling (AKATSUKI_PROFILE=1): the preemptor counts rip every 1ms and dumps the counts at the end */
void sched_profile_start(void);
void sched_profile_dump(void);
/* Voluntary yields that asked the preemptor to load the next thread (the other thread had been preempted) */
uint64_t sched_resume_switch_count(void);
