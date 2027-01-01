/*
 * Secure random numbers (docs/spec.md Q-8): the source for getrandom, lwIP's LWIP_RAND, and AT_RANDOM in the
 * auxiliary vector
 *
 * A ChaCha20-based random number generator (CSPRNG). At boot the key is made by XORing values from a CPU instruction
 * (RDSEED, or RDRAND if unavailable) and virtio-rng (the rng PD; host entropy). Boot proceeds if either one is available.
 *   - Output: the ChaCha20 keystream. On every call, the first half of the first block becomes the next key (fast key
 *     erasure; same idea as OpenBSD's arc4random). Even if the state is stolen later, past output cannot be recovered
 *   - Reseeding: with RDRAND, 64 bits are mixed into the key on every call. With virtio-rng, 256 bits are mixed in
 *     every 60 seconds
 *   - Self-test: at boot, the ChaCha20 block function is checked against the RFC 8439 test vector (section 2.3.2)
 *
 * Without an entropy source, boot stops (crt.c). Only with AKATSUKI_INSECURE_RANDOM=1 does it continue, seeded from the TSC
 * (for testing only; predictable).
 *
 * Mutual exclusion: callers call this inside a no-switch section (getrandom in vsyscall.c, lwIP). In init it runs alone.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "sys.h"

static uint32_t key[8];
static bool have_rdrand;
static bool have_rdseed;
static bool have_virtio;
static char source[48] = "none";

/* Interval for reseeding from virtio-rng */
#define RESEED_INTERVAL_NS (60LL * 1000000000LL)
static int64_t last_reseed_ns;

/* Receives 32 bytes from virtio-rng and XORs them into the key (or seed). Returns the number of bytes received */
static size_t mix_virtio(uint32_t dst[8])
{
    uint32_t w[8] = { 0 };
    size_t n = akatsuki_rng_read(w, sizeof(w));
    for (int i = 0; i < 8; i++) {
        dst[i] ^= w[i];
    }
    volatile uint32_t *v = w;
    for (int i = 0; i < 8; i++) {
        v[i] = 0;
    }
    return n;
}

/* ---- CPU instructions ---- */

static void cpuid(uint32_t leaf, uint32_t subleaf, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d)
{
    __asm__ __volatile__("cpuid" : "=a"(*a), "=b"(*b), "=c"(*c), "=d"(*d) : "a"(leaf), "c"(subleaf));
}

static void detect(void)
{
    uint32_t max, a, b, c, d;
    cpuid(0, 0, &max, &b, &c, &d);
    cpuid(1, 0, &a, &b, &c, &d);
    have_rdrand = (c >> 30) & 1;
    if (max >= 7) {
        cpuid(7, 0, &a, &b, &c, &d);
        have_rdseed = (b >> 18) & 1;
    }
}

/* These can fail (CF = 0), so retry a fixed number of times */
static bool rdseed64(uint64_t *v)
{
    for (int i = 0; i < 1000; i++) {
        unsigned char ok;
        __asm__ __volatile__("rdseed %0; setc %1" : "=r"(*v), "=qm"(ok)::"cc");
        if (ok) {
            return true;
        }
        __asm__ __volatile__("pause");
    }
    return false;
}

static bool rdrand64(uint64_t *v)
{
    for (int i = 0; i < 10; i++) {
        unsigned char ok;
        __asm__ __volatile__("rdrand %0; setc %1" : "=r"(*v), "=qm"(ok)::"cc");
        if (ok) {
            return true;
        }
    }
    return false;
}

static uint64_t rdtsc(void)
{
    uint32_t lo, hi;
    __asm__ __volatile__("rdtsc" : "=a"(lo), "=d"(hi));
    return ((uint64_t)hi << 32) | lo;
}

/* ---- ChaCha20 (RFC 8439) ---- */

