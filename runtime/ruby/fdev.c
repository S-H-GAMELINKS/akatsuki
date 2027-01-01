/*
 * File descriptor table, console, eventfd / epoll, poll, select
 *
 * All waiting is left to wait_event() in services.c.
 * - stdin (fd 0) is the sDDF serial receive queue
 * - eventfd is used by CRuby to wake threads. When written, threads waiting for I/O are woken
 *   (sched_wake_io). Woken threads recheck whether they are ready
 * - The fd table is protected by the caller (vsyscall.c) with a no-switch section. Waits such as poll happen outside it
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/select.h>
#include "sys.h"
#include "sched_api.h"

/* Time conversion */
#define NS_PER_MS 1000000ULL

/* ---- pipe (Puma uses IO.pipe to wake threads) ---- */

#define MAX_PIPES 16
#define PIPE_CAPACITY 65536

struct pipe_buf {
    bool used;
    int readers;
    int writers;
    size_t head;
    size_t len;
    char data[PIPE_CAPACITY];
};

static struct pipe_buf pipes[MAX_PIPES];
static long pipe_write(struct fd_entry *e, const void *buf, size_t count);
static uint32_t pipe_events(struct fd_entry *e);

struct fd_entry fd_table[MAX_FDS] = {
    [0] = { .kind = FD_CONSOLE },
    [1] = { .kind = FD_CONSOLE },
    [2] = { .kind = FD_CONSOLE },
};

int fd_alloc(enum fd_kind kind)
{
    for (int i = 3; i < MAX_FDS; i++) {
        if (fd_table[i].kind == FD_FREE) {
            memset(&fd_table[i], 0, sizeof(fd_table[i]));
            fd_table[i].kind = kind;
            return i;
        }
    }
    return -EMFILE;
}

struct fd_entry *fd_get(int fd)
{
    if (fd < 0 || fd >= MAX_FDS || fd_table[fd].kind == FD_FREE) {
        return NULL;
    }
    return &fd_table[fd];
}

long sys_write_fd(int fd, const void *buf, size_t count)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    switch (e->kind) {
    case FD_CONSOLE:
        console_write(buf, count);
        return count;
    case FD_EVENTFD: {
        uint64_t v;
        if (count < 8) {
            return -EINVAL;
        }
        memcpy(&v, buf, 8);
        sched_critical_enter(); /* write is not protected from outside, so protect it here */
        e->counter += v;
        sched_wake_io(); /* make threads waiting in poll / epoll / read recheck */
        sched_critical_exit();
        return 8;
    }
    case FD_SOCKET:
        return net_send(fd, buf, count, 0);
    case FD_PIPE:
        return e->pipe_write ? pipe_write(e, buf, count) : -EBADF;
    case FD_WFILE:
        return sys_write_file(e, buf, count); /* fs PD */
    case FD_WDIR:
        return -EISDIR;
    case FD_RANDOM:
        return (long)count; /* like Linux, writes are accepted and discarded */
    case FD_FILE:
    case FD_DIR:
        return -EBADF; /* read-only */
    default:
        return -EBADF;
    }
}

/* Inside a no-switch section (vsyscall.c wraps it) */
long sys_pipe2(int *fds, int flags)
{
    int p = -1;
    for (int i = 0; i < MAX_PIPES; i++) {
        if (!pipes[i].used) {
            p = i;
            break;
        }
    }
    if (p < 0) {
        return -ENFILE;
    }
    int r = fd_alloc(FD_PIPE);
    if (r < 0) {
        return r;
    }
    int w = fd_alloc(FD_PIPE);
    if (w < 0) {
        fd_table[r].kind = FD_FREE;
        return w;
    }
    pipes[p].used = true;
    pipes[p].readers = 1;
    pipes[p].writers = 1;
    pipes[p].head = 0;
    pipes[p].len = 0;
    for (int i = 0; i < 2; i++) {
        struct fd_entry *e = &fd_table[i == 0 ? r : w];
        e->pipe = p;
        e->pipe_write = i == 1;
        e->nonblock = (flags & O_NONBLOCK) != 0;
        e->cloexec = (flags & O_CLOEXEC) != 0;
    }
    fds[0] = r;
    fds[1] = w;
    return 0;
}

