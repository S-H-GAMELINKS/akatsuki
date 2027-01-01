/*
 * System call dispatch
 *
 * This file only dispatches Linux system calls to the layers inside the ruby PD (services.c, fs.c, mem.c, fdev.c).
 * Console, time and waiting are handled by services.c as an sDDF client.
 *
 * musl calls __sysinfo as long (*)(long, ...). The first argument is the system call number, and
 * the rest are the same arguments as the Linux system call (up to 6, all long).
 * The return value is also the same as Linux: -errno on failure.
 *
 * For unimplemented numbers, the number is printed the first time only and -ENOSYS is returned,
 * to find out what is missing during bring-up.
 */
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include "sys.h"
#include "sched_api.h"

static long sys_clock_gettime(clockid_t clk, struct timespec *ts)
{
    /* CLOCK_REALTIME is the time since boot (sDDF timer) plus the UNIX time at boot (rtc PD and NTP; sys.h) */
    uint64_t ns = (clk == CLOCK_REALTIME || clk == CLOCK_REALTIME_COARSE) ? (uint64_t)akatsuki_realtime_ns()
                                                                          : clock_now_ns();
    ts->tv_sec = ns / 1000000000ULL;
    ts->tv_nsec = ns % 1000000000ULL;
    return 0;
}

/*
 * Replacement for musl's clock_gettime (2026-12-24). musl's version has no vDSO, so it makes a system call every time, going
 * through __sysinfo (akatsuki_vsyscall's variadic arguments and big switch). CRuby calls it many times on every GVL hand-off
 * (about 5 times per hand-off in mutex_condvar in bench/micro). This returns the same time directly.
 * clock_gettime.o in libc.a defines only these two, so defining them here keeps the libc.a ones from being linked
 */
int __clock_gettime(clockid_t clk, struct timespec *ts)
{
    return (int)sys_clock_gettime(clk, ts);
}
int clock_gettime(clockid_t clk, struct timespec *ts) __attribute__((alias("__clock_gettime")));

/* ---- Random numbers (ChaCha20 in random.c; docs/spec.md Q-8) ---- */

/* Like Linux getrandom, at most 32MiB - 1 per call. flags (GRND_NONBLOCK etc.) are ignored (always ready) */
static long sys_getrandom(void *buf, size_t len)
{
    if (len > 33554431) {
        len = 33554431;
    }
    akatsuki_random_bytes(buf, len);
    return (long)len;
}

/* ---- Miscellaneous ---- */

static long sys_prlimit(int resource, struct rlimit *old)
{
    if (old) {
        switch (resource) {
        case RLIMIT_STACK:
            old->rlim_cur = old->rlim_max = AKATSUKI_STACK_SIZE;
            break;
        case RLIMIT_NOFILE:
            old->rlim_cur = old->rlim_max = MAX_FDS;
            break;
        default:
            old->rlim_cur = old->rlim_max = RLIM_INFINITY;
            break;
        }
    }
    return 0;
}

static long sys_uname(struct utsname *u)
{
    memset(u, 0, sizeof(*u));
    strcpy(u->sysname, "Akatsuki");
    strcpy(u->nodename, "akatsuki");
    strcpy(u->release, "0.1");
    strcpy(u->version, "seL4 Microkit");
    strcpy(u->machine, "x86_64");
    return 0;
}

static void wrfsbase(uintptr_t base)
{
    __asm__ __volatile__("wrfsbase %0" ::"r"(base) : "memory");
}

/* exit_group (Kernel#exit! or C exit; CRuby normally finishes by returning from ruby_main). Treated the same as Ruby
 * finishing */
static __attribute__((noreturn)) void sys_exit(long code)
{
    akatsuki_log_num("akatsuki: exit status=", code);
    akatsuki_finish((int)(code & 0xff));
}

static void report_unimplemented(long n)
{
    static uint8_t reported[512];
    if (n >= 0 && n < (long)sizeof(reported)) {
        if (reported[n]) {
            return;
        }
        reported[n] = 1;
    }
    akatsuki_log_num("akatsuki: unimplemented syscall ", n);
}

/* ---- futex ---- */

