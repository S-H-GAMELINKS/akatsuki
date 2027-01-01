/*
 * Networking: the sDDF net client, lwIP, and POSIX sockets
 *
 * The ruby PD is an sDDF net client and runs lwIP (lib_sddf_lwip) inside the PD.
 * POSIX socket system calls are mapped to lwIP's TCP and UDP raw APIs (UDP is for name resolution: musl's
 * getaddrinfo queries the DNS servers in /etc/resolv.conf over UDP; fs.c generates /etc/resolv.conf with net_resolv_conf()).
 *
 * lwIP assumes single-threaded use, so all lwIP calls are made inside a no-switch section.
 * lwIP processing (receive, timers, loopback) is driven by net_poll(), which is called from two places:
 *   - idle: after waking on a notification when no other thread can run
 *   - the trampoline: on every thread switch (so communication does not stop even if a thread keeps using the CPU)
 * lwIP callbacks (accept, receive, send completion, error) wake threads waiting for I/O.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <os/sddf.h>
#include <sddf/network/config.h>
#include <sddf/network/lib_sddf_lwip.h>
#include <sddf/network/queue.h>
#include "lwip/ip_addr.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/tcp.h"
#include "lwip/udp.h"
#include "lwip/dns.h"
#include "lwip/apps/sntp.h"
#include "sys.h"
#include "sched_api.h"
#include "net_trace.h"

/* Timestamps along the network path (for measurement; include/net_trace.h, setvar_vaddr in meta.py) */
uintptr_t net_trace_vaddr;

/* There are sockets with ACKs not yet sent (net_recv, net_flush_acks) */
static bool ack_pending_any;
/* How long ACKs to external peers are delayed, and the earliest deadline among delayed ones (net_flush_acks) */
#define ACK_DELAY_NS (10ULL * 1000 * 1000)
static uint64_t ack_delay_ns = ACK_DELAY_NS; /* changeable with AKATSUKI_ACK_DELAY_US (for measurement; net_set_ack_delay_us) */
static uint64_t ack_deadline_ns;
static void flush_acks(bool now_all);

#define LWIP_TICK_NS (100ULL * 1000 * 1000) /* interval for running lwIP's timers */
#define BACKLOG_MAX 16

__attribute__((__section__(".net_client_config"))) net_client_config_t net_config;
__attribute__((__section__(".lib_sddf_lwip_config"))) lib_sddf_lwip_config_t lib_sddf_lwip_config;
/* The timer configuration lives in services.c. If timer_client_config_t appeared in this file's debug info,
 * acacia would find two types with the same name and stop, so only a pointer is handled without the type,
 * and sddf_lwip_init is called from a separate file (lwip_init_glue.c, without debug info) */
void *services_timer_config(void);
void akatsuki_lwip_init(void *lwip_config, void *net_config, void *timer_config, net_queue_handle_t rx,
                        net_queue_handle_t tx, sddf_lwip_netif_status_callback_fn netif_callback);

static net_queue_handle_t net_rx_handle;
static net_queue_handle_t net_tx_handle;
static bool net_ready;
static uint64_t next_tick_ns;

/* ---- Sockets ---- */

/* A datagram received over UDP and not yet read */
#define UDP_QUEUE_MAX 16
struct dgram {
    struct pbuf *p;
    ip_addr_t addr;
    u16_t port;
};

/* Where netlink (NETLINK_ROUTE) responses are stored. Large enough for the responses to getifaddrs' two queries
 * (links and addresses) */
#define NL_BUF_SIZE 1024

struct sock {
    bool used;
    int refs;             /* number of file descriptors pointing to this socket (dup; used by trilogy) */
    bool udp;             /* SOCK_DGRAM (uses upcb). Otherwise TCP (uses pcb) */
    bool netlink;         /* AF_NETLINK (only for getifaddrs; net_netlink_*) */
    uint8_t *nlbuf;       /* response to the query sent (not yet read) */
    size_t nllen;
    bool listening;
    bool connecting;
    bool connected;
    bool rx_eof;          /* the peer closed its sending side */
    bool ack_pending;     /* fully read, but the ACK has not been sent yet (net_flush_acks) */
    uint64_t ack_since;   /* time ack_pending was set */
    bool corked;          /* TCP_CORK (like Linux, buffer without sending until cleared; Puma uses it for responses; net_send) */
    bool sendmsg_cork;    /* in the middle of sendmsg (send several buffers at once; net_sendmsg) */
    int err;              /* pending error (errno) */
    struct tcp_pcb *pcb;
    struct pbuf *rx;      /* received data not yet read */
    int backlog[BACKLOG_MAX]; /* accepted connections (sock numbers) */
    int nbacklog;
    struct udp_pcb *upcb;
    struct dgram q[UDP_QUEUE_MAX];
    int qhead, qlen;
};

static struct sock socks[AKATSUKI_MAX_SOCKETS];

static int sock_alloc(void)
{
    for (int i = 0; i < AKATSUKI_MAX_SOCKETS; i++) {
        if (!socks[i].used) {
            memset(&socks[i], 0, sizeof(socks[i]));
            socks[i].used = true;
            socks[i].refs = 1;
            return i;
        }
    }
    return -1;
}

static int err_to_errno(err_t e)
{
    switch (e) {
    case ERR_OK: return 0;
    case ERR_MEM: return ENOMEM;
    case ERR_BUF: return ENOBUFS;
    case ERR_TIMEOUT: return ETIMEDOUT;
    case ERR_RTE: return EHOSTUNREACH;
    case ERR_INPROGRESS: return EINPROGRESS;
    case ERR_VAL: return EINVAL;
    case ERR_WOULDBLOCK: return EWOULDBLOCK;
    case ERR_USE: return EADDRINUSE;
    case ERR_ALREADY: return EALREADY;
    case ERR_ISCONN: return EISCONN;
    case ERR_CONN: return ENOTCONN;
    case ERR_ABRT: return ECONNABORTED;
    case ERR_RST: return ECONNRESET;
    case ERR_CLSD: return ENOTCONN;
    case ERR_ARG: return EINVAL;
    default: return EIO;
    }
}

/* ---- lwIP callbacks (called inside a no-switch section) ---- */

static err_t on_recv(void *arg, struct tcp_pcb *pcb, struct pbuf *p, err_t err)
{
    struct sock *s = arg;
    if (!s) {
        if (p) {
            pbuf_free(p);
        }
        return ERR_OK;
    }
    if (p == NULL) {
        s->rx_eof = true;
    } else if (s->rx) {
        pbuf_cat(s->rx, p);
    } else {
        s->rx = p;
    }
    sched_wake_io_locked();
    return ERR_OK;
}

/* A UDP datagram was received. Queue it until read (drop on overflow; it is UDP, so loss is acceptable) */
static void on_udp_recv(void *arg, struct udp_pcb *pcb, struct pbuf *p, const ip_addr_t *addr, u16_t port)
{
    (void)pcb;
    struct sock *s = arg;
    if (!s || s->qlen >= UDP_QUEUE_MAX) {
        pbuf_free(p);
        return;
    }
    struct dgram *d = &s->q[(s->qhead + s->qlen) % UDP_QUEUE_MAX];
    d->p = p;
    ip_addr_copy(d->addr, *addr);
    d->port = port;
    s->qlen++;
    sched_wake_io_locked();
}