/* May block (read is not protected from outside) */
long pipe_read(struct fd_entry *e, void *buf, size_t count)
{
    struct pipe_buf *pb = &pipes[e->pipe];
    for (;;) {
        sched_critical_enter();
        if (pb->len > 0) {
            size_t n = count < pb->len ? count : pb->len;
            for (size_t i = 0; i < n; i++) {
                ((char *)buf)[i] = pb->data[(pb->head + i) % PIPE_CAPACITY];
            }
            pb->head = (pb->head + n) % PIPE_CAPACITY;
            pb->len -= n;
            sched_wake_io(); /* tell threads waiting to write that there is space */
            sched_critical_exit();
            return n;
        }
        bool eof = pb->writers == 0;
        sched_critical_exit();
        if (eof || count == 0) {
            return 0;
        }
        if (e->nonblock) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

/* May block (write is not protected from outside) */
static long pipe_write(struct fd_entry *e, const void *buf, size_t count)
{
    struct pipe_buf *pb = &pipes[e->pipe];
    for (;;) {
        sched_critical_enter();
        if (pb->readers == 0) {
            sched_critical_exit();
            return -EPIPE;
        }
        size_t space = PIPE_CAPACITY - pb->len;
        if (space > 0) {
            size_t n = count < space ? count : space;
            for (size_t i = 0; i < n; i++) {
                pb->data[(pb->head + pb->len + i) % PIPE_CAPACITY] = ((const char *)buf)[i];
            }
            pb->len += n;
            sched_wake_io(); /* notify threads waiting to read */
            sched_critical_exit();
            return n;
        }
        sched_critical_exit();
        if (e->nonblock) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

static uint32_t pipe_events(struct fd_entry *e)
{
    struct pipe_buf *pb = &pipes[e->pipe];
    uint32_t r = 0;
    if (e->pipe_write) {
        if (pb->readers == 0) {
            r |= EPOLLERR;
        } else if (pb->len < PIPE_CAPACITY) {
            r |= EPOLLOUT;
        }
    } else {
        if (pb->len > 0) {
            r |= EPOLLIN;
        }
        if (pb->writers == 0) {
            r |= EPOLLIN | EPOLLHUP;
        }
    }
    return r;
}

long sys_close_fd(int fd)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind == FD_CONSOLE && fd <= 2) {
        return 0; /* 0, 1, 2 are not closed (dup'ed ones are) */
    }
    if (e->kind == FD_SOCKET) {
        net_close(e->sock);
    }
    if (e->kind == FD_PIPE) {
        struct pipe_buf *pb = &pipes[e->pipe];
        if (e->pipe_write) {
            pb->writers--;
        } else {
            pb->readers--;
        }
        if (pb->readers == 0 && pb->writers == 0) {
            pb->used = false;
        }
        sched_wake_io(); /* tell the other side about EOF or EPIPE */
    }
    e->kind = FD_FREE;
    return 0;
}

/*
 * dup, dup2, dup3, and fcntl F_DUPFD (inside a no-switch section). If newfd is negative, the lowest free number >=
 * min is used. trilogy (the MySQL client) dups the socket of a Ruby IO and uses it.
 * Handles sockets (net.c counts references), pipes, the console, and files (the read position is not shared).
 * eventfd, epoll and writable directories are not handled
 */
long sys_dup(int oldfd, int newfd, int min, int flags)
{
    struct fd_entry *e = fd_get(oldfd);
    if (!e) {
        return -EBADF;
    }
    switch (e->kind) {
    case FD_SOCKET:
    case FD_PIPE:
    case FD_CONSOLE:
    case FD_FILE:
    case FD_DIR:
    case FD_WFILE:
    case FD_RANDOM:
        break;
    default:
        akatsuki_log_num("akatsuki: dup of this kind of file descriptor is not supported, kind=", (long)e->kind);
        return -EINVAL;
    }
    if (newfd == oldfd) {
        return newfd;
    }
    if (newfd >= 0) {
        if (newfd >= MAX_FDS) {
            return -EBADF;
        }
        if (newfd <= 2) {
            return -EBUSY; /* re-pointing stdin/stdout/stderr (reopen) is not handled */
        }
        if (fd_table[newfd].kind != FD_FREE) {
            sys_close_fd(newfd);
        }
    } else {
        newfd = -1;
        for (int i = min > 3 ? min : 3; i < MAX_FDS; i++) {
            if (fd_table[i].kind == FD_FREE) {
                newfd = i;
                break;
            }
        }
        if (newfd < 0) {
            return -EMFILE;
        }
    }
    fd_table[newfd] = *e;
    fd_table[newfd].cloexec = (flags & O_CLOEXEC) != 0;
    if (e->kind == FD_SOCKET) {
        net_dup(e->sock);
    } else if (e->kind == FD_PIPE) {
        if (e->pipe_write) {
            pipes[e->pipe].writers++;
        } else {
            pipes[e->pipe].readers++;
        }
    }
    return newfd;
}

long sys_eventfd(unsigned int initval, int flags)
{
    int fd = fd_alloc(FD_EVENTFD);
    if (fd < 0) {
        return fd;
    }
    fd_table[fd].counter = initval;
    fd_table[fd].cloexec = (flags & O_CLOEXEC) != 0;
    fd_table[fd].nonblock = (flags & O_NONBLOCK) != 0; /* EFD_NONBLOCK has the same value as O_NONBLOCK */
    return fd;
}

long sys_epoll_create(int flags)
{
    int fd = fd_alloc(FD_EPOLL);
    if (fd < 0) {
        return fd;
    }
    fd_table[fd].cloexec = (flags & O_CLOEXEC) != 0;
    return fd;
}

long sys_epoll_ctl(int epfd, int op, int fd, void *event)
{
    struct fd_entry *ep = fd_get(epfd);
    struct epoll_event *ev = event;
    if (!ep || ep->kind != FD_EPOLL) {
        return -EBADF;
    }
    int idx = -1;
    for (int i = 0; i < ep->nwatch; i++) {
        if (ep->watch[i].fd == fd) {
            idx = i;
        }
    }
    switch (op) {
    case EPOLL_CTL_ADD:
        if (idx >= 0) {
            return -EEXIST;
        }
        if (ep->nwatch >= EPOLL_MAX_WATCH) {
            return -ENOSPC;
        }
        idx = ep->nwatch++;
        ep->watch[idx].fd = fd;
        /* fallthrough */
    case EPOLL_CTL_MOD:
        if (idx < 0) {
            return -ENOENT;
        }
        ep->watch[idx].events = ev->events;
        ep->watch[idx].data = ev->data.u64;
        return 0;
    case EPOLL_CTL_DEL:
        if (idx < 0) {
            return -ENOENT;
        }
        ep->watch[idx] = ep->watch[--ep->nwatch];
        return 0;
    default:
        return -EINVAL;
    }
}

static uint32_t ready_events(int fd, uint32_t want)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return 0;
    }
    uint32_t r = 0;
    switch (e->kind) {
    case FD_EVENTFD:
        if (e->counter) {
            r |= EPOLLIN;
        }
        r |= EPOLLOUT;
        break;
    case FD_CONSOLE:
        if (fd == 0) {
            r |= console_readable() ? EPOLLIN : 0;
        } else {
            r |= EPOLLOUT;
        }
        break;
    case FD_FILE:
        r |= EPOLLIN;
        break;
    case FD_RANDOM: /* always readable (like getrandom, never waits) */
    case FD_WFILE: /* regular files are always readable and writable, on Linux too */
        r |= EPOLLIN | EPOLLOUT;
        break;
    case FD_SOCKET:
        r |= net_events(e->sock, want); /* POLLIN etc. have the same values as EPOLLIN etc. */
        break;
    case FD_PIPE:
        r |= pipe_events(e);
        break;
    default:
        break;
    }
    return r & (want | EPOLLERR | EPOLLHUP);
}

