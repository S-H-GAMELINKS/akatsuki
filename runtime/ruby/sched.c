/*
 * Scheduler inside the ruby PD (x86_64; notifications are handled on every switch)
 *
 * Provides the "kernel part" that lets musl pthreads run unmodified:
 *   - thread start (instead of clone) and exit (instead of SYS_exit)
 *   - futex (musl's mutexes, condition variables, join, etc. all wait on futexes)
 *   - I/O waits (poll, epoll, stdin, eventfd)
 *   - per-thread TLS (fs_base; switched when the preemptor writes back a context)
 *   - an idle thread that waits for notifications (when no other thread can run, it waits on the PD's notification)
 *
 * Forced switches (ticks) go through the preemptor and the trampoline. Switches caused by blocking or yield are done
 * entirely inside the Ruby PD if the next thread also stopped by yielding (coop_save, coop_load; 2026-12-24. Going
 * through the preemptor took about 20µs per switch). Otherwise they go through the preemptor and the trampoline.
 * Scheduler data is modified only inside a no-switch section or inside the trampoline.
 *
 * This file is compiled with -mgeneral-regs-only (so it does not clobber the FPU before the trampoline saves it).
 */
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <microkit.h>
#include "preempt.h"
#include "arch.h"
#include "sched_api.h"
#include "sys.h"

/* Must match the channel numbers in meta.py */
#define PREEMPTOR_CH 10

#define MAIN_INDEX 0
#define IDLE_INDEX 1
#define FIRST_SPAWN_INDEX 2
#define IDLE_STACK_SIZE 0x8000
#define TRAMPOLINE_STACK_SIZE 0x4000

enum thread_state { T_UNUSED = 0, T_READY, T_BLOCKED, T_DONE };
enum wait_kind { W_NONE = 0, W_FUTEX, W_IO, W_SLEEP };

struct thread {
    seL4_UserContext ctx;
    struct fpu_state fpu;
    /* 1: fpu holds a full save (fxsave; preempted, or a new thread); 0: control values only (yielded voluntarily) */
    int fpu_full;
    int state;
    int started;
    int tid;
    /* Waiting */
    int wait_kind;
    volatile int *futex_addr;
    uint64_t deadline; /* ns; 0 means no deadline */
    int timed_out;
    int interrupted;
    /* Address to write 0 to and wake on exit */
    volatile int *clear_tid;
    uint64_t switches;
    /*
     * 1: ctx was saved on a voluntary yield (coop_save: callee-saved registers, rsp, fs_base, return address) and
     * can be resumed entirely inside the Ruby PD. 0: a context the preemptor saved on preemption (all registers), or
     * not started yet
     */
    int coop;
    /* io_wake_seq at the last return from an I/O wait (sched_wait_io) */
    uint64_t io_seq_seen;
};

uintptr_t shared_vaddr; /* setvar_vaddr in meta.py */
#define SHARED ((struct preempt_shared *)shared_vaddr)

static struct thread threads[SCHED_MAX_THREADS];
static int current;
static bool active;
static uint64_t total_switches;
static uint64_t slow_switches; /* switches through the preemptor (preemption, or the other thread is not coop) */
static uint64_t idle_waits;    /* number of times idle waited for a notification */
static uint64_t resume_switches; /* voluntary yields that asked the preemptor to load the next thread */
static struct fpu_state initial_fpu;
static uint8_t idle_stack[IDLE_STACK_SIZE] __attribute__((aligned(16)));
static uint8_t trampoline_stack[TRAMPOLINE_STACK_SIZE] __attribute__((aligned(16)));

void fpu_save(struct fpu_state *st);
void fpu_restore(const struct fpu_state *st);
void fpu_save_ctrl(struct fpu_state *st);
void fpu_restore_ctrl(const struct fpu_state *st);

/*
 * FPU restore (2026-12-24). A thread that yielded voluntarily restores only the control values (MXCSR and the x87
 * control word). fxrstor (512 bytes) was 5% of thread hand-off time (AKATSUKI_PROFILE, bench/micro)
 */
static inline void fpu_restore_for(const struct thread *t)
{
    if (t->fpu_full) {
        fpu_restore(&t->fpu);
    } else {
        fpu_restore_ctrl(&t->fpu);
    }
}