static err_t on_sent(void *arg, struct tcp_pcb *pcb, u16_t len)
{
    sched_wake_io_locked();
    return ERR_OK;
}

/* Called after lwIP has freed the pcb on an error */
static void on_err(void *arg, err_t err)
{
    struct sock *s = arg;
    if (s) {
        s->pcb = NULL;
        s->err = err_to_errno(err);
        s->rx_eof = true;
        s->connecting = false;
    }
    sched_wake_io_locked();
}

static void attach(struct sock *s, struct tcp_pcb *pcb)
{
    s->pcb = pcb;
    tcp_arg(pcb, s);
    tcp_recv(pcb, on_recv);
    tcp_sent(pcb, on_sent);
    tcp_err(pcb, on_err);
}

static err_t on_accept(void *arg, struct tcp_pcb *newpcb, err_t err)
{
    struct sock *l = arg;
    if (err != ERR_OK || newpcb == NULL) {
        return ERR_VAL;
    }
    int idx = l->nbacklog < BACKLOG_MAX ? sock_alloc() : -1;
    if (idx < 0) {
        tcp_abort(newpcb);
        return ERR_ABRT;
    }
    struct sock *s = &socks[idx];
    attach(s, newpcb);
    s->connected = true;
    l->backlog[l->nbacklog++] = idx;
    sched_wake_io_locked();
    return ERR_OK;
}

static err_t on_connected(void *arg, struct tcp_pcb *pcb, err_t err)
{
    struct sock *s = arg;
    if (s) {
        s->connecting = false;
        s->connected = err == ERR_OK;
        if (err != ERR_OK) {
            s->err = err_to_errno(err);
        }
    }
    sched_wake_io_locked();
    return ERR_OK;
}

/*
 * lwIP's random numbers (DNS query IDs, source ports, TCP initial sequence numbers). If predictable, they can be used to
 * spoof DNS responses or hijack TCP, so the same generator as getrandom is used (random.c; lwIP runs inside a
 * no-switch section)
 */
uint32_t akatsuki_lwip_rand(void)
{
    return akatsuki_random_u32();
}

/* ---- Initialization and driving processing ---- */

static volatile bool network_up;

bool akatsuki_network_up(void)
{
    return network_up;
}

static void on_netif_status(char *ip_addr)
{
    network_up = true;
    akatsuki_log("akatsuki: DHCP finished, IP address is ");
    akatsuki_log(ip_addr);
    akatsuki_log("\n");

    /* Set the wall clock via NTP (the server is SNTP_SERVER_ADDRESS in lwipopts.h; the DNS servers come
     * from DHCP). The answer reaches akatsuki_ntp_set_time within lwIP processing */
    static bool sntp_started;
    if (!sntp_started) {
        sntp_started = true;
        sntp_setoperatingmode(SNTP_OPMODE_POLL);
        /* With the default (pool.ntp.org), list servers to ask when there is no answer (SNTP_RECV_TIMEOUT in lwipopts.h) */
        if (strcmp(AKATSUKI_NTP_SERVER, "pool.ntp.org") == 0) {
            sntp_setservername(1, "1.pool.ntp.org");
            sntp_setservername(2, "2.pool.ntp.org");
        }
        sntp_init();
        akatsuki_log("akatsuki: ntp: asking " AKATSUKI_NTP_SERVER "\n");
    }
}

/*
 * lib_sddf_lwip sends some transmit notifications with Microkit's deferred notification (microkit_deferred_notify).
 * Deferred notifications are sent the next time libmicrokit's event loop waits, but the ruby PD never returns to the
 * event loop, so they are sent out here.
 */
static void flush_deferred_notification(void)
{
    if (microkit_have_signal) {
        microkit_have_signal = seL4_False;
        seL4_NBSend(microkit_signal_cap, microkit_signal_msg);
    }
}

void net_init(void)
{
    if (!net_config_check_magic(&net_config)) {
        akatsuki_log("akatsuki: net config is missing (run meta.py and objcopy)\n");
        return;
    }
    net_queue_init(&net_rx_handle, net_config.rx.free_queue.vaddr, net_config.rx.active_queue.vaddr,
                   net_config.rx.num_buffers);
    net_queue_init(&net_tx_handle, net_config.tx.free_queue.vaddr, net_config.tx.active_queue.vaddr,
                   net_config.tx.num_buffers);
    net_buffers_init(&net_tx_handle, 0);
    sched_critical_enter();
    akatsuki_lwip_init(&lib_sddf_lwip_config, &net_config, services_timer_config(), net_rx_handle, net_tx_handle,
                       on_netif_status);
    sddf_lwip_maybe_notify();
    flush_deferred_notification();
    next_tick_ns = clock_now_ns() + LWIP_TICK_NS;
    net_ready = true;
    /* net_poll discards receive notifications that arrive before we are ready (while net_ready is false), so take
     * what is in the queue here (see the comment on net_poll) */
    sddf_lwip_process_rx();
    sddf_lwip_maybe_notify();
    flush_deferred_notification();
    sched_critical_exit();
}

uint64_t net_next_deadline(void)
{
    if (!net_ready) {
        return 0;
    }
    /* Deadline of delayed ACKs (net_flush_acks) */
    if (ack_pending_any && ack_deadline_ns && ack_deadline_ns < next_tick_ns) {
        return ack_deadline_ns;
    }
    return next_tick_ns;
}

/*
 * Call inside a no-switch section. badges are the received notifications (one bit per channel).
 * Notifications that arrive before we are ready are discarded (net_init checks the queue at the end of setup). An
 * sDDF notification comes only once, when the receiver asked for it, so missing even one stops reception from then on
 * (2026-12-24: with a larger driver budget, the first packet arrived in the middle of setup and DHCP never finished).
 * Even without a notification, anything in the queue is received
 */
void net_poll(uint64_t badges)
{
    if (!net_ready) {
        return;
    }
    if ((badges & (1ULL << net_config.rx.id)) || !net_queue_empty_active(&net_rx_handle)) {
        sddf_lwip_process_rx();
    }
    uint64_t now = clock_now_ns();
    if (now >= next_tick_ns) {
        sddf_lwip_process_timeout();
        next_tick_ns = now + LWIP_TICK_NS;
        /* Also send what was buffered on sockets that never cleared TCP_CORK (corresponds to Linux's 200ms deadline;
         * net_setsockopt) */
        for (int i = 0; i < AKATSUKI_MAX_SOCKETS; i++) {
            struct sock *t = &socks[i];
            if (t->used && t->corked && t->pcb && t->pcb->unsent) {
                tcp_output(t->pcb);
            }
        }
    }
    netif_poll_all(); /* loopback packets */
    if (ack_delay_ns) {
        flush_acks(false); /* ACKs whose deadline has come (even while threads keep running) */
    }
    sddf_lwip_maybe_notify();
    flush_deferred_notification();
}

