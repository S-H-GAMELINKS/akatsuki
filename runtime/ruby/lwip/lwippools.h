/*
 * Turns lwIP's mem_malloc into a set of fixed-size pools (MEM_USE_POOLS) (2026-12-24; lwipopts.h)
 *
 * lwIP's default mem_malloc searches one large region (MEM_SIZE) for the first fit. Copies of outgoing data
 * (TCP_WRITE_FLAG_COPY) and loopback copies allocate and free per TCP segment, so in a 64KB response round trip
 * mem_malloc exceeded 10% of the time (tcp_roundtrip_64KB in bench/micro). With pools it is just take and return.
 * When a pool runs out, the next larger pool is used (MEM_USE_POOLS_TRY_BIGGER_POOL)
 */
LWIP_MALLOC_MEMPOOL_START
LWIP_MALLOC_MEMPOOL(512, 256)     /* small things such as ACKs and DNS */
LWIP_MALLOC_MEMPOOL(2048, 1664)   /* one TCP segment (MSS 1460 plus headers and struct pbuf) */
LWIP_MALLOC_MEMPOOL(64, 16512)    /* one loopback TCP segment (TCP_MSS 16000 plus headers; lwipopts.h) */
LWIP_MALLOC_MEMPOOL(8, 65600)     /* large UDP sends etc. */
LWIP_MALLOC_MEMPOOL_END
