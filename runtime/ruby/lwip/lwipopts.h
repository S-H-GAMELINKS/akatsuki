/*
 * lwIP configuration for the ruby PD
 *
 * Based on the sDDF echo server example (examples/echo_server/include/lwip/lwipopts.h).
 * lwIP is called inside the ruby PD only from inside a no-switch section (keeping its single-thread assumption).
 */
#pragma once

#include <stdlib.h>
#include <stdbool.h>
#include <stdint.h>
#include <sddf/network/constants.h>

/* Must match net.c */
/* Maximum number of sockets (limits.sockets in akatsuki.yaml; MAX_SOCKETS in runtime.mk) */
#include "akatsuki_config.h"

/* No OS threads (raw API only). Timers are driven by net.c */
#define NO_SYS                          1
#define LWIP_TIMERS                     1
#define LWIP_NETCONN                    0
#define LWIP_SOCKET                     0
#define SYS_LIGHTWEIGHT_PROT            0

#define LWIP_ICMP                       1
#define LWIP_DHCP                       1
/* QEMU uses an isolated network, so duplicate address detection is not needed (DHCP finishes faster) */
#define LWIP_DHCP_DOES_ACD_CHECK        0
/* Used to resolve the NTP server name (DNS servers come from DHCP) */
#define LWIP_DNS                        1

/*
 * NTP (lwIP's SNTP; docs/spec.md Q-25). Started after DHCP (net.c); when an answer arrives,
 * akatsuki_ntp_set_time in services.c sets the wall clock. After that it resyncs every hour.
 * The server can be changed with NTP_SERVER in runtime.mk
 */
#ifndef AKATSUKI_NTP_SERVER
#define AKATSUKI_NTP_SERVER             "pool.ntp.org"
#endif
#define SNTP_SERVER_DNS                 1
#define SNTP_SERVER_ADDRESS             AKATSUKI_NTP_SERVER
#define SNTP_UPDATE_DELAY               3600000
#define SNTP_STARTUP_DELAY              0 /* with LWIP_RAND the first query would be delayed by up to 5 seconds; do not delay */
/* DNS randomizes query IDs and source ports (the LWIP_DNS_SECURE default). net.c */
uint32_t akatsuki_lwip_rand(void);
#define LWIP_RAND()                     akatsuki_lwip_rand()
/*
 * Answers are awaited for 2 seconds, and without an answer the next server is queried immediately (with the default
 * pool.ntp.org, net.c also lists 1.pool.ntp.org and 2.pool.ntp.org). An NTP query is a single UDP packet, and
 * sometimes no answer comes (even from the host, 1 in 3 sometimes did not arrive). Previously it waited 5 seconds on
 * one server and retried with doubling intervals, so only 3 queries fit in the boot wait (30 seconds), and
 * consecutive losses made it start with the clock unset (2026-12-24, second boot in test)
 */
#define SNTP_RECV_TIMEOUT               2000
#define SNTP_MAX_SERVERS                3
/*
 * Number of lwIP timers (sys_timeout). The default (LWIP_NUM_SYS_TIMEOUT_INTERNAL) is determined by the enabled lwIP
 * features, but does not include applications such as SNTP. If too few, an assertion stops TCP when it registers a timer
 * ("pool MEMP_SYS_TIMEOUT is empty"; happened on the first HTTP connection once SNTP was enabled).
 * Add the SNTP one (1) plus some headroom
 */
#define MEMP_NUM_SYS_TIMEOUT            (LWIP_NUM_SYS_TIMEOUT_INTERNAL + 4)
void akatsuki_ntp_set_time(uint32_t sec, uint32_t usec);
#define SNTP_SET_SYSTEM_TIME_US(sec, us) akatsuki_ntp_set_time((uint32_t)(sec), (uint32_t)(us))
#define ETHARP_SUPPORT_STATIC_ENTRIES   1
#define LWIP_NETIF_STATUS_CALLBACK      1

/* Traffic to 127.0.0.1 and our own address (used for tests between Ruby threads).
 * With NO_SYS, net.c processes loopback packets with netif_poll_all() */
#define LWIP_NETIF_LOOPBACK             1
#define LWIP_HAVE_LOOPIF                1
#define LWIP_LOOPBACK_MAX_PBUFS         256