/* Call after socket operations (advances sending and processes loopback) */
static void kick(void)
{
    netif_poll_all();
    sddf_lwip_maybe_notify();
    flush_deferred_notification();
}

/* ---- Socket operations ---- */

static struct sock *get_sock(int fd, int *nonblock)
{
    struct fd_entry *e = fd_get(fd);
    if (!e || e->kind != FD_SOCKET) {
        return NULL;
    }
    if (nonblock) {
        *nonblock = e->nonblock;
    }
    return &socks[e->sock];
}

static int new_socket_fd(int idx, int flags)
{
    int fd = fd_alloc(FD_SOCKET);
    if (fd < 0) {
        return fd;
    }
    fd_table[fd].sock = idx;
    fd_table[fd].nonblock = (flags & SOCK_NONBLOCK) != 0;
    fd_table[fd].cloexec = (flags & SOCK_CLOEXEC) != 0;
    return fd;
}

static void fill_addr(struct sockaddr *addr, socklen_t *len, const ip_addr_t *ip, u16_t port)
{
    if (!addr || !len) {
        return;
    }
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    sin.sin_addr.s_addr = ip ? ip_2_ip4(ip)->addr : 0;
    socklen_t n = *len < sizeof(sin) ? *len : sizeof(sin);
    memcpy(addr, &sin, n);
    *len = sizeof(sin);
}

static int parse_addr(const struct sockaddr *addr, socklen_t len, ip_addr_t *ip, u16_t *port)
{
    if (!addr || len < sizeof(struct sockaddr_in) || addr->sa_family != AF_INET) {
        return -EAFNOSUPPORT;
    }
    const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
    ip_addr_set_ip4_u32(ip, sin->sin_addr.s_addr);
    *port = ntohs(sin->sin_port);
    return 0;
}

/* ---- netlink (NETLINK_ROUTE; for getifaddrs) ----
 *
 * musl's getifaddrs (used by Ruby's Socket.ip_address_list and Resolv) asks the kernel over a netlink socket for
 * the link list (RTM_GETLINK) and the address list (RTM_GETADDR). The Ruby PD has no netlink, so
 * only those two queries are answered, with lo (127.0.0.1/8) and eth0 (the address obtained via DHCP).
 * musl does not have the kernel headers (linux/netlink.h, linux/rtnetlink.h), so the structs and constants are defined here.
 */
#define AF_NETLINK_ 16
#define NLMSG_DONE_ 3
#define NLM_F_MULTI_ 2
#define RTM_NEWLINK_ 16
#define RTM_GETLINK_ 18
#define RTM_NEWADDR_ 20
#define RTM_GETADDR_ 22
#define IFLA_ADDRESS_ 1
#define IFLA_IFNAME_ 3
#define IFA_ADDRESS_ 1
#define IFA_LOCAL_ 2
#define IFA_LABEL_ 3
#define IFA_BROADCAST_ 4
#define IFF_UP_ 0x1
#define IFF_BROADCAST_ 0x2
#define IFF_LOOPBACK_ 0x8
#define IFF_RUNNING_ 0x40
#define IFF_MULTICAST_ 0x1000
#define ARPHRD_ETHER_ 1
#define ARPHRD_LOOPBACK_ 772

struct nlmsghdr_ {
    uint32_t len;
    uint16_t type;
    uint16_t flags;
    uint32_t seq;
    uint32_t pid;
};
struct ifinfomsg_ {
    uint8_t family, pad;
    uint16_t type;
    int32_t index;
    uint32_t flags, change;
};
struct ifaddrmsg_ {
    uint8_t family, prefixlen, flags, scope;
    uint32_t index;
};
struct rtattr_ {
    uint16_t len, type;
};

#define NL_ALIGN(n) (((n) + 3u) & ~3u)

/* Builds a response */
struct nlbuild {
    uint8_t *buf;
    size_t len, cap;
    struct nlmsghdr_ *msg; /* message being built */
};

static void *nl_put(struct nlbuild *b, size_t n)
{
    size_t need = NL_ALIGN(n);
    if (b->len + need > b->cap) {
        return NULL;
    }
    void *p = b->buf + b->len;
    memset(p, 0, need);
    b->len += need;
    if (b->msg) {
        b->msg->len = (uint32_t)((b->buf + b->len) - (uint8_t *)b->msg);
    }
    return p;
}

static void nl_begin(struct nlbuild *b, uint16_t type, uint32_t seq)
{
    b->msg = NULL;
    struct nlmsghdr_ *h = nl_put(b, sizeof(*h));
    if (!h) {
        return;
    }
    h->type = type;
    h->flags = NLM_F_MULTI_;
    h->seq = seq;
    h->len = sizeof(*h);
    b->msg = h;
}

static void nl_attr(struct nlbuild *b, uint16_t type, const void *data, size_t n)
{
    struct rtattr_ *a = nl_put(b, sizeof(*a) + n);
    if (!a) {
        return;
    }
    a->len = (uint16_t)(sizeof(*a) + n);
    a->type = type;
    memcpy(a + 1, data, n);
}

static void nl_link(struct nlbuild *b, uint32_t seq, int index, uint16_t type, uint32_t flags, const char *name,
                    const uint8_t *hw, size_t hwlen)
{
    nl_begin(b, RTM_NEWLINK_, seq);
    struct ifinfomsg_ *ifi = nl_put(b, sizeof(*ifi));
    if (!ifi) {
        return;
    }
    ifi->type = type;
    ifi->index = index;
    ifi->flags = flags;
    nl_attr(b, IFLA_IFNAME_, name, strlen(name) + 1);
    if (hwlen) {
        nl_attr(b, IFLA_ADDRESS_, hw, hwlen);
    }
}

static void nl_addr(struct nlbuild *b, uint32_t seq, int index, uint32_t addr, uint8_t prefix, const char *label)
{
    nl_begin(b, RTM_NEWADDR_, seq);
    struct ifaddrmsg_ *ifa = nl_put(b, sizeof(*ifa));
    if (!ifa) {
        return;
    }
    ifa->family = AF_INET;
    ifa->prefixlen = prefix;
    ifa->index = (uint32_t)index;
    nl_attr(b, IFA_ADDRESS_, &addr, 4);
    nl_attr(b, IFA_LOCAL_, &addr, 4);
    if (index != 1) {
        uint32_t mask = prefix ? htonl(~((1u << (32 - prefix)) - 1)) : 0;
        uint32_t bcast = addr | ~mask;
        nl_attr(b, IFA_BROADCAST_, &bcast, 4);
    }
    nl_attr(b, IFA_LABEL_, label, strlen(label) + 1);
}