#define FUTEX_CMD_MASK 0x7f /* strips FUTEX_PRIVATE_FLAG(128) and FUTEX_CLOCK_REALTIME(256) */

static uint64_t timespec_ns(const struct timespec *ts)
{
    return (uint64_t)ts->tv_sec * 1000000000ULL + ts->tv_nsec;
}

/*
 * musl's pthreads (mutexes, condition variables, join, etc.) all wait here.
 * a1: address, a2: operation, a3: value, a4: time (or requeue count), a5: second address, a6: value to compare
 */
static long sys_futex(volatile int *addr, int op, int val, long a4, volatile int *addr2, int val3)
{
    switch (op & FUTEX_CMD_MASK) {
    case 0: { /* FUTEX_WAIT: a4 is a relative time (NULL means forever) */
        const struct timespec *ts = (const struct timespec *)a4;
        uint64_t deadline = ts ? clock_now_ns() + timespec_ns(ts) : 0;
        if (ts && deadline == 0) {
            deadline = 1;
        }
        return sched_futex_wait(addr, val, deadline);
    }
    case 9: { /* FUTEX_WAIT_BITSET: a4 is an absolute time */
        const struct timespec *ts = (const struct timespec *)a4;
        uint64_t deadline = 0;
        if (ts) {
            deadline = timespec_ns(ts);
            if (op & 256) { /* FUTEX_CLOCK_REALTIME */
                deadline -= (uint64_t)akatsuki_epoch_ns;
            }
            if (deadline == 0) {
                deadline = 1;
            }
        }
        return sched_futex_wait(addr, val, deadline);
    }
    case 1:  /* FUTEX_WAKE */
    case 10: /* FUTEX_WAKE_BITSET */
        return sched_futex_wake(addr, val);
    case 3: /* FUTEX_REQUEUE */
        return sched_futex_requeue(addr, val, addr2, (int)a4);
    case 4: /* FUTEX_CMP_REQUEUE */
        if (*addr != val3) {
            return -EAGAIN;
        }
        return sched_futex_requeue(addr, val, addr2, (int)a4);
    default:
        report_unimplemented(SYS_futex);
        return -ENOSYS;
    }
}

/* Calls that may block a thread. These are handled outside a no-switch section (protecting only what is needed inside) */
static bool may_block(long n)
{
    switch (n) {
    case SYS_futex:
    case SYS_nanosleep:
    case SYS_clock_nanosleep:
    case SYS_poll:
    case SYS_ppoll:
    case SYS_select:
    case SYS_pselect6:
    case SYS_epoll_wait:
    case SYS_epoll_pwait:
    case SYS_read:
    case SYS_readv:
    case SYS_accept:
    case SYS_accept4:
    case SYS_connect:
    case SYS_recvfrom:
    case SYS_sendto:
    case SYS_recvmsg:
    case SYS_sendmsg:
    case SYS_write:  /* console_write protects itself */
    case SYS_writev:
    case SYS_sched_yield:
    case SYS_exit:
    case SYS_exit_group:
        return true;
    default:
        return false;
    }
}

static long dispatch(long n, long a1, long a2, long a3, long a4, long a5, long a6);

/* ---- Entry point ---- */

/* ---- Signals ----
 *
 * The Ruby PD is a single process, and nobody sends it signals. The only thing arriving from outside is the ACPI
 * power button detected by the power PD (cloud shutdown, QEMU system_powerdown), which services.c turns into SIGTERM
 * (same as Docker's docker stop). A kill to ourselves (Process.kill(:TERM, $$)) is treated the same way.
 *
 * Handlers registered with rt_sigaction are remembered and, like Linux, called on return from a system call (outside
 * a no-switch section, on a Ruby thread, so handlers may use system calls). A blocked main thread has its wait
 * interrupted (-EINTR) and returns. CRuby's handler only records the signal and wakes the main thread; trap (Puma's TERM) is
 * run later by the main thread.
 */
struct k_sigaction {
    void (*handler)(int);
    unsigned long flags;
    void (*restorer)(void);
    uint64_t mask;
};
#define K_SIG_DFL ((void (*)(int))0)
#define K_SIG_IGN ((void (*)(int))1)
#define K_SA_SIGINFO 4
#define K_SA_RESETHAND 0x80000000ul