/* ---- State operations (call inside a no-switch section or the trampoline) ---- */

static void make_ready(struct thread *t)
{
    t->state = T_READY;
    t->wait_kind = W_NONE;
    t->futex_addr = NULL;
    t->deadline = 0;
}

static void wake_expired(uint64_t now)
{
    for (int i = 0; i < SCHED_MAX_THREADS; i++) {
        struct thread *t = &threads[i];
        if (t->state == T_BLOCKED && t->deadline && now >= t->deadline) {
            t->timed_out = 1;
            make_ready(t);
        }
    }
}

static bool any_ready(void)
{
    for (int i = 0; i < SCHED_MAX_THREADS; i++) {
        if (i != IDLE_INDEX && threads[i].state == T_READY) {
            return true;
        }
    }
    return false;
}

static uint64_t earliest_deadline(void)
{
    uint64_t best = 0;
    for (int i = 0; i < SCHED_MAX_THREADS; i++) {
        struct thread *t = &threads[i];
        if (t->state == T_BLOCKED && t->deadline && (best == 0 || t->deadline < best)) {
            best = t->deadline;
        }
    }
    return best;
}

static int pick_next(void)
{
    for (int n = 1; n <= SCHED_MAX_THREADS; n++) {
        int i = (current + n) % SCHED_MAX_THREADS;
        if (i != IDLE_INDEX && threads[i].state == T_READY) {
            return i;
        }
    }
    return IDLE_INDEX;
}

static int wake_futex_locked(volatile int *addr, int count)
{
    int n = 0;
    for (int k = 1; k <= SCHED_MAX_THREADS && n < count; k++) {
        struct thread *t = &threads[(current + k) % SCHED_MAX_THREADS];
        if (t->state == T_BLOCKED && t->wait_kind == W_FUTEX && t->futex_addr == addr) {
            make_ready(t);
            n++;
        }
    }
    return n;
}

/* ---- Trampoline ---- */

/*
 * The preemptor rewrites the ruby PD's PC to point here and resumes it.
 * The preempted thread's general-purpose registers have already been saved to SHARED->saved by the preemptor.
 * The preemptor has also set in_critical to 1.
 */
static __attribute__((noreturn)) void trampoline(void)
{
    struct preempt_shared *s = SHARED;
    struct thread *cur = &threads[current];

    fpu_save(&cur->fpu); /* preempted, so save everything */
    cur->fpu_full = 1;
    ctx_copy(&cur->ctx, &s->saved);
    cur->coop = 0;
    cur->switches++;
    total_switches++;
    slow_switches++;
    if (cur->state == T_DONE) {
        cur->state = T_UNUSED; /* never returns, so free the slot (musl's join frees the stack) */
    }

    /* The FPU is saved now, so normally compiled functions may be called.
     * Check pending notifications without waiting and handle network etc. (even if a thread keeps using the CPU) */
    services_handle_badges(services_poll_badges());
    wake_expired(clock_now_ns_relaxed());
    current = pick_next();

    struct thread *next = &threads[current];
    if (!next->started) {
        next->ctx.rflags = s->saved.rflags;
        if (next->ctx.fs_base == 0) {
            next->ctx.fs_base = s->saved.fs_base; /* idle does not use TLS, so anyone's will do */
        }
        next->started = 1;
    }
    fpu_restore_for(next);

    /* A voluntarily yielded (coop) save can also be resumed by the preemptor's write-back (coop_save returns 1) */
    next->coop = 0;
    ctx_copy(&s->resume, &next->ctx);
    s->request = REQ_RESUME;
    full_fence();
    microkit_notify(PREEMPTOR_CH);
    for (;;) {
    }
}

/* ---- Watchdog (restart.h; watched by watchdog_tick in preemptor.c) ---- */

#define WATCHDOG_TICK_NS (10ULL * 1000 * 1000) /* preemptor tick */

void akatsuki_watchdog_arm(long timeout_sec)
{
    SHARED->watchdog_ticks = (uint64_t)timeout_sec * (1000000000ULL / WATCHDOG_TICK_NS);
    full_fence();
}

void akatsuki_watchdog_disarm(void)
{
    SHARED->watchdog_ticks = 0;
    full_fence();
}

void akatsuki_watchdog_beat(void)
{
    SHARED->heartbeat++;
}