/* Answers a query (the payload of send) (inside a no-switch section) */
static long netlink_request(struct sock *s, const void *req, size_t len)
{
    if (len < sizeof(struct nlmsghdr_)) {
        return -EINVAL;
    }
    const struct nlmsghdr_ *h = req;
    struct nlbuild b = { s->nlbuf, 0, NL_BUF_SIZE, NULL };
    struct netif *nif = netif_default;
    if (h->type == RTM_GETLINK_) {
        nl_link(&b, h->seq, 1, ARPHRD_LOOPBACK_, IFF_UP_ | IFF_LOOPBACK_ | IFF_RUNNING_, "lo", NULL, 0);
        if (nif) {
            nl_link(&b, h->seq, 2, ARPHRD_ETHER_, IFF_UP_ | IFF_BROADCAST_ | IFF_RUNNING_ | IFF_MULTICAST_, "eth0",
                    nif->hwaddr, nif->hwaddr_len);
        }
    } else if (h->type == RTM_GETADDR_) {
        nl_addr(&b, h->seq, 1, htonl(0x7f000001u), 8, "lo");
        if (nif && !ip4_addr_isany_val(*netif_ip4_addr(nif))) {
            uint32_t mask = ntohl(ip4_addr_get_u32(netif_ip4_netmask(nif)));
            uint8_t prefix = 0;
            while (prefix < 32 && (mask & (0x80000000u >> prefix))) {
                prefix++;
            }
            nl_addr(&b, h->seq, 2, ip4_addr_get_u32(netif_ip4_addr(nif)), prefix, "eth0");
        }
    }
    /* Other queries get an empty list (only NLMSG_DONE) */
    nl_begin(&b, NLMSG_DONE_, h->seq);
    nl_put(&b, sizeof(int32_t)); /* body of NLMSG_DONE (0) */
    s->nllen = b.len;
    return (long)len;
}

static uint8_t nl_bufs[AKATSUKI_MAX_SOCKETS][NL_BUF_SIZE];

/* Functions marked "inside a no-switch section" below are called by vsyscall.c wrapped in a no-switch section */

/* Inside a no-switch section */
long net_socket(int domain, int type, int protocol)
{
    if (domain == AF_NETLINK_) {
        if (protocol != 0) { /* NETLINK_ROUTE only */
            return -EPROTONOSUPPORT;
        }
        int idx = sock_alloc();
        if (idx < 0) {
            return -ENFILE;
        }
        socks[idx].netlink = true;
        socks[idx].nlbuf = nl_bufs[idx];
        int fd = new_socket_fd(idx, type);
        if (fd < 0) {
            socks[idx].used = false;
        }
        return fd;
    }
    if (domain != AF_INET) {
        return -EAFNOSUPPORT;
    }
    int kind = type & 0xf;
    if (kind != SOCK_STREAM && kind != SOCK_DGRAM) {
        return -EPROTONOSUPPORT;
    }
    int idx = sock_alloc();
    if (idx < 0) {
        return -ENFILE;
    }
    if (kind == SOCK_DGRAM) {
        struct udp_pcb *upcb = udp_new_ip_type(IPADDR_TYPE_V4);
        if (!upcb) {
            socks[idx].used = false;
            return -ENOMEM;
        }
        socks[idx].udp = true;
        socks[idx].upcb = upcb;
        udp_recv(upcb, on_udp_recv, &socks[idx]);
        int fd = new_socket_fd(idx, type);
        if (fd < 0) {
            udp_remove(upcb);
            socks[idx].used = false;
        }
        return fd;
    }
    struct tcp_pcb *pcb = tcp_new();
    if (!pcb) {
        socks[idx].used = false;
        return -ENOMEM;
    }
    attach(&socks[idx], pcb);
    int fd = new_socket_fd(idx, type);
    if (fd < 0) {
        tcp_abort(pcb);
        socks[idx].used = false;
    }
    return fd;
}

/* Inside a no-switch section */
long net_bind(int fd, const struct sockaddr *addr, socklen_t len)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    if (s->netlink) {
        return 0; /* bind on netlink (choosing our own port id) is just accepted */
    }
    ip_addr_t ip;
    u16_t port;
    int r = parse_addr(addr, len, &ip, &port);
    if (r) {
        return r;
    }
    if (s->udp) {
        return -err_to_errno(udp_bind(s->upcb, &ip, port));
    }
    if (!s->pcb) {
        return -EINVAL;
    }
    return -err_to_errno(tcp_bind(s->pcb, &ip, port));
}

/* Inside a no-switch section */
long net_listen(int fd, int backlog)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    if (s->listening) {
        return 0;
    }
    if (!s->pcb) {
        return -EINVAL;
    }
    if (backlog <= 0 || backlog > BACKLOG_MAX) {
        backlog = BACKLOG_MAX;
    }
    struct tcp_pcb *lpcb = tcp_listen_with_backlog(s->pcb, backlog);
    if (!lpcb) {
        return -ENOMEM;
    }
    s->pcb = lpcb;
    s->listening = true;
    tcp_arg(lpcb, s);
    tcp_accept(lpcb, on_accept);
    return 0;
}