static struct k_sigaction sigactions[65];
static volatile uint64_t pending_signals;
static int delivering;

static long sys_rt_sigaction(int sig, const struct k_sigaction *act, struct k_sigaction *old)
{
    if (sig < 1 || sig > 64 || ((sig == SIGKILL || sig == SIGSTOP) && act)) {
        return -EINVAL;
    }
    if (old) {
        *old = sigactions[sig];
    }
    if (act) {
        sigactions[sig] = *act;
    }
    return 0;
}

void akatsuki_signal_raise(int sig)
{
    if (sig < 1 || sig > 64) {
        return;
    }
    sched_critical_enter();
    pending_signals |= (uint64_t)1 << (sig - 1);
    sched_critical_exit();
    if (sched_active()) {
        sched_interrupt(1); /* interrupt the main thread's (tid 1) wait and make it return from the system call */
    }
}

/* Called on return from a system call (outside a no-switch section) */
static void deliver_signals(void)
{
    if (delivering) {
        return; /* a system call inside a handler */
    }
    delivering = 1;
    while (pending_signals) {
        sched_critical_enter();
        int sig = __builtin_ctzll(pending_signals) + 1;
        pending_signals &= ~((uint64_t)1 << (sig - 1));
        struct k_sigaction a = sigactions[sig];
        if (a.flags & K_SA_RESETHAND) {
            sigactions[sig].handler = K_SIG_DFL;
        }
        sched_critical_exit();
        if (a.handler == K_SIG_IGN) {
            continue;
        }
        if (a.handler == K_SIG_DFL) {
            akatsuki_log_num("akatsuki: no handler for signal, ignored: ", sig);
            continue;
        }
        if (a.flags & K_SA_SIGINFO) {
            siginfo_t si;
            memset(&si, 0, sizeof(si));
            si.si_signo = sig;
            si.si_code = SI_USER;
            ((void (*)(int, siginfo_t *, void *))(void *)a.handler)(sig, &si, NULL);
        } else {
            a.handler(sig);
        }
    }
    delivering = 0;
}

/* Counts per system call number (akatsuki_syscall_stats_log; printed at the end with AKATSUKI_SYSCALL_STATS=1) */
#define SYSCALL_STATS_MAX 512
static uint64_t syscall_counts[SYSCALL_STATS_MAX];

void akatsuki_syscall_stats_log(void)
{
    /* The top 15 */
    bool shown[SYSCALL_STATS_MAX] = { false };
    uint64_t total = 0;
    for (int i = 0; i < SYSCALL_STATS_MAX; i++) {
        total += syscall_counts[i];
    }
    akatsuki_log_num("akatsuki: syscalls total=", (long)total);
    for (int k = 0; k < 15; k++) {
        int best = -1;
        for (int i = 0; i < SYSCALL_STATS_MAX; i++) {
            if (!shown[i] && syscall_counts[i] && (best < 0 || syscall_counts[i] > syscall_counts[best])) {
                best = i;
            }
        }
        if (best < 0) {
            break;
        }
        shown[best] = true;
        char label[48] = "akatsuki:   syscall ";
        size_t len = strlen(label);
        int v = best, digits[4], nd = 0;
        do {
            digits[nd++] = v % 10;
            v /= 10;
        } while (v && nd < 4);
        while (nd) {
            label[len++] = (char)('0' + digits[--nd]);
        }
        label[len++] = '=';
        label[len] = '\0';
        akatsuki_log_num(label, (long)syscall_counts[best]);
    }
}

long akatsuki_vsyscall(long n, ...)
{
    if (n >= 0 && n < SYSCALL_STATS_MAX) {
        syscall_counts[n]++;
    }
    va_list ap;
    va_start(ap, n);
    long a1 = va_arg(ap, long);
    long a2 = va_arg(ap, long);
    long a3 = va_arg(ap, long);
    long a4 = va_arg(ap, long);
    long a5 = va_arg(ap, long);
    long a6 = va_arg(ap, long);
    va_end(ap);

    long r;
    if (may_block(n)) {
        r = dispatch(n, a1, a2, a3, a4, a5, a6);
    } else {
        /* The file descriptor table, mmap bookkeeping, etc. are shared between threads, so protect them all together */
        sched_critical_enter();
        r = dispatch(n, a1, a2, a3, a4, a5, a6);
        sched_critical_exit();
    }
    if (pending_signals && sched_active() && !sched_in_critical()) {
        int saved = errno;
        deliver_signals();
        errno = saved;
    }
    return r;
}