#define ROTL(x, n) (((x) << (n)) | ((x) >> (32 - (n))))
#define QR(a, b, c, d)                                                                                                 \
    do {                                                                                                               \
        a += b;                                                                                                        \
        d ^= a;                                                                                                        \
        d = ROTL(d, 16);                                                                                               \
        c += d;                                                                                                        \
        b ^= c;                                                                                                        \
        b = ROTL(b, 12);                                                                                               \
        a += b;                                                                                                        \
        d ^= a;                                                                                                        \
        d = ROTL(d, 8);                                                                                                \
        c += d;                                                                                                        \
        b ^= c;                                                                                                        \
        b = ROTL(b, 7);                                                                                                \
    } while (0)

static void chacha20_block(const uint32_t in[16], uint32_t out[16])
{
    uint32_t x[16];
    for (int i = 0; i < 16; i++) {
        x[i] = in[i];
    }
    for (int i = 0; i < 10; i++) {
        QR(x[0], x[4], x[8], x[12]);
        QR(x[1], x[5], x[9], x[13]);
        QR(x[2], x[6], x[10], x[14]);
        QR(x[3], x[7], x[11], x[15]);
        QR(x[0], x[5], x[10], x[15]);
        QR(x[1], x[6], x[11], x[12]);
        QR(x[2], x[7], x[8], x[13]);
        QR(x[3], x[4], x[9], x[14]);
    }
    for (int i = 0; i < 16; i++) {
        out[i] = x[i] + in[i];
    }
}

static void init_state(uint32_t st[16], const uint32_t k[8], uint64_t counter)
{
    st[0] = 0x61707865;
    st[1] = 0x3320646e;
    st[2] = 0x79622d32;
    st[3] = 0x6b206574;
    for (int i = 0; i < 8; i++) {
        st[4 + i] = k[i];
    }
    st[12] = (uint32_t)counter;
    st[13] = (uint32_t)(counter >> 32);
    st[14] = 0;
    st[15] = 0;
}

/* Test vector from RFC 8439 section 2.3.2 */
static bool self_test(void)
{
    static const uint32_t in[16] = {
        0x61707865, 0x3320646e, 0x79622d32, 0x6b206574, 0x03020100, 0x07060504, 0x0b0a0908, 0x0f0e0d0c,
        0x13121110, 0x17161514, 0x1b1a1918, 0x1f1e1d1c, 0x00000001, 0x09000000, 0x4a000000, 0x00000000,
    };
    static const uint32_t expected[16] = {
        0xe4e7f110, 0x15593bd1, 0x1fdd0f50, 0xc47120a3, 0xc7f4d1c7, 0x0368c033, 0x9aaa2204, 0x4e6cd4c3,
        0x466482d2, 0x09aa9f07, 0x05d7c214, 0xa2028bd9, 0xd19c12b5, 0xb94e16de, 0xe883d0cb, 0x4e3c50a2,
    };
    uint32_t out[16];
    chacha20_block(in, out);
    for (int i = 0; i < 16; i++) {
        if (out[i] != expected[i]) {
            akatsuki_log_num("akatsuki: random: ChaCha20 self-test failed at word ", i);
            akatsuki_log_num("akatsuki: random:   got (hex as decimal) ", (long)out[i]);
            return false;
        }
    }
    return true;
}

/* ---- Generation ---- */

void akatsuki_random_bytes(void *buf, size_t len)
{
    uint8_t *p = buf;
    uint32_t st[16], blk[16], next_key[8];
    uint64_t counter = 0;

    /* Reseed (with virtio-rng, every RESEED_INTERVAL_NS; also when the clock goes backwards) */
    if (have_virtio) {
        int64_t now = akatsuki_realtime_ns();
        if (now - last_reseed_ns >= RESEED_INTERVAL_NS || now < last_reseed_ns) {
            last_reseed_ns = now;
            if (mix_virtio(key) == 0) {
                have_virtio = false; /* the rng PD can no longer use the device */
            }
        }
    }
    /* Reseed (with RDRAND, every time) */
    uint64_t r;
    if (have_rdrand && rdrand64(&r)) {
        key[0] ^= (uint32_t)r;
        key[1] ^= (uint32_t)(r >> 32);
    }

    /* First block: the first half becomes the next key, the second half is output */
    init_state(st, key, counter++);
    chacha20_block(st, blk);
    memcpy(next_key, blk, sizeof(next_key));
    size_t n = len < 32 ? len : 32;
    memcpy(p, (uint8_t *)blk + 32, n);
    p += n;
    len -= n;

    while (len > 0) {
        init_state(st, key, counter++);
        chacha20_block(st, blk);
        n = len < 64 ? len : 64;
        memcpy(p, blk, n);
        p += n;
        len -= n;
    }

    memcpy(key, next_key, sizeof(key));
    /* Erase the used keystream (written via volatile so the optimizer does not remove it) */
    volatile uint32_t *v = blk;
    for (int i = 0; i < 16; i++) {
        v[i] = 0;
    }
    volatile uint32_t *vk = next_key;
    for (int i = 0; i < 8; i++) {
        vk[i] = 0;
    }
}