/* May block */
long net_accept(int fd, struct sockaddr *addr, socklen_t *len, int flags)
{
    for (;;) {
        int nonblock;
        sched_critical_enter();
        struct sock *s = get_sock(fd, &nonblock);
        if (!s || !s->listening) {
            sched_critical_exit();
            return s ? -EINVAL : -ENOTSOCK;
        }
        if (s->nbacklog > 0) {
            int idx = s->backlog[0];
            memmove(&s->backlog[0], &s->backlog[1], (--s->nbacklog) * sizeof(int));
            int nfd = new_socket_fd(idx, flags);
            if (nfd < 0) {
                if (socks[idx].pcb) {
                    tcp_arg(socks[idx].pcb, NULL);
                    tcp_abort(socks[idx].pcb);
                }
                socks[idx].used = false;
            } else if (socks[idx].pcb) {
                fill_addr(addr, len, &socks[idx].pcb->remote_ip, socks[idx].pcb->remote_port);
            }
            sched_critical_exit();
            return nfd;
        }
        sched_critical_exit();
        if (nonblock) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

/* May block */
long net_connect(int fd, const struct sockaddr *addr, socklen_t len)
{
    ip_addr_t ip;
    u16_t port;
    int r = parse_addr(addr, len, &ip, &port);
    if (r) {
        return r;
    }
    int nonblock;
    sched_critical_enter();
    struct sock *s = get_sock(fd, &nonblock);
    if (s && s->udp) {
        /* A UDP connect only sets the default destination (completes immediately) */
        err_t e = udp_connect(s->upcb, &ip, port);
        if (e == ERR_OK) {
            s->connected = true;
        }
        sched_critical_exit();
        return -err_to_errno(e);
    }
    if (!s || !s->pcb) {
        sched_critical_exit();
        return s ? -EINVAL : -ENOTSOCK;
    }
    if (s->connected) {
        sched_critical_exit();
        return -EISCONN;
    }
    if (!s->connecting) {
        s->connecting = true;
        err_t e = tcp_connect(s->pcb, &ip, port, on_connected);
        if (e != ERR_OK) {
            s->connecting = false;
            sched_critical_exit();
            return -err_to_errno(e);
        }
        kick();
    }
    sched_critical_exit();
    for (;;) {
        sched_critical_enter();
        bool done = !s->connecting;
        int err = s->err;
        bool ok = s->connected;
        sched_critical_exit();
        if (done) {
            if (ok) {
                return 0;
            }
            s->err = 0;
            return -(err ? err : ECONNREFUSED);
        }
        if (nonblock) {
            return -EINPROGRESS;
        }
        long w = wait_event(false, 0);
        if (w < 0) {
            return w;
        }
    }
}

/* May block */
long net_recv(int fd, void *buf, size_t len, int flags)
{
    for (;;) {
        int nonblock;
        sched_critical_enter();
        struct sock *s = get_sock(fd, &nonblock);
        if (!s) {
            sched_critical_exit();
            return -ENOTSOCK;
        }
        if (s->udp || s->netlink) {
            sched_critical_exit();
            return net_recvfrom(fd, buf, len, flags, NULL, NULL);
        }
        if (s->rx) {
            size_t n = pbuf_copy_partial(s->rx, buf, len > 0xffff ? 0xffff : (u16_t)len, 0);
            if (!(flags & MSG_PEEK)) {
                s->rx = pbuf_free_header(s->rx, (u16_t)n);
                if (s->pcb) {
                    tcp_recved(s->pcb, (u16_t)n);
                    if (!s->rx) {
                        /*
                         * Once fully read, return the ACK early (2026-12-24). lwIP sends ACKs only every 2 segments
                         * or on its 250ms timer, so when only one segment arrives, the sender holds back a partial
                         * segment because of Nagle and waits up to 250ms (in tcp_roundtrip in bench/micro, some
                         * sizes had 300ms round trips). However, it is not sent immediately. If the app writes next,
                         * the ACK piggybacks on that data (fewer ACK-only packets in request/response exchanges;
                         * ext_roundtrip in bench/micro). If it waits without writing, the ACKs are sent together
                         * (for external peers, 10ms after fully reading; net_flush_acks)
                         */
                        tcp_set_flags(s->pcb, TF_ACK_NOW); /* same as lwIP's internal tcp_ack_now */
                        if (!s->ack_pending) {
                            s->ack_since = clock_now_ns_relaxed();
                        }
                        s->ack_pending = true;
                        ack_pending_any = true;
                    }
                    kick();
                }
                net_trace_put(net_trace_vaddr, NET_TRACE_RUBY, NET_TRACE_RECV, 0);
            }
            sched_critical_exit();
            return n;
        }
        if (s->rx_eof) {
            int err = s->err;
            s->err = 0;
            sched_critical_exit();
            return err && err != ENOTCONN ? -err : 0;
        }
        if (s->pcb->unsent) {
            tcp_output(s->pcb); /* unless buffered data (TCP_CORK) is sent, it would wait forever without space freeing */
            kick();
        }
        sched_critical_exit();
        if (nonblock || (flags & MSG_DONTWAIT)) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

/* May block */
long net_send(int fd, const void *buf, size_t len, int flags)
{
    if (len == 0) {
        return 0;
    }
    for (;;) {
        int nonblock;
        sched_critical_enter();
        struct sock *s = get_sock(fd, &nonblock);
        if (!s) {
            sched_critical_exit();
            return -ENOTSOCK;
        }
        if (s->udp || s->netlink) {
            sched_critical_exit();
            return net_sendto(fd, buf, len, flags, NULL, 0);
        }
        if (!s->pcb) {
            int err = s->err ? s->err : EPIPE;
            sched_critical_exit();
            return -err;
        }
        size_t room = tcp_sndbuf(s->pcb);
        if (room > 0) {
            size_t n = len < room ? len : room;
            bool corked = s->corked || s->sendmsg_cork;
            err_t e = tcp_write(s->pcb, buf, (u16_t)n, TCP_WRITE_FLAG_COPY | (corked ? TCP_WRITE_FLAG_MORE : 0));
            if (e == ERR_OK) {
                /* While TCP_CORK is set, buffer without sending (sent when cleared, when the send buffer fills, or by
                 * lwIP's timer) */
                if (!corked || n == room) {
                    tcp_output(s->pcb);
                    kick();
                }
                net_trace_put(net_trace_vaddr, NET_TRACE_RUBY, NET_TRACE_SEND, 0);
                sched_critical_exit();
                return n;
            }
            if (e != ERR_MEM) {
                sched_critical_exit();
                return -err_to_errno(e);
            }
        }
        sched_critical_exit();
        if (nonblock || (flags & MSG_DONTWAIT)) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

/* ---- UDP (and send/receive with destination or source addresses) ---- */

/* May block. For TCP it is the same as net_recv, and the source is the connection peer */
long net_recvfrom(int fd, void *buf, size_t len, int flags, struct sockaddr *from, socklen_t *fromlen)
{
    for (;;) {
        int nonblock;
        sched_critical_enter();
        struct sock *s = get_sock(fd, &nonblock);
        if (!s) {
            sched_critical_exit();
            return -ENOTSOCK;
        }
        if (s->netlink) {
            /* Return the response to the query sent in one go (EAGAIN without waiting if none; nobody waits before
             * querying) */
            long n = 0;
            if (s->nllen > 0) {
                n = (long)(len < s->nllen ? len : s->nllen);
                memcpy(buf, s->nlbuf, (size_t)n);
                if (!(flags & MSG_PEEK)) {
                    s->nllen = 0;
                }
            }
            sched_critical_exit();
            if (from && fromlen) {
                *fromlen = 0;
            }
            return n > 0 ? n : -EAGAIN;
        }
        if (!s->udp) {
            sched_critical_exit();
            long r = net_recv(fd, buf, len, flags);
            if (r >= 0 && from && fromlen) {
                sched_critical_enter();
                net_getname(fd, from, fromlen, true);
                sched_critical_exit();
            }
            return r;
        }
        if (s->qlen > 0) {
            struct dgram *d = &s->q[s->qhead];
            size_t total = d->p->tot_len;
            size_t n = len < total ? len : total;
            pbuf_copy_partial(d->p, buf, (u16_t)n, 0);
            fill_addr(from, fromlen, &d->addr, d->port);
            if (!(flags & MSG_PEEK)) {
                pbuf_free(d->p);
                d->p = NULL;
                s->qhead = (s->qhead + 1) % UDP_QUEUE_MAX;
                s->qlen--;
            }
            sched_critical_exit();
            return (flags & MSG_TRUNC) ? (long)total : (long)n; /* the rest is discarded (datagram) */
        }
        sched_critical_exit();
        if (nonblock || (flags & MSG_DONTWAIT)) {
            return -EAGAIN;
        }
        long r = wait_event(false, 0);
        if (r < 0) {
            return r;
        }
    }
}

/* Sends one datagram over UDP (inside a no-switch section). The iov contents are concatenated in order */
static long udp_send_iov(struct sock *s, const struct iovec *iov, size_t niov, const struct sockaddr *to,
                         socklen_t tolen)
{
    size_t total = 0;
    for (size_t i = 0; i < niov; i++) {
        total += iov[i].iov_len;
    }
    if (total > 65507) {
        return -EMSGSIZE;
    }
    ip_addr_t ip;
    u16_t port = 0;
    if (to) {
        int r = parse_addr(to, tolen, &ip, &port);
        if (r) {
            return r;
        }
    } else if (!s->connected) {
        return -EDESTADDRREQ;
    }
    struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, (u16_t)total, PBUF_RAM);
    if (!p) {
        return -ENOBUFS;
    }
    u16_t off = 0;
    for (size_t i = 0; i < niov; i++) {
        pbuf_take_at(p, iov[i].iov_base, (u16_t)iov[i].iov_len, off);
        off = (u16_t)(off + iov[i].iov_len);
    }
    err_t e = to ? udp_sendto(s->upcb, p, &ip, port) : udp_send(s->upcb, p);
    pbuf_free(p);
    kick();
    return e == ERR_OK ? (long)total : -err_to_errno(e);
}

/* For TCP it is the same as net_send, and the destination is ignored */
long net_sendto(int fd, const void *buf, size_t len, int flags, const struct sockaddr *to, socklen_t tolen)
{
    sched_critical_enter();
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        sched_critical_exit();
        return -ENOTSOCK;
    }
    if (s->netlink) {
        long r = netlink_request(s, buf, len);
        sched_critical_exit();
        return r;
    }
    if (!s->udp) {
        sched_critical_exit();
        return net_send(fd, buf, len, flags);
    }
    struct iovec iov = { (void *)buf, len };
    long r = udp_send_iov(s, &iov, 1, to, tolen);
    sched_critical_exit();
    return r;
}

/* May block */
long net_recvmsg(int fd, struct msghdr *m, int flags)
{
    sched_critical_enter();
    struct sock *s = get_sock(fd, NULL);
    bool udp = s && s->udp;
    sched_critical_exit();
    if (!s) {
        return -ENOTSOCK;
    }
    if (udp) {
        /* Scatter one datagram across the iov */
        char tmp[4096]; /* large enough for a DNS response (about 1232 bytes with EDNS). Anything beyond is MSG_TRUNC */
        socklen_t namelen = m->msg_namelen;
        long r = net_recvfrom(fd, tmp, sizeof(tmp), flags, (struct sockaddr *)m->msg_name, m->msg_name ? &namelen : NULL);
        if (r < 0) {
            return r;
        }
        m->msg_namelen = m->msg_name ? namelen : 0;
        m->msg_controllen = 0;
        m->msg_flags = 0;
        size_t left = (size_t)r, off = 0;
        for (size_t i = 0; i < m->msg_iovlen && left > 0; i++) {
            size_t n = left < m->msg_iov[i].iov_len ? left : m->msg_iov[i].iov_len;
            memcpy(m->msg_iov[i].iov_base, tmp + off, n);
            off += n;
            left -= n;
        }
        if (left > 0) {
            m->msg_flags |= MSG_TRUNC;
        }
        return (long)off;
    }
    long total = 0;
    for (size_t i = 0; i < m->msg_iovlen; i++) {
        long r = net_recv(fd, m->msg_iov[i].iov_base, m->msg_iov[i].iov_len, flags | (total ? MSG_DONTWAIT : 0));
        if (r < 0) {
            return total ? total : r;
        }
        total += r;
        if ((size_t)r < m->msg_iov[i].iov_len) {
            break;
        }
    }
    m->msg_controllen = 0;
    m->msg_flags = 0;
    return total;
}

/* May block */
long net_sendmsg(int fd, const struct msghdr *m, int flags)
{
    sched_critical_enter();
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        sched_critical_exit();
        return -ENOTSOCK;
    }
    if (s->udp) {
        long r = udp_send_iov(s, m->msg_iov, m->msg_iovlen, (const struct sockaddr *)m->msg_name, m->msg_namelen);
        sched_critical_exit();
        return r;
    }
    /* Send several buffers together instead of a packet per buffer (writev; sent at the end) */
    bool tcp = s->pcb != NULL;
    if (tcp) {
        s->sendmsg_cork = true;
    }
    sched_critical_exit();
    long total = 0;
    for (size_t i = 0; i < m->msg_iovlen; i++) {
        long r = net_send(fd, m->msg_iov[i].iov_base, m->msg_iov[i].iov_len, flags | (total ? MSG_DONTWAIT : 0));
        if (r < 0) {
            total = total ? total : r;
            break;
        }
        total += r;
        if ((size_t)r < m->msg_iov[i].iov_len) {
            break;
        }
    }
    if (tcp) {
        sched_critical_enter();
        s = get_sock(fd, NULL);
        if (s) {
            s->sendmsg_cork = false;
            if (s->pcb && !s->corked) {
                tcp_output(s->pcb);
                kick();
            }
        }
        sched_critical_exit();
    }
    return total;
}

/* Builds the contents of /etc/resolv.conf (DNS servers received via DHCP) in buf and returns the length. Called when
 * fs.c opens this file (inside a no-switch section). Empty before DHCP (musl queries 127.0.0.1 and fails) */
size_t net_resolv_conf(char *buf, size_t cap)
{
    size_t n = 0;
    const char *head = "# akatsuki: generated from the DNS servers given by DHCP\n";
    for (const char *p = head; *p && n + 1 < cap; p++) {
        buf[n++] = *p;
    }
    for (u8_t i = 0; i < DNS_MAX_SERVERS; i++) {
        const ip_addr_t *ip = dns_getserver(i);
        if (!ip || ip_addr_isany(ip)) {
            continue;
        }
        char line[48];
        const char *a = ipaddr_ntoa(ip);
        size_t k = 0;
        for (const char *p = "nameserver "; *p; p++) {
            line[k++] = *p;
        }
        for (const char *p = a; *p && k < sizeof(line) - 2; p++) {
            line[k++] = *p;
        }
        line[k++] = '\n';
        for (size_t j = 0; j < k && n + 1 < cap; j++) {
            buf[n++] = line[j];
        }
    }
    buf[n] = '\0';
    return n;
}

/* Inside a no-switch section */
long net_shutdown(int fd, int how)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    if (s->udp || s->netlink) {
        return 0;
    }
    if (!s->pcb || s->listening) {
        return -ENOTCONN;
    }
    int rd = how == SHUT_RD || how == SHUT_RDWR;
    int wr = how == SHUT_WR || how == SHUT_RDWR;
    err_t e = tcp_shutdown(s->pcb, rd, wr);
    kick();
    return -err_to_errno(e);
}

static void release(struct sock *s)
{
    if (s->upcb) {
        udp_recv(s->upcb, NULL, NULL);
        udp_remove(s->upcb);
        s->upcb = NULL;
        while (s->qlen > 0) {
            pbuf_free(s->q[s->qhead].p);
            s->qhead = (s->qhead + 1) % UDP_QUEUE_MAX;
            s->qlen--;
        }
    }
    if (s->pcb) {
        tcp_arg(s->pcb, NULL);
        if (!s->listening) {
            tcp_recv(s->pcb, NULL);
            tcp_sent(s->pcb, NULL);
            tcp_err(s->pcb, NULL);
        }
        if (tcp_close(s->pcb) != ERR_OK) {
            tcp_abort(s->pcb);
        }
        s->pcb = NULL;
    }
    if (s->rx) {
        pbuf_free(s->rx);
        s->rx = NULL;
    }
    for (int i = 0; i < s->nbacklog; i++) {
        release(&socks[s->backlog[i]]);
    }
    s->nbacklog = 0;
    s->used = false;
}

/* Inside a no-switch section (from close in fdev.c) */
void net_close(int idx)
{
    if (--socks[idx].refs > 0) {
        return; /* another dup'ed file descriptor still uses it */
    }
    release(&socks[idx]);
    kick();
}

/* dup: another file descriptor points to the same socket (inside a no-switch section) */
void net_dup(int idx)
{
    socks[idx].refs++;
}

/* Inside a no-switch section */
long net_getname(int fd, struct sockaddr *addr, socklen_t *len, bool peer)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    if (s->netlink) {
        if (addr && len) {
            *len = 0;
        }
        return peer ? -ENOTCONN : 0;
    }
    if (s->udp) {
        if (peer) {
            if (!s->connected) {
                return -ENOTCONN;
            }
            fill_addr(addr, len, &s->upcb->remote_ip, s->upcb->remote_port);
        } else {
            fill_addr(addr, len, &s->upcb->local_ip, s->upcb->local_port);
        }
        return 0;
    }
    if (!s->pcb) {
        return peer ? -ENOTCONN : (fill_addr(addr, len, NULL, 0), 0);
    }
    if (peer) {
        if (!s->connected) {
            return -ENOTCONN;
        }
        fill_addr(addr, len, &s->pcb->remote_ip, s->pcb->remote_port);
    } else {
        fill_addr(addr, len, &s->pcb->local_ip, s->pcb->local_port);
    }
    return 0;
}

/* Inside a no-switch section */
long net_setsockopt(int fd, int level, int name, const void *val, socklen_t len)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    int on = (val && len >= sizeof(int)) ? *(const int *)val : 0;
    if (s->pcb && level == SOL_SOCKET && name == SO_REUSEADDR) {
        if (on) {
            ip_set_option(s->pcb, SOF_REUSEADDR);
        } else {
            ip_reset_option(s->pcb, SOF_REUSEADDR);
        }
    } else if (level == IPPROTO_TCP && name == TCP_CORK) {
        /* Linux's TCP_CORK: while set, buffer without sending; send when cleared (Puma sets it while writing a
         * response; 2026-12-24. Previously it was only accepted) */
        s->corked = on != 0;
        if (!s->corked && s->pcb && !s->listening) {
            /* When cleared, like Linux, send the rest immediately regardless of Nagle (do not hold a partial segment
             * until the previous segment's ACK; holding it meant the end of the response did not arrive while the
             * peer delayed its ACK, about 2ms with QEMU slirp) */
            if (tcp_nagle_disabled(s->pcb)) {
                tcp_output(s->pcb);
            } else {
                tcp_nagle_disable(s->pcb);
                tcp_output(s->pcb);
                tcp_nagle_enable(s->pcb);
            }
            kick();
        }
    } else if (s->pcb && level == IPPROTO_TCP && name == TCP_NODELAY && !s->listening) {
        if (on) {
            tcp_nagle_disable(s->pcb);
        } else {
            tcp_nagle_enable(s->pcb);
        }
    }
    /* Others (SO_KEEPALIVE, buffer sizes, etc.) are just accepted */
    return 0;
}