/* ---- No-switch section ---- */

/*
 * On a single core (CPUS=1), entering and leaving a no-switch section uses no CPU fence (mfence);
 * it only stops compiler reordering (2026-12-24).
 * The ruby PD and the preemptor run on the same core, and the preemptor runs only while the ruby PD is stopped in the
 * kernel. Reads and writes seen from the same core stay in program order, and interrupts and kernel entry/exit
 * separate the instruction stream, so mfence is not needed (entering and leaving was 11% of thread hand-off time;
 * AKATSUKI_PROFILE, bench/micro)
 */
static inline void critical_barrier(void)
{
#if AKATSUKI_CPUS > 1
    /* With multiple cores (CPUS in runtime.mk) the preemptor may run on another core, so also use a CPU fence */
    full_fence();
#else
    __asm__ __volatile__("" ::: "memory");
#endif
}

void sched_critical_enter(void)
{
    SHARED->in_critical++;
    critical_barrier();
}

/* Whether we are inside a no-switch section (vsyscall.c uses this to call signal handlers only outside one) */
int sched_in_critical(void)
{
    return SHARED->in_critical != 0;
}

void sched_critical_exit(void)
{
    struct preempt_shared *s = SHARED;
    critical_barrier();
    if (--s->in_critical != 0) {
        return;
    }
    critical_barrier();
    if (s->pending) {
        s->pending = 0;
        s->request = REQ_YIELD;
        full_fence();
        microkit_notify(PREEMPTOR_CH);
    }
}

/*
 * Saving and loading the context on a voluntary yield (inside the Ruby PD only;
 * neither the preemptor nor the kernel is involved; same idea as setjmp and longjmp)
 *
 * coop_save: this is a function call boundary, so only the callee-saved registers (rbx, rbp, r12-r15), rsp,
 * fs_base (TLS) and the return address need saving (the caller does fpu_save / fpu_restore for the FPU). Returns 0
 * when saving. The saved form is seL4_UserContext with 1 stored in rax, so whether resumed by coop_load or by the
 * preemptor's write-back (REQ_RESUME from the trampoline), execution continues as if coop_save returned 1.
 * coop_load: loads a context saved by coop_save and jumps to it (does not return)
 *
 * seL4_UserContext offsets (x86_64): rip 0, rsp 8, rflags 16, rax 24, rbx 32, rbp 72, r12-r15 112-136, fs_base 144
 */
_Static_assert(offsetof(seL4_UserContext, rip) == 0 && offsetof(seL4_UserContext, rsp) == 8 &&
                   offsetof(seL4_UserContext, rax) == 24 && offsetof(seL4_UserContext, rbx) == 32 &&
                   offsetof(seL4_UserContext, rbp) == 72 && offsetof(seL4_UserContext, r12) == 112 &&
                   offsetof(seL4_UserContext, r13) == 120 && offsetof(seL4_UserContext, r14) == 128 &&
                   offsetof(seL4_UserContext, r15) == 136 && offsetof(seL4_UserContext, fs_base) == 144,
               "seL4_UserContext layout (coop_save and coop_load)");

__attribute__((returns_twice)) int coop_save(seL4_UserContext *c);
__attribute__((noreturn)) void coop_load(const seL4_UserContext *c);