uint32_t akatsuki_random_u32(void)
{
    uint32_t v;
    akatsuki_random_bytes(&v, sizeof(v));
    return v;
}

const char *akatsuki_random_source(void)
{
    return source;
}

static void set_source(const char *a, const char *b)
{
    size_t n = 0;
    for (const char *p = a; *p && n < sizeof(source) - 1; p++) {
        source[n++] = *p;
    }
    if (b) {
        for (const char *p = b; *p && n < sizeof(source) - 1; p++) {
            source[n++] = *p;
        }
    }
    source[n] = '\0';
}

int akatsuki_random_init(bool allow_insecure)
{
    if (!self_test()) {
        return -1;
    }
    detect();
    uint64_t seed[4] = { 0 };

    /* 1. CPU instructions */
    const char *cpu = NULL;
    bool ok = false;
    if (have_rdseed) {
        ok = true;
        for (int i = 0; i < 4 && ok; i++) {
            ok = rdseed64(&seed[i]);
        }
        cpu = "RDSEED";
    }
    if (!ok && have_rdrand) {
        /* RDSEED is missing or failed. RDRAND outputs a generator that reseeds internally, so take extra and fold it */
        ok = true;
        for (int i = 0; i < 4 && ok; i++) {
            seed[i] = 0;
            for (int j = 0; j < 16 && ok; j++) {
                uint64_t v;
                ok = rdrand64(&v);
                seed[i] ^= v;
            }
        }
        cpu = "RDRAND";
    }
    if (!ok) {
        cpu = NULL;
        for (int i = 0; i < 4; i++) {
            seed[i] = 0;
        }
    }

    /* 2. virtio-rng (the rng PD; 0 bytes if absent). XORed with the CPU value, so it is good if either one is good */
    for (int i = 0; i < 4; i++) {
        key[2 * i] = (uint32_t)seed[i];
        key[2 * i + 1] = (uint32_t)(seed[i] >> 32);
    }
    have_virtio = mix_virtio(key) == 32;
    last_reseed_ns = akatsuki_realtime_ns();

    if (cpu && have_virtio) {
        set_source(cpu, " + virtio-rng");
    } else if (cpu) {
        set_source(cpu, NULL);
    } else if (have_virtio) {
        set_source("virtio-rng", NULL);
    } else {
        if (!allow_insecure) {
            set_source("none", NULL);
            return -1;
        }
        /* For testing only (predictable) */
        for (int i = 0; i < 8; i++) {
            key[i] ^= (uint32_t)(rdtsc() * 0x9e3779b97f4a7c15ull) + (uint32_t)i;
        }
        set_source("TSC (INSECURE)", NULL);
    }
    /* Also mix in a value that differs on each boot (TSC) (not counted as entropy) */
    key[7] ^= (uint32_t)rdtsc();
    volatile uint64_t *vs = seed;
    for (int i = 0; i < 4; i++) {
        vs[i] = 0;
    }
    /* Run the generator once and replace the key, so the seed is not kept in use as the key */
    uint8_t discard[32];
    akatsuki_random_bytes(discard, sizeof(discard));
    return 0;
}