/* Inside a no-switch section */
long net_getsockopt(int fd, int level, int name, void *val, socklen_t *len)
{
    struct sock *s = get_sock(fd, NULL);
    if (!s) {
        return -ENOTSOCK;
    }
    int v = 0;
    if (level == SOL_SOCKET && name == SO_ERROR) {
        v = s->err;
        s->err = 0;
    } else if (level == SOL_SOCKET && name == SO_TYPE) {
        v = s->udp ? SOCK_DGRAM : SOCK_STREAM;
    } else if (level == SOL_SOCKET && name == SO_ACCEPTCONN) {
        v = s->listening;
    }
    if (val && len && *len >= sizeof(int)) {
        *(int *)val = v;
        *len = sizeof(int);
    }
    return 0;
}

/* Inside a no-switch section. FIONREAD (number of readable bytes) */
long net_pending_bytes(int idx)
{
    struct sock *s = &socks[idx];
    if (s->netlink) {
        return (long)s->nllen;
    }
    if (s->udp) {
        return s->qlen > 0 ? s->q[s->qhead].p->tot_len : 0; /* size of the next datagram */
    }
    return s->rx ? s->rx->tot_len : 0;
}

/* Inside a no-switch section. Whether ready for poll / epoll */
uint32_t net_events(int idx, uint32_t want)
{
    struct sock *s = &socks[idx];
    uint32_t r = 0;
    if (s->netlink) {
        r |= POLLOUT | (s->nllen > 0 ? POLLIN : 0);
    } else if (s->udp) {
        if (s->qlen > 0) {
            r |= POLLIN;
        }
        r |= POLLOUT; /* UDP can always send (lwIP sends immediately) */
    } else if (s->listening) {
        if (s->nbacklog > 0) {
            r |= POLLIN;
        }
    } else {
        if (s->rx || s->rx_eof) {
            r |= POLLIN;
        }
        if (s->pcb && s->connected && tcp_sndbuf(s->pcb) > 0) {
            r |= POLLOUT;
        }
        if (s->connecting == false && s->connected == false && s->err) {
            r |= POLLERR | POLLOUT;
        }
        if (s->rx_eof && !s->pcb) {
            r |= POLLHUP;
        }
    }
    return r & (want | POLLERR | POLLHUP);
}