static int collect_epoll(struct fd_entry *ep, struct epoll_event *out, int maxevents, bool *watches_stdin)
{
    int n = 0;
    *watches_stdin = false;
    for (int i = 0; i < ep->nwatch; i++) {
        if (ep->watch[i].fd == 0 && (ep->watch[i].events & EPOLLIN)) {
            *watches_stdin = true;
        }
        if (n >= maxevents) {
            continue;
        }
        uint32_t r = ready_events(ep->watch[i].fd, ep->watch[i].events);
        if (r) {
            out[n].events = r;
            out[n].data.u64 = ep->watch[i].data;
            n++;
        }
    }
    return n;
}

static int collect_poll(struct pollfd *fds, unsigned long nfds, bool *watches_stdin)
{
    int n = 0;
    *watches_stdin = false;
    for (unsigned long i = 0; i < nfds; i++) {
        fds[i].revents = 0;
        if (fds[i].fd < 0) {
            continue;
        }
        if (fds[i].fd == 0 && (fds[i].events & POLLIN)) {
            *watches_stdin = true;
        }
        if (!fd_get(fds[i].fd)) {
            fds[i].revents = POLLNVAL;
        } else {
            fds[i].revents = (short)ready_events(fds[i].fd, ((uint32_t)fds[i].events & (POLLIN | POLLOUT)));
        }
        if (fds[i].revents) {
            n++;
        }
    }
    return n;
}

/*
 * If nothing is ready, waits until the state changes or the deadline.
 * Returns 1 (recheck), 0 (deadline, or cannot wait), or -EINTR
 * Before the scheduler runs, nobody can change an eventfd, so an indefinite wait with neither stdin nor a deadline
 * returns 0 immediately.
 */
static long wait_for_change(bool watches_stdin, int timeout_ms, uint64_t start_ns)
{
    if (timeout_ms == 0) {
        return 0;
    }
    uint64_t deadline = timeout_ms > 0 ? start_ns + (uint64_t)timeout_ms * NS_PER_MS : 0;
    if (!sched_active() && !watches_stdin && deadline == 0) {
        return 0;
    }
    return wait_event(watches_stdin, deadline);
}