__asm__(".text\n"
        ".globl coop_save\n"
        ".type coop_save, @function\n"
        "coop_save:\n"
        "    mov (%rsp), %rax\n"   /* return address */
        "    mov %rax, 0(%rdi)\n"
        "    lea 8(%rsp), %rax\n" /* rsp after returning */
        "    mov %rax, 8(%rdi)\n"
        "    movq $1, 24(%rdi)\n" /* return value when resumed */
        "    mov %rbx, 32(%rdi)\n"
        "    mov %rbp, 72(%rdi)\n"
        "    mov %r12, 112(%rdi)\n"
        "    mov %r13, 120(%rdi)\n"
        "    mov %r14, 128(%rdi)\n"
        "    mov %r15, 136(%rdi)\n"
        "    rdfsbase %rax\n"
        "    mov %rax, 144(%rdi)\n"
        "    xor %eax, %eax\n"
        "    ret\n"
        ".size coop_save, . - coop_save\n"
        ".globl coop_load\n"
        ".type coop_load, @function\n"
        "coop_load:\n"
        "    mov 144(%rdi), %rax\n"
        "    wrfsbase %rax\n"
        "    mov 32(%rdi), %rbx\n"
        "    mov 72(%rdi), %rbp\n"
        "    mov 112(%rdi), %r12\n"
        "    mov 120(%rdi), %r13\n"
        "    mov 128(%rdi), %r14\n"
        "    mov 136(%rdi), %r15\n"
        "    mov 8(%rdi), %rsp\n"
        "    mov 24(%rdi), %rax\n"
        "    jmp *0(%rdi)\n"
        ".size coop_load, . - coop_load\n"
        /* Entry point for starting a not-yet-run thread with coop_load. coop_load does not restore rdi, so
         * the argument is put in r12 and the entry address in r13 (switch_locked); jump to thread_entry_c(arg, entry).
         * rsp is as set by arch_init_thread (function-entry alignment) */
        ".globl thread_entry_stub\n"
        ".type thread_entry_stub, @function\n"
        "thread_entry_stub:\n"
        "    mov %r12, %rdi\n"
        "    mov %r13, %rsi\n"
        "    jmp thread_entry_c\n"
        ".size thread_entry_stub, . - thread_entry_stub\n");
void thread_entry_stub(void);

/*
 * Start of a new thread. Leaves the no-switch section (depth 1; we came from inside switch_locked), then calls the entry.
 * It leaves only after moving onto the new thread's stack (if preempted in the middle of coop_load, the preemptor would
 * rewrite the context being read). sched_critical_exit performs any tick switch that arrived inside the section
 */
__attribute__((used, noreturn)) static void thread_entry_c(void *arg, void (*entry)(void *))
{
    sched_critical_exit();
    entry(arg);
    for (;;) {
    }
}

/*
 * Yields to another thread inside a depth-1 no-switch section. Returns at depth 1 when chosen again.
 *
 * The own context is saved inside the Ruby PD (coop_save). If the next thread also stopped by yielding (coop),
 * it is loaded inside the Ruby PD (coop_load), with neither the preemptor nor the kernel involved. If the next thread was
 * preempted (all registers saved) or has not run yet, only the write-back of its context is requested from the
 * preemptor (REQ_RESUME). Previously every switch went through the preemptor and the trampoline (2 round trips
 * between PDs, 5 TCB operations), taking about 20µs per switch on KVM (2026-12-24, thread_queue_pingpong in
 * bench/micro)
 */
#define POLL_INTERVAL_NS 50000ULL /* 50µs */
static uint64_t last_poll_ns;

static __attribute__((noreturn)) void load_next(struct thread *cur, int next);

static void switch_locked(void)
{
    struct preempt_shared *s = SHARED;
    struct thread *cur = &threads[current];
    if (cur->state == T_DONE) {
        /* An exiting thread has already freed its own stack (sched_exit_thread).
         * Move to the trampoline stack, then pick the next */
        __asm__ __volatile__("mov %0, %%rsp\n\t"
                             "call switch_from_done\n\t"
                             "ud2"
                             :
                             : "r"((uintptr_t)(trampoline_stack + TRAMPOLINE_STACK_SIZE))
                             : "memory");
        __builtin_unreachable();
    }

    /* Like the trampoline, handle arrived notifications before picking the next
     * (after saving the FPU; calls normally compiled functions) */
    fpu_save_ctrl(&cur->fpu); /* a function call boundary, so the control values suffice (fpu_x86_64.S) */
    cur->fpu_full = 0;
    /*
     * seL4_Poll, which checks notifications, enters the kernel, so check only when POLL_INTERVAL_NS has passed since
     * the last check. When it checked every time, this was 26% of thread hand-off time (2026-12-24, AKATSUKI_PROFILE,
     * thread_queue_pingpong in bench/micro). Switches by preemption (trampoline, every 10ms) and idle check every
     * time, so even if a thread keeps using the CPU, notification handling is delayed by at most POLL_INTERVAL_NS
     */
    uint64_t now = clock_now_ns_relaxed();
    if (now == 0 || now - last_poll_ns >= POLL_INTERVAL_NS) {
        last_poll_ns = now;
        services_handle_badges(services_poll_badges());
    }
    wake_expired(now);
    int next = pick_next();
    if (next == current) {
        s->pending = 0;
        return; /* only this thread can run (no one to yield to) */
    }

    cur->ctx.rflags = 0x202; /* value used when resumed by the preemptor's write-back (IF, DF=0) */
    if (coop_save(&cur->ctx)) {
        /*
         * Resumed here. If loaded inside the Ruby PD, the depth is still 1. If resumed by the preemptor's write-back
         * (trampoline), it is 0, so set it to 1 (a tick preemption in between just saves all registers)
         */
        s->in_critical = 1;
        critical_barrier();
        return;
    }
    cur->coop = 1;
    cur->switches++;
    total_switches++;
    load_next(cur, next);
}