/* Whether this is a loopback connection (a peer inside us; goes through lwIP's lo0) */
static bool sock_is_loopback(struct sock *s)
{
    return ip_addr_isloopback(&s->pcb->remote_ip) || ip_addr_eq(&s->pcb->remote_ip, &s->pcb->local_ip);
}

/*
 * Sends ACKs for sockets that were fully read but have not sent an ACK yet (net_recv). Called when a thread starts
 * waiting, before the whole Ruby PD waits for notifications, and on every notification handling (wait_event,
 * services_wait_notification in services.c, net_poll). If the app wrote first, the ACK already piggybacked on that
 * data, and tcp_output sends nothing. ACKs to external peers are sent ACK_DELAY_NS (10ms) after fully reading
 * (2026-12-24; initially 2ms. Changed to 10ms on 2026-12-25: a deadline set for an HTTP connection while waiting for
 * a DB response fired after the response was returned, and the timer PD's HPET and IOAPIC operations caused VM exits.
 * With 10ms, ruby PD deadline settings went from about 0.45 to about 0.09 per request). Sending immediately on every
 * wait produced ACK-only packets between reading a request and writing the response, or between reading a Redis
 * answer and writing the next command, each time running the transmit PD and driver and causing VM exits for device
 * notification (2 per request on Mastodon's /api/v1/instance). Same idea as Linux's delayed ACK (40ms), but with a
 * shorter wait. Loopback still sends immediately (so as not to stall a sender held back by Nagle;
 * tcp_roundtrip_64KB). net_next_deadline includes the deadline in the wait deadline.
 * now_all: send everything regardless of deadlines (waits before the scheduler runs, which deadlines do not wake)
 */