long sys_epoll_wait(int epfd, void *events, int maxevents, int timeout_ms)
{
    struct fd_entry *ep = fd_get(epfd);
    if (!ep || ep->kind != FD_EPOLL) {
        return -EBADF;
    }
    uint64_t start = clock_now_ns();
    bool watches_stdin;
    for (;;) {
        sched_critical_enter();
        int n = collect_epoll(ep, events, maxevents, &watches_stdin);
        sched_critical_exit();
        if (n > 0) {
            return n;
        }
        long r = wait_for_change(watches_stdin, timeout_ms, start);
        if (r <= 0) {
            return r;
        }
    }
}

long sys_poll(void *fds_, unsigned long nfds, int timeout_ms)
{
    struct pollfd *fds = fds_;
    uint64_t start = clock_now_ns();
    bool watches_stdin;
    for (;;) {
        sched_critical_enter();
        int n = collect_poll(fds, nfds, &watches_stdin);
        sched_critical_exit();
        if (n > 0) {
            return n;
        }
        long r = wait_for_change(watches_stdin, timeout_ms, start);
        if (r <= 0) {
            return r;
        }
    }
}

/* select is converted to poll and uses the same wait */
long sys_select(int nfds, void *readfds_, void *writefds_, void *exceptfds_, int timeout_ms)
{
    fd_set *rfds = readfds_, *wfds = writefds_, *efds = exceptfds_;
    struct pollfd pfds[MAX_FDS];
    int n = 0;
    if (nfds > MAX_FDS) {
        nfds = MAX_FDS;
    }
    for (int fd = 0; fd < nfds; fd++) {
        short ev = 0;
        if (rfds && FD_ISSET(fd, rfds)) {
            ev |= POLLIN;
        }
        if (wfds && FD_ISSET(fd, wfds)) {
            ev |= POLLOUT;
        }
        if (ev) {
            pfds[n].fd = fd;
            pfds[n].events = ev;
            n++;
        }
    }
    long r = sys_poll(pfds, n, timeout_ms);
    if (r < 0) {
        return r;
    }
    if (rfds) {
        FD_ZERO(rfds);
    }
    if (wfds) {
        FD_ZERO(wfds);
    }
    if (efds) {
        FD_ZERO(efds);
    }
    long count = 0;
    for (int i = 0; i < n; i++) {
        if (pfds[i].revents & POLLNVAL) {
            return -EBADF;
        }
        if ((pfds[i].revents & POLLIN) && rfds) {
            FD_SET(pfds[i].fd, rfds);
            count++;
        }
        if ((pfds[i].revents & POLLOUT) && wfds) {
            FD_SET(pfds[i].fd, wfds);
            count++;
        }
    }
    return count;
}

long sys_fcntl(int fd, int cmd, long arg)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    switch (cmd) {
    case F_GETFD:
        return e->cloexec ? FD_CLOEXEC : 0;
    case F_SETFD:
        e->cloexec = (arg & FD_CLOEXEC) != 0;
        return 0;
    case F_GETFL:
        if (e->kind == FD_FILE || e->kind == FD_DIR) {
            return O_RDONLY | (e->nonblock ? O_NONBLOCK : 0);
        }
        if (e->kind == FD_WFILE || e->kind == FD_WDIR) {
            return e->fs_accmode | (e->fs_append ? O_APPEND : 0) | (e->nonblock ? O_NONBLOCK : 0);
        }
        return O_RDWR | (e->nonblock ? O_NONBLOCK : 0);
    case F_SETFL:
        e->nonblock = (arg & O_NONBLOCK) != 0;
        return 0;
    case F_DUPFD:
        return sys_dup(fd, -1, (int)arg, 0);
    case F_DUPFD_CLOEXEC:
        return sys_dup(fd, -1, (int)arg, O_CLOEXEC);
    /*
     * File locks (used by SQLite). The ruby PD is a single process, so there is no conflict with other processes.
     * Locks always succeed, and F_GETLK answers "not locked".
     * Mutual exclusion between threads is done by SQLite itself with pthread mutexes (SQLITE_THREADSAFE=1)
     */
    case F_SETLK:
    case F_SETLKW:
    case 37: /* F_OFD_SETLK (musl defines it only with _GNU_SOURCE) */
    case 38: /* F_OFD_SETLKW */
        return 0;
    case F_GETLK:
    case 36: /* F_OFD_GETLK */
        ((struct flock *)arg)->l_type = F_UNLCK;
        return 0;
    default:
        return -EINVAL;
    }
}