/* ---- Dispatch ---- */

static long dispatch(long n, long a1, long a2, long a3, long a4, long a5, long a6)
{
    switch (n) {
    /* Files */
    case SYS_open:
        return sys_open_at(-100 /* AT_FDCWD */, (const char *)a1, (int)a2, (int)a3);
    case SYS_openat:
        return sys_open_at((int)a1, (const char *)a2, (int)a3, (int)a4);
    case SYS_close:
        return sys_close_fd((int)a1);
    case SYS_read:
        return sys_read_fd((int)a1, (void *)a2, (size_t)a3);
    case SYS_pread64:
        return sys_pread_fd((int)a1, (void *)a2, (size_t)a3, (off_t)a4);
    case SYS_readv: {
        const struct { void *base; size_t len; } *iov = (const void *)a2;
        long total = 0;
        for (int i = 0; i < (int)a3; i++) {
            long r = sys_read_fd((int)a1, iov[i].base, iov[i].len);
            if (r < 0) {
                return total ? total : r;
            }
            total += r;
            if ((size_t)r < iov[i].len) {
                break;
            }
        }
        return total;
    }
    case SYS_write:
        return sys_write_fd((int)a1, (const void *)a2, (size_t)a3);
    case SYS_writev: {
        const struct { const void *base; size_t len; } *iov = (const void *)a2;
        long total = 0;
        for (int i = 0; i < (int)a3; i++) {
            long r = sys_write_fd((int)a1, iov[i].base, iov[i].len);
            if (r < 0) {
                return total ? total : r;
            }
            total += r;
        }
        return total;
    }
    case SYS_lseek:
        return sys_lseek_fd((int)a1, (off_t)a2, (int)a3);
    case SYS_stat:
        return sys_stat_path(-100, (const char *)a1, (void *)a2, 0);
    case SYS_lstat:
        return sys_stat_path(-100, (const char *)a1, (void *)a2, 0);
    case SYS_newfstatat:
        return sys_stat_path((int)a1, (const char *)a2, (void *)a3, (int)a4);
    case SYS_fstat:
        return sys_fstat_fd((int)a1, (void *)a2);
    case SYS_statx:
        return -ENOSYS; /* musl falls back to newfstatat */
    case SYS_access:
        return sys_access_path(-100, (const char *)a1, (int)a2);
    case SYS_faccessat:
    case SYS_faccessat2:
        return sys_access_path((int)a1, (const char *)a2, (int)a3);
    case SYS_getdents64:
        return sys_getdents64((int)a1, (void *)a2, (size_t)a3);
    case SYS_readlink:
    case SYS_readlinkat:
        return -EINVAL; /* there are no symbolic links */

    /* Writable locations (fs PD) and the current directory (used by bin/rails server) */
    case SYS_getcwd:
        return sys_getcwd((char *)a1, (size_t)a2);
    case SYS_chdir:
        return sys_chdir((const char *)a1);
    case SYS_fchdir:
        return sys_fchdir((int)a1);
    case SYS_pwrite64:
        return sys_pwrite_fd((int)a1, (const void *)a2, (size_t)a3, (off_t)a4);
    case SYS_mkdir:
        return sys_mkdir_at(-100, (const char *)a1, (int)a2);
    case SYS_mkdirat:
        return sys_mkdir_at((int)a1, (const char *)a2, (int)a3);
    case SYS_rmdir:
        return sys_unlink_at(-100, (const char *)a1, 0x200 /* AT_REMOVEDIR */);
    case SYS_unlink:
        return sys_unlink_at(-100, (const char *)a1, 0);
    case SYS_unlinkat:
        return sys_unlink_at((int)a1, (const char *)a2, (int)a3);
    case SYS_rename:
        return sys_rename_at(-100, (const char *)a1, -100, (const char *)a2);
    case SYS_renameat:
        return sys_rename_at((int)a1, (const char *)a2, (int)a3, (const char *)a4);
    case SYS_renameat2:
        if (a5 != 0) {
            return -EINVAL; /* RENAME_NOREPLACE etc. are not handled */
        }
        return sys_rename_at((int)a1, (const char *)a2, (int)a3, (const char *)a4);
    case SYS_link:
    case SYS_linkat:
    case SYS_symlink:
    case SYS_symlinkat:
        /* Hard links and symbolic links cannot be created (writable locations are FAT and tmpfs). Like Linux FAT
         * (vfat), return EPERM (ENOSYS until 2026-12-28). Paperclip etc. fall back to copying on EPERM (the rescue in
         * FileUtils.ln) */
        return -EPERM;
    case SYS_ftruncate:
        return sys_ftruncate_fd((int)a1, (off_t)a2);
    case SYS_truncate:
        return sys_truncate_path((const char *)a1, (off_t)a2);
    case SYS_utimensat:
        return sys_utimens_at((int)a1, (const char *)a2, (int)a4);
    case SYS_fsync:
    case SYS_fdatasync:
    case SYS_sync:
    case SYS_syncfs:
    case SYS_flock:
        return 0; /* the fs PD is in memory, so there is nothing to flush to. Locks are unnecessary with one process */
    case SYS_chmod:
    case SYS_fchmod:
    case SYS_fchmodat:
    case SYS_chown:
    case SYS_fchown:
    case SYS_lchown:
    case SYS_fchownat:
        return 0; /* ownership and permissions are not handled */
    case SYS_umask:
        return 022;
    case SYS_fcntl:
        return sys_fcntl((int)a1, (int)a2, a3);
    case SYS_ioctl: {
        struct fd_entry *e = fd_get((int)a1);
        if (e && e->kind == FD_SOCKET && a2 == FIONREAD) {
            *(int *)a3 = (int)net_pending_bytes(e->sock);
            return 0;
        }
        if (e && a2 == FIONBIO) {
            e->nonblock = *(int *)a3 != 0;
            return 0;
        }
        if (e && e->kind == FD_CONSOLE) {
            return console_ioctl((unsigned long)a2, a3); /* termios and window size (tty.c) */
        }
        return -ENOTTY;
    }

    /* Sockets (net.c). Calls that may block are listed in may_block() */
    case SYS_socket:
        return net_socket((int)a1, (int)a2, (int)a3);
    case SYS_socketpair:
        return -EOPNOTSUPP;
    case SYS_bind:
        return net_bind((int)a1, (const struct sockaddr *)a2, (socklen_t)a3);
    case SYS_listen:
        return net_listen((int)a1, (int)a2);
    case SYS_accept:
        return net_accept((int)a1, (struct sockaddr *)a2, (socklen_t *)a3, 0);
    case SYS_accept4:
        return net_accept((int)a1, (struct sockaddr *)a2, (socklen_t *)a3, (int)a4);
    case SYS_connect:
        return net_connect((int)a1, (const struct sockaddr *)a2, (socklen_t)a3);
    /* Send/receive. For TCP the destination and source are the connection peer; for UDP (name resolution etc.) per
     * datagram (net.c) */
    case SYS_recvfrom:
        return net_recvfrom((int)a1, (void *)a2, (size_t)a3, (int)a4, (struct sockaddr *)a5, (socklen_t *)a6);
    case SYS_sendto:
        return net_sendto((int)a1, (const void *)a2, (size_t)a3, (int)a4, (const struct sockaddr *)a5,
                          (socklen_t)a6);
    case SYS_recvmsg:
        return net_recvmsg((int)a1, (struct msghdr *)a2, (int)a3);
    case SYS_sendmsg:
        return net_sendmsg((int)a1, (const struct msghdr *)a2, (int)a3);
    case SYS_shutdown:
        return net_shutdown((int)a1, (int)a2);
    case SYS_getsockname:
        return net_getname((int)a1, (struct sockaddr *)a2, (socklen_t *)a3, false);
    case SYS_getpeername:
        return net_getname((int)a1, (struct sockaddr *)a2, (socklen_t *)a3, true);
    case SYS_setsockopt:
        return net_setsockopt((int)a1, (int)a2, (int)a3, (const void *)a4, (socklen_t)a5);
    case SYS_getsockopt:
        return net_getsockopt((int)a1, (int)a2, (int)a3, (void *)a4, (socklen_t *)a5);
    case SYS_pipe:
        return sys_pipe2((int *)a1, 0);
    case SYS_pipe2:
        return sys_pipe2((int *)a1, (int)a2);
    case SYS_dup: /* fdev.c */
        return sys_dup((int)a1, -1, 0, 0);
    case SYS_dup2:
        return sys_dup((int)a1, (int)a2, 0, 0);
    case SYS_dup3:
        return (int)a1 == (int)a2 ? -EINVAL : sys_dup((int)a1, (int)a2, 0, (int)a3);

    /* eventfd, epoll, poll */
    case SYS_eventfd:
        return sys_eventfd((unsigned int)a1, 0);
    case SYS_eventfd2:
        return sys_eventfd((unsigned int)a1, (int)a2);
    case SYS_epoll_create:
        return sys_epoll_create(0);
    case SYS_epoll_create1:
        return sys_epoll_create((int)a1);
    case SYS_epoll_ctl:
        return sys_epoll_ctl((int)a1, (int)a2, (int)a3, (void *)a4);
    case SYS_epoll_wait:
    case SYS_epoll_pwait:
        return sys_epoll_wait((int)a1, (void *)a2, (int)a3, (int)a4);
    case SYS_poll:
        return sys_poll((void *)a1, (unsigned long)a2, (int)a3);
    case SYS_select: {
        /* a5: struct timeval * (NULL means forever) */
        const long *tv = (const long *)a5;
        int ms = tv ? (int)(tv[0] * 1000 + tv[1] / 1000) : -1;
        return sys_select((int)a1, (void *)a2, (void *)a3, (void *)a4, ms);
    }
    case SYS_pselect6: {
        /* a5: struct timespec * (NULL means forever). The signal mask in a6 is ignored */
        const struct timespec *ts = (const struct timespec *)a5;
        int ms = ts ? (int)(ts->tv_sec * 1000 + ts->tv_nsec / 1000000) : -1;
        return sys_select((int)a1, (void *)a2, (void *)a3, (void *)a4, ms);
    }
    case SYS_ppoll: {
        const struct timespec *ts = (const struct timespec *)a3;
        int ms = ts ? (int)(ts->tv_sec * 1000 + ts->tv_nsec / 1000000) : -1;
        return sys_poll((void *)a1, (unsigned long)a2, ms);
    }

    /* Memory */
    case SYS_mmap:
        return sys_mmap((uintptr_t)a1, (size_t)a2, (int)a3, (int)a4, (int)a5, (off_t)a6);
    case SYS_munmap:
        return sys_munmap((uintptr_t)a1, (size_t)a2);
    case SYS_brk:
        return 0; /* always fail so musl's malloc uses mmap */
    case SYS_mremap:
        return sys_mremap((uintptr_t)a1, (size_t)a2, (size_t)a3, (int)a4); /* mem.c */
    case SYS_mprotect:
    case SYS_madvise:
        return 0;

    /* Time */
    case SYS_clock_gettime:
        return sys_clock_gettime((clockid_t)a1, (struct timespec *)a2);
    case SYS_clock_getres: {
        struct timespec *ts = (struct timespec *)a2;
        if (ts) {
            ts->tv_sec = 0;
            ts->tv_nsec = 1;
        }
        return 0;
    }
    case SYS_gettimeofday: {
        struct timespec ts;
        sys_clock_gettime(CLOCK_REALTIME, &ts);
        long *tv = (long *)a1;
        if (tv) {
            tv[0] = ts.tv_sec;
            tv[1] = ts.tv_nsec / 1000;
        }
        return 0;
    }
    case SYS_nanosleep: {
        const struct timespec *req = (const struct timespec *)a1;
        uint64_t deadline = clock_now_ns() + timespec_ns(req);
        if (sched_active()) {
            return sched_sleep_until(deadline);
        }
        wait_event(false, deadline);
        return 0;
    }
    case SYS_clock_nanosleep: {
        /* a1: clock, a2: flags (TIMER_ABSTIME = 1), a3: time */
        const struct timespec *req = (const struct timespec *)a3;
        uint64_t t = (uint64_t)req->tv_sec * 1000000000ULL + req->tv_nsec;
        if (a2 & 1) {
            if (a1 == CLOCK_REALTIME) {
                t -= (uint64_t)akatsuki_epoch_ns;
            }
        } else {
            t += clock_now_ns();
        }
        if (sched_active()) {
            return sched_sleep_until(t);
        }
        wait_event(false, t);
        return 0;
    }

    /* Threads, TLS, processes */
    case SYS_set_thread_area:
        wrfsbase((uintptr_t)a1);
        return 0;
    case SYS_arch_prctl:
        if (a1 == 0x1002 /* ARCH_SET_FS */) {
            wrfsbase((uintptr_t)a2);
            return 0;
        }
        return -EINVAL;
    case SYS_set_tid_address: /* musl receives the main thread's tid (1) here */
    case SYS_gettid:
        return sched_current_tid();
    case SYS_getpid:
        return 1;
    case SYS_getppid:
        return 0;
    case SYS_getuid:
    case SYS_geteuid:
    case SYS_getgid:
    case SYS_getegid:
        return 0;
    case SYS_futex:
        if (!sched_active()) {
            return (a2 & FUTEX_CMD_MASK) == 1 ? 0 : -EAGAIN; /* with a single thread there is nobody to wait for */
        }
        return sys_futex((volatile int *)a1, (int)a2, (int)a3, a4, (volatile int *)a5, (int)a6);
    case SYS_sched_yield:
        if (sched_active()) {
            sched_thread_yield();
        }
        return 0;
    case SYS_sched_getaffinity: {
        if ((size_t)a2 < sizeof(unsigned long)) {
            return -EINVAL;
        }
        memset((void *)a3, 0, (size_t)a2);
        *(unsigned long *)a3 = 1; /* CPU 0 only */
        return sizeof(unsigned long);
    }
    case SYS_rt_sigaction:
        return sys_rt_sigaction((int)a1, (const struct k_sigaction *)a2, (struct k_sigaction *)a3);
    case SYS_rt_sigprocmask:
        if (a3) {
            memset((void *)a3, 0, 8);
        }
        return 0;
    case SYS_tkill: /* CRuby uses it to wake a blocked thread (ubf). Interrupts the wait with -EINTR */
        return sched_active() ? sched_interrupt((int)a1) : 0;
    case SYS_tgkill:
        return sched_active() ? sched_interrupt((int)a2) : 0;
    case SYS_kill:
        /* Deliver only signals to ourselves (pid 1, or 0 = our own process group) (on return from a system call) */
        if ((a1 == 1 || a1 == 0) && a2 > 0) {
            akatsuki_signal_raise((int)a2);
        }
        return 0;
    case SYS_sigaltstack:
    case SYS_set_robust_list:
        return 0;
    case SYS_prlimit64:
        return sys_prlimit((int)a2, (struct rlimit *)a4);
    case SYS_getrlimit:
        return sys_prlimit((int)a1, (struct rlimit *)a2);
    case SYS_setrlimit:
        return 0;
    case SYS_getrusage:
        memset((void *)a2, 0, sizeof(struct rusage));
        return 0;
    case SYS_uname:
        return sys_uname((struct utsname *)a1);
    case SYS_getrandom:
        return sys_getrandom((void *)a1, (size_t)a2);
    case SYS_exit:
        /* The end of musl's __pthread_exit. For threads other than the main thread, terminate only that thread */
        if (sched_active() && sched_current_tid() != 1) {
            sched_exit_thread(NULL, 0);
        }
        sys_exit(a1);
    case SYS_exit_group:
        sys_exit(a1);
    case SYS_membarrier:
        return 0;
    case SYS_prctl:
        return 0; /* PR_SET_NAME (thread name) etc. Ignored */

    default:
        report_unimplemented(n);
        return -ENOSYS;
    }
}