static void flush_acks(bool now_all)
{
    if (!ack_pending_any || !net_ready) {
        return;
    }
    sched_critical_enter();
    uint64_t now = clock_now_ns_relaxed();
    bool sent = false;
    ack_pending_any = false;
    ack_deadline_ns = 0;
    for (int i = 0; i < AKATSUKI_MAX_SOCKETS; i++) {
        struct sock *s = &socks[i];
        if (!s->ack_pending) {
            continue;
        }
        /* Sockets whose ACK already went out piggybacked on data (lwIP's tcp_output clears TF_ACK_NOW and TF_ACK_DELAY)
         * have no deadline. Otherwise, every request/response exchange would fire a timer that just wakes after the
         * deadline, and the timer PD's HPET and IOAPIC operations caused VM exits (2026-12-25, about 0.7 per request
         * on Mastodon's /api/v1/instance) */
        if (!s->used || !s->pcb || !(s->pcb->flags & (TF_ACK_NOW | TF_ACK_DELAY))) {
            s->ack_pending = false;
            continue;
        }
        uint64_t due = s->ack_since + ack_delay_ns;
        if (now_all || now >= due || sock_is_loopback(s)) {
            s->ack_pending = false;
            tcp_output(s->pcb);
            sent = true;
        } else {
            ack_pending_any = true;
            if (ack_deadline_ns == 0 || due < ack_deadline_ns) {
                ack_deadline_ns = due;
            }
        }
    }
    if (sent) {
        kick();
    }
    sched_critical_exit();
}

void net_flush_acks(void)
{
    flush_acks(false);
}

/* How long ACKs to external peers are delayed (AKATSUKI_ACK_DELAY_US; crt.c. 0 sends immediately before waiting) */
void net_set_ack_delay_us(long us)
{
    ack_delay_ns = us > 0 ? (uint64_t)us * 1000 : 0;
}

void net_flush_acks_now(void)
{
    flush_acks(true);
}

/* ---- Timestamps along the network path (for measurement; include/net_trace.h) ---- */

void net_trace_enable(void)
{
    if (net_trace_vaddr) {
        ((struct net_trace *)net_trace_vaddr)->enabled = 1;
    }
}

static const char *net_trace_name(uint32_t ev, char *buf, size_t size)
{
    static const char *const pds[] = { "ruby", "virt_tx", "driver", "virt_rx", "copy" };
    static const char *const kinds[] = { "?", "enter", "exit", "send", "wait", "wake", "recv" };
    unsigned pd = ev >> 16, kind = (ev >> 8) & 0xff, ch = ev & 0xff;
    snprintf(buf, size, "%s.%s%s%u", pd < 5 ? pds[pd] : "?", kind < 7 ? kinds[kind] : "?",
             kind == NET_TRACE_ENTRY || kind == NET_TRACE_EXIT ? "@" : "#", ch);
    return buf;
}

/*
 * Sorts all PDs' records by time, and for each pair of consecutive events (before -> after), prints the total time
 * between them and the count. If any PD's ring has wrapped around, only the time from which all PDs' records are
 * complete is used
 */
void net_trace_report(void)
{
    struct net_trace *t = (struct net_trace *)net_trace_vaddr;
    if (!t || !t->enabled) {
        return;
    }
    t->enabled = 0;
    uint64_t pos[NET_TRACE_PDS], end[NET_TRACE_PDS], lo = 0;
    for (int p = 0; p < NET_TRACE_PDS; p++) {
        end[p] = t->ring[p].count;
        pos[p] = end[p] > NET_TRACE_RING ? end[p] - NET_TRACE_RING : 0;
        if (end[p] > NET_TRACE_RING) {
            uint64_t oldest = t->ring[p].e[pos[p] & (NET_TRACE_RING - 1)].tsc;
            lo = oldest > lo ? oldest : lo;
        }
    }
    enum { PAIRS = 512 };
    static struct {
        uint32_t from, to;
        uint64_t count, cycles;
    } pairs[PAIRS];
    int npairs = 0;
    uint32_t prev_ev = 0;
    uint64_t prev_tsc = 0, total = 0, first = 0;
    for (;;) {
        int best = -1;
        uint64_t best_tsc = 0;
        for (int p = 0; p < NET_TRACE_PDS; p++) {
            if (pos[p] < end[p]) {
                uint64_t tsc = t->ring[p].e[pos[p] & (NET_TRACE_RING - 1)].tsc;
                if (best < 0 || tsc < best_tsc) {
                    best = p;
                    best_tsc = tsc;
                }
            }
        }
        if (best < 0) {
            break;
        }
        uint32_t ev = t->ring[best].e[pos[best] & (NET_TRACE_RING - 1)].ev;
        pos[best]++;
        if (best_tsc < lo) {
            continue;
        }
        if (prev_tsc) {
            uint64_t d = best_tsc - prev_tsc;
            int k = 0;
            while (k < npairs && !(pairs[k].from == prev_ev && pairs[k].to == ev)) {
                k++;
            }
            if (k == npairs && npairs < PAIRS) {
                pairs[k].from = prev_ev;
                pairs[k].to = ev;
                pairs[k].count = 0;
                pairs[k].cycles = 0;
                npairs++;
            }
            if (k < npairs) {
                pairs[k].count++;
                pairs[k].cycles += d;
            }
        } else {
            first = best_tsc;
        }
        prev_ev = ev;
        prev_tsc = best_tsc;
    }
    total = prev_tsc - first;
    char line[200], a[40], b[40];
    snprintf(line, sizeof(line), "net_trace: %d pairs, %llu us in all\n", npairs,
             (unsigned long long)(akatsuki_tsc_to_ns(total) / 1000));
    akatsuki_log(line);
    /* The top 30 by total */
    for (int n = 0; n < 30 && n < npairs; n++) {
        int m = n;
        for (int k = n + 1; k < npairs; k++) {
            if (pairs[k].cycles > pairs[m].cycles) {
                m = k;
            }
        }
        if (m != n) {
            __typeof__(pairs[0]) tmp = pairs[n];
            pairs[n] = pairs[m];
            pairs[m] = tmp;
        }
        uint64_t ns = akatsuki_tsc_to_ns(pairs[n].cycles);
        snprintf(line, sizeof(line), "net_trace: %-18s -> %-18s count=%-7llu avg_us=%-8.2f total_ms=%.1f (%.1f%%)\n",
                 net_trace_name(pairs[n].from, a, sizeof(a)), net_trace_name(pairs[n].to, b, sizeof(b)),
                 (unsigned long long)pairs[n].count, pairs[n].count ? ns / 1000.0 / pairs[n].count : 0.0,
                 ns / 1e6, total ? 100.0 * pairs[n].cycles / total : 0.0);
        akatsuki_log(line);
    }
}
