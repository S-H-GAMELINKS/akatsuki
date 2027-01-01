/*
 * The part that runs musl's pthreads on the ruby PD's scheduler
 *
 * musl's pthreads implement mutexes, condition variables, join, etc. entirely with futexes, so they are used as is.
 * The only unusable part is clone, which creates threads (it issues the syscall instruction directly, which cannot be
 * used on seL4). So the steps of musl's pthread_create (src/thread/pthread_create.c) are copied here,
 * and threads are started with sched_spawn() instead of clone.
 * Thread exit uses musl's __pthread_exit as is, and vsyscall.c redirects the final SYS_exit
 * to sched_exit_thread().
 *
 * This file is compiled with musl's internal headers (the musl sources adapted for seL4 by ../cruby).
 * They come from the same musl sources as libc.a, so the layout of struct pthread etc. matches.
 */
#include "pthread_impl.h"
#include "stdio_impl.h"
#include <string.h>
#include <sys/mman.h>
#include "sched_api.h"

/* Range of the PD's stack (the stack of CRuby's main thread), required by crt.c */
extern uintptr_t akatsuki_stack_top;
extern uintptr_t akatsuki_stack_bottom;

#define ROUND(x) (((x) + PAGE_SIZE - 1) & -PAGE_SIZE)

struct start_args {
    void *(*start_func)(void *);
    void *start_arg;
};

/* Entry point of a new thread. Like musl's start(), calls __pthread_exit with the return value */
static void thread_start(void *p)
{
    struct start_args *args = p;
    __pthread_exit(args->start_func(args->start_arg));
}

static void init_file_lock(FILE *f)
{
    if (f && f->lock < 0) {
        f->lock = 0;
    }
}

/*
 * Records the main thread's stack range in musl's struct pthread.
 * musl's pthread_getattr_np returns t->stack if set (otherwise it probes with mremap,
 * which is unavailable here). CRuby's GC scans this range.
 */
void akatsuki_threads_init_main(void)
{
    struct pthread *self = __pthread_self();
    self->stack = (void *)akatsuki_stack_top;
    self->stack_size = akatsuki_stack_top - akatsuki_stack_bottom;
}

int pthread_create(pthread_t *restrict res, const pthread_attr_t *restrict attrp, void *(*entry)(void *),
                   void *restrict arg)
{
    pthread_attr_t attr = { 0 };
    struct pthread *self, *new;
    unsigned char *map, *stack, *tsd, *stack_limit;
    size_t size;

    if (!libc.can_do_threads) {
        return ENOSYS;
    }
    self = __pthread_self();
    if (!libc.threaded) {
        /* When creating the first thread, enable locking of existing FILEs (same as musl) */
        for (FILE *f = *__ofl_lock(); f; f = f->next) {
            init_file_lock(f);
        }
        __ofl_unlock();
        init_file_lock(__stdin_used);
        init_file_lock(__stdout_used);
        init_file_lock(__stderr_used);
        self->tsd = (void **)__pthread_tsd_main;
        libc.threaded = 1;
    }
    if (attrp && attrp != __ATTRP_C11_THREAD) {
        attr = *attrp;
    }
    if (attr._a_stackaddr) {
        return ENOTSUP; /* caller-provided stacks are not supported */
    }

    __acquire_ptc();
    if (!attrp || attrp == __ATTRP_C11_THREAD) {
        attr._a_stacksize = __default_stacksize;
    }

    /* Allocate the stack, TLS and thread-specific data together in one region (same layout as musl).
     * mmap cannot protect pages, so no guard page is placed */
    size = ROUND(attr._a_stacksize + libc.tls_size + __pthread_tsd_size);
    /* Only the tail is zero-filled (TLS, struct pthread, thread-specific data, and the top of the stack holding the
     * start arguments) (mem.c) */
    extern void *akatsuki_mmap_stack(size_t len, size_t zero_tail);
    map = akatsuki_mmap_stack(size, libc.tls_size + __pthread_tsd_size + sizeof(struct start_args) + 64);
    if (map == MAP_FAILED) {
        __release_ptc();
        return EAGAIN;
    }
    tsd = map + size - __pthread_tsd_size;
    stack = tsd - libc.tls_size;
    stack_limit = map;

    new = __copy_tls(tsd - libc.tls_size);
    new->map_base = map;
    new->map_size = size;
    new->stack = stack;
    new->stack_size = stack - stack_limit;
    new->guard_size = 0;
    new->self = new;
    new->tsd = (void *)tsd;
    new->locale = &libc.global_locale;
    new->detach_state = attr._a_detach ? DT_DETACHED : DT_JOINABLE;
    new->robust_list.head = &new->robust_list.head;
    new->canary = self->canary;
    new->sysinfo = self->sysinfo;

    stack -= (uintptr_t)stack % sizeof(uintptr_t);
    stack -= sizeof(struct start_args);
    struct start_args *args = (void *)stack;
    args->start_func = entry;
    args->start_arg = arg;

    /* Start the thread while holding the thread list lock. On exit, this lock's address is used as clear_tid
     * to release it (the same contract as what musl passes to clone) */
    __tl_lock();
    if (!libc.threads_minus_1++) {
        libc.need_locks = 1; /* from now on, musl's internal locks (malloc, stdio, etc.) are enabled */
    }
    int tid = sched_spawn(thread_start, args, (uintptr_t)stack, (uintptr_t)TP_ADJ(new), &new->tid,
                          &__thread_list_lock);
    int ret = 0;
    if (tid < 0) {
        ret = EAGAIN;
        if (!--libc.threads_minus_1) {
            libc.need_locks = 0;
        }
    } else {
        new->next = self->next;
        new->prev = self;
        new->next->prev = new;
        new->prev->next = new;
    }
    __tl_unlock();
    __release_ptc();

    if (ret) {
        __munmap(map, size);
        return ret;
    }
    *res = new;
    return 0;
}

/*
 * End of a detached thread (called from musl's __pthread_exit).
 * Originally this is assembly that munmaps its own stack and then issues SYS_exit directly.
 * Here, sched_exit_thread() handles everything from the free to the switch without preemption.
 */
_Noreturn void __unmapself(void *base, size_t size)
{
    sched_exit_thread(base, size);
}