/*
 * Loads the next thread (next) and does not return. cur is the thread that was running (saved, or finished).
 * Call inside a no-switch section (depth 1)
 */
static __attribute__((noreturn)) void load_next(struct thread *cur, int next)
{
    struct preempt_shared *s = SHARED;
    current = next;
    s->pending = 0; /* this completes any tick switch that arrived inside the no-switch section */
    struct thread *nt = &threads[next];
    fpu_restore_for(nt);
    if (nt->coop && nt->started) {
        nt->coop = 0;
        coop_load(&nt->ctx);
    }
    if (!nt->started) {
        /*
         * Not-yet-run threads are also started inside the Ruby PD (2026-12-24). Previously the preemptor was asked to
         * write back (REQ_RESUME; TCB operations). In a server that creates a thread per connection (like Puma),
         * switches through the preemptor were about 40% of the time (tcp_connect in bench/micro). A new thread
         * leaves the no-switch section after moving onto its own stack (thread_entry_c)
         */
        nt->started = 1;
        nt->coop = 0;
        if (nt->ctx.fs_base == 0) {
            nt->ctx.fs_base = cur->ctx.fs_base; /* idle has no TLS of its own (same as the trampoline) */
        }
        nt->ctx.r12 = nt->ctx.rdi;
        nt->ctx.r13 = nt->ctx.rip;
        nt->ctx.rip = (uintptr_t)thread_entry_stub;
        coop_load(&nt->ctx);
    }

    /* The next thread was preempted or has not run yet: ask the preemptor only to write back its context */
    resume_switches++;
    if (!nt->started) {
        nt->ctx.rflags = 0x202;
        if (nt->ctx.fs_base == 0) {
            nt->ctx.fs_base = cur->ctx.fs_base; /* idle has no TLS of its own (same as the trampoline) */
        }
        nt->started = 1;
    }
    nt->coop = 0;
    ctx_copy(&s->resume, &nt->ctx);
    s->request = REQ_RESUME;
    full_fence();
    microkit_notify(PREEMPTOR_CH);
    for (;;) {
    }
}

/*
 * Moves from a finished thread (T_DONE; its own stack already freed) to the next thread. Runs on the trampoline stack
 * (switch_locked calls it after switching stacks; it is inside the no-switch section, so it does not overlap the
 * trampoline). Previously the preemptor was asked to switch (REQ_YIELD; TCB operations. 2026-12-24, tcp_connect in
 * bench/micro)
 */
__attribute__((used, noreturn)) static void switch_from_done(void)
{
    struct thread *cur = &threads[current];
    cur->state = T_UNUSED; /* never returns, so free the slot (musl's join frees the stack) */
    cur->switches++;
    total_switches++;
    uint64_t now = clock_now_ns_relaxed();
    last_poll_ns = now;
    services_handle_badges(services_poll_badges());
    wake_expired(now);
    load_next(cur, pick_next());
}

/* Call at depth 1. Returns 0 / -ETIMEDOUT / -EINTR */
static long block_locked(int kind, volatile int *addr, uint64_t deadline)
{
    struct thread *t = &threads[current];
    t->wait_kind = kind;
    t->futex_addr = addr;
    t->deadline = deadline;
    t->timed_out = 0;
    t->interrupted = 0;
    t->state = T_BLOCKED;
    switch_locked();
    if (t->interrupted) {
        return -EINTR;
    }
    if (t->timed_out) {
        return -ETIMEDOUT;
    }
    return 0;
}

/* ---- idle ---- */