/* Avoid clashing with musl's htons etc. */
#define LWIP_DONT_PROVIDE_BYTEORDER_FUNCTIONS 1

#define MEM_ALIGNMENT                   8
#define MEM_SIZE                        0x400000 /* unused with MEM_USE_POOLS (the pools in lwippools.h are used) */
/* Make mem_malloc a set of fixed-size pools (lwippools.h) */
#define MEM_USE_POOLS                   1
#define MEMP_USE_CUSTOM_POOLS           1
#define MEM_USE_POOLS_TRY_BIGGER_POOL   1

/* The sDDF virtualiser and driver check them, so no checks on receive */
#define CHECKSUM_CHECK_IP               0
#define CHECKSUM_CHECK_UDP              0
#define CHECKSUM_CHECK_TCP              0
#define CHECKSUM_CHECK_ICMP             0
#define CHECKSUM_CHECK_ICMP6            0
#define CHECKSUM_GEN_IP                 1
#define CHECKSUM_GEN_UDP                1
#define CHECKSUM_GEN_TCP                1
#define CHECKSUM_GEN_ICMP               1
#define CHECKSUM_GEN_ICMP6              1
/* Switch checksums per interface (netif). Not generated on the loopback interface (lo0) (lwip_init_glue.c) */
#define LWIP_CHECKSUM_CTRL_PER_NETIF    1

/*
 * MSS (2026-12-24). TCP_MSS becomes the upper limit of the actual MSS given the interface (netif) MTU, and lwIP
 * lowers it per interface (TCP_CALCULATE_EFF_SEND_MSS; same for the MSS announced in SYN). On Ethernet (the sDDF
 * interface, MTU 1500) it is 1460; on the loopback interface (no MTU limit) it is TCP_MSS. Linux's loopback MTU is
 * 64KB too. Previously it was 1460, and a 64KB loopback response was split into 44 segments (each with allocation,
 * copy, headers and ACK) (tcp_roundtrip_64KB in bench/micro)
 */
#define AKATSUKI_ETH_MSS                1460
#define TCP_MSS                         16000 /* lwIP assertion: at most 16382, and 65535 - 4 * TCP_MSS >= TCP_SNDLOWAT */
/* Window and send buffer are 64,240 bytes (just under 65,535, the limit without window scaling; 16 * 1460 until
 * 2026-12-24) */
#define TCP_WND                         64240
#define TCP_SND_BUF                     64240
/* The number of queued send segments is counted in Ethernet MSS (the automatic value divides by TCP_MSS and is too small) */
#define TCP_SND_QUEUELEN                256
/* Do not allocate large segments for small writes (default is TCP_MSS) */
#define TCP_OVERSIZE                    AKATSUKI_ETH_MSS
#define TCP_SNDLOWAT                    AKATSUKI_ETH_MSS
/* Receive buffer (pool) size is based on the Ethernet MSS (default is based on TCP_MSS) */
#define PBUF_POOL_BUFSIZE               LWIP_MEM_ALIGN_SIZE(AKATSUKI_ETH_MSS + PBUF_IP_HLEN + PBUF_TRANSPORT_HLEN + \
                                                            PBUF_LINK_ENCAPSULATION_HLEN + PBUF_LINK_HLEN)
#define TCP_QUEUE_OOSEQ                 1
#define LWIP_TCP_TIMESTAMPS             1

#define MEMP_NUM_TCP_PCB                AKATSUKI_MAX_SOCKETS
#define MEMP_NUM_TCP_PCB_LISTEN         8
/* UDP sockets (name resolution etc.; net.c). lwIP itself also uses one each for DHCP, DNS and SNTP */
#define MEMP_NUM_UDP_PCB                (AKATSUKI_MAX_SOCKETS + 4)
#define MEMP_NUM_PBUF                   256
#define MEMP_NUM_TCP_SEG                512 /* at least TCP_SND_QUEUELEN (4 * TCP_SND_BUF / MSS = 176) */
#define PBUF_POOL_SIZE                  256

#define LWIP_STATS                      0

/* Required by lib_sddf_lwip */
#define LWIP_PBUF_CUSTOM_DATA \
    struct pbuf *next_chain;
#define LWIP_PBUF_CUSTOM_DATA_INIT(p) \
    (p)->next_chain = NULL;

#define LWIP_DEBUG