/*
 * Chosen only when no other thread can run. Sets the timer to the earliest deadline and
 * waits on the PD's notification (services_wait_notification).
 * It waits inside a no-switch section, so the preemptor does not touch the ruby PD.
 */
static void idle_main(void *unused)
{
    (void)unused;
    for (;;) {
        sched_critical_enter();
        /* Send pending ACKs (net.c). Sending can wake threads (e.g. through loopback delivery), so do it
         * before checking for runnable threads (doing it after could stop without noticing a woken thread) */
        net_flush_acks();
        if (!any_ready()) {
            uint64_t deadline = earliest_deadline();
            uint64_t net_deadline = net_next_deadline();
            if (net_deadline && (deadline == 0 || net_deadline < deadline)) {
                deadline = net_deadline; /* lwIP timer */
            }
            idle_waits++;
            services_handle_badges(services_wait_notification(deadline));
            wake_expired(clock_now_ns_relaxed());
        }
        if (any_ready()) {
            switch_locked();
        }
        sched_critical_exit();
    }
}

/* ---- Public interface ---- */

void sched_init(void)
{
    fpu_save(&initial_fpu);
    for (int i = 0; i < SCHED_MAX_THREADS; i++) {
        threads[i].state = T_UNUSED;
    }
    current = MAIN_INDEX;
    threads[MAIN_INDEX].state = T_READY;
    threads[MAIN_INDEX].started = 1;
    threads[MAIN_INDEX].tid = 1;

    struct thread *idle = &threads[IDLE_INDEX];
    arch_init_thread(&idle->ctx, (uintptr_t)idle_main, (uintptr_t)(idle_stack + IDLE_STACK_SIZE), 0);
    idle->fpu = initial_fpu;
    idle->fpu_full = 1;
    idle->state = T_READY;
    idle->tid = 0;
}

void sched_start(void)
{
    struct preempt_shared *s = SHARED;
    s->trampoline_pc = (uintptr_t)trampoline;
    s->trampoline_sp = (uintptr_t)(trampoline_stack + TRAMPOLINE_STACK_SIZE);
    full_fence();
    s->ready = 1;
    active = true;
}

bool sched_active(void)
{
    return active;
}

int sched_spawn(void (*entry)(void *), void *arg, uintptr_t stack_top, uintptr_t fs_base,
                volatile int *set_tid, volatile int *clear_tid)
{
    int tid = -1;
    sched_critical_enter();
    for (int i = FIRST_SPAWN_INDEX; i < SCHED_MAX_THREADS; i++) {
        struct thread *t = &threads[i];
        if (t->state != T_UNUSED) {
            continue;
        }
        for (unsigned w = 0; w < CTX_WORDS; w++) {
            ((volatile seL4_Word *)&t->ctx)[w] = 0;
        }
        arch_init_thread(&t->ctx, (uintptr_t)entry, stack_top, (uint64_t)(uintptr_t)arg);
        t->ctx.fs_base = fs_base;
        t->fpu = initial_fpu;
        t->fpu_full = 1;
        t->started = 0;
        t->tid = i + 1;
        t->wait_kind = W_NONE;
        t->futex_addr = NULL;
        t->deadline = 0;
        t->clear_tid = clear_tid;
        t->switches = 0;
        t->coop = 0; /* clear the mark of the previous thread in this slot (not run yet, so start via the preemptor) */
        t->io_seq_seen = 0;
        if (set_tid) {
            *set_tid = t->tid; /* write before it starts running */
        }
        t->state = T_READY;
        tid = t->tid;
        break;
    }
    sched_critical_exit();
    return tid;
}

int sched_current_tid(void)
{
    return active ? threads[current].tid : 1;
}

long sched_futex_wait(volatile int *addr, int val, uint64_t deadline_ns)
{
    sched_critical_enter();
    if (*addr != val) {
        sched_critical_exit();
        return -EAGAIN;
    }
    long r = block_locked(W_FUTEX, addr, deadline_ns);
    sched_critical_exit();
    return r;
}

long sched_futex_wake(volatile int *addr, int count)
{
    sched_critical_enter();
    int n = wake_futex_locked(addr, count);
    sched_critical_exit();
    return n;
}

long sched_futex_requeue(volatile int *addr, int wake, volatile int *addr2, int move)
{
    sched_critical_enter();
    int n = wake_futex_locked(addr, wake);
    int moved = 0;
    for (int i = 0; i < SCHED_MAX_THREADS && moved < move; i++) {
        struct thread *t = &threads[i];
        if (t->state == T_BLOCKED && t->wait_kind == W_FUTEX && t->futex_addr == addr) {
            t->futex_addr = addr2;
            moved++;
        }
    }
    sched_critical_exit();
    return n + moved;
}

/*
 * Sequence number that prevents lost I/O wakeups. Callers (fdev.c, read in net.c, poll, etc.) check readiness
 * outside a no-switch section before calling sched_wait_io, so if the peer writes and calls sched_wake_io in
 * between, the wakeup is lost and both stay stopped (2026-12-24, happened in io_pipe_pingpong in bench/micro).
 * Each wakeup advances the number, and a thread remembers the number at its last return from a wait. If the number
 * has advanced before it stops, a wakeup happened in between, so it returns without stopping (the caller rechecks)
 */
static uint64_t io_wake_seq;

long sched_wait_io(uint64_t deadline_ns)
{
    sched_critical_enter();
    struct thread *t = &threads[current];
    long r = 0;
    if (t->io_seq_seen == io_wake_seq) {
        r = block_locked(W_IO, NULL, deadline_ns);
    }
    t = &threads[current];
    t->io_seq_seen = io_wake_seq;
    sched_critical_exit();
    return r;
}

void sched_wake_io_locked(void)
{
    io_wake_seq++;
    for (int i = 0; i < SCHED_MAX_THREADS; i++) {
        struct thread *t = &threads[i];
        if (t->state == T_BLOCKED && t->wait_kind == W_IO) {
            make_ready(t);
        }
    }
}

void sched_wake_io(void)
{
    sched_critical_enter();
    sched_wake_io_locked();
    sched_critical_exit();
}

long sched_sleep_until(uint64_t deadline_ns)
{
    sched_critical_enter();
    long r = block_locked(W_SLEEP, NULL, deadline_ns);
    sched_critical_exit();
    return r == -ETIMEDOUT ? 0 : r;
}

void sched_thread_yield(void)
{
    sched_critical_enter();
    switch_locked();
    sched_critical_exit();
}

long sched_interrupt(int tid)
{
    int i = tid - 1;
    if (i < 0 || i >= SCHED_MAX_THREADS || i == IDLE_INDEX || threads[i].state == T_UNUSED) {
        return -ESRCH;
    }
    sched_critical_enter();
    struct thread *t = &threads[i];
    if (t->state == T_BLOCKED) {
        t->interrupted = 1;
        make_ready(t);
    }
    /* Nothing is done to a running thread (there is no mechanism to invoke signal handlers) */
    sched_critical_exit();
    return 0;
}

void sched_exit_thread(void *unmap_base, unsigned long unmap_size)
{
    sched_critical_enter();
    struct thread *t = &threads[current];
    if (unmap_size) {
        /* Free the region containing our own stack. From here until the switch, nothing is pushed on the stack */
        sys_munmap((uintptr_t)unmap_base, unmap_size);
    }
    if (t->clear_tid) {
        /* Equivalent of CLONE_CHILD_CLEARTID. musl relies on this to release the thread list lock */
        *t->clear_tid = 0;
        wake_futex_locked(t->clear_tid, 1);
    }
    t->state = T_DONE;
    switch_locked();
    for (;;) {
    }
}

uint64_t sched_switch_count(void)
{
    return total_switches;
}

uint64_t sched_slow_switch_count(void)
{
    return slow_switches;
}

uint64_t sched_idle_wait_count(void)
{
    return idle_waits;
}

void sched_profile_start(void)
{
    SHARED->profile = 1;
}

void sched_profile_dump(void)
{
    struct preempt_shared *s = SHARED;
    if (!s->profile) {
        return;
    }
    /* The preemptor has higher priority, so output is finished by the time notify returns (we do not run until then) */
    sched_critical_enter();
    s->request = REQ_PROFILE_DUMP;
    full_fence();
    microkit_notify(PREEMPTOR_CH);
    sched_critical_exit();
}

uint64_t sched_resume_switch_count(void)
{
    return resume_switches;
}
