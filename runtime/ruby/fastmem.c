/*
 * memcpy, memmove, memset (Ruby PD; bench/micro)
 *
 * musl's x86_64 memcpy (src/string/x86_64/memcpy.s) copies one byte at a time (movsb) until the destination is 8-byte
 * aligned, then 8 bytes at a time with rep movsq, and the remainder one byte at a time again. rep movsq takes tens of
 * cycles to start, so copies of tens of bytes, as in Ruby strings or JSON, are slow (glibc has a fast path for small
 * copies). Here:
 *   - up to 16 bytes: read and write overlapping from the front and the back (few branches)
 *   - up to 256 bytes: read and write 32 bytes at a time, with the last 32 bytes overlapping from the back
 *   - larger: rep movsq, with the tail as the last 8 bytes (copy_large; rep movsb is slow under QEMU TCG)
 * memmove is replaced too (musl's memmove uses __memcpy_fwd from memcpy.s, so replacing only memcpy would pull in
 * memcpy.s and define memcpy twice).
 *
 * This file is compiled with -fno-builtin (runtime.mk), so the compiler does not turn loops back into memcpy calls
 */
#include <stddef.h>
#include <stdint.h>

typedef uint64_t __attribute__((may_alias, aligned(1))) u64u;
typedef uint32_t __attribute__((may_alias, aligned(1))) u32u;
typedef uint16_t __attribute__((may_alias, aligned(1))) u16u;

/* n <= 16. All reads are done before writing, so it is correct even if the regions overlap (also used by memmove) */
static inline void copy_small(unsigned char *d, const unsigned char *s, size_t n)
{
    if (n >= 8) {
        uint64_t a = *(const u64u *)s, b = *(const u64u *)(s + n - 8);
        *(u64u *)d = a;
        *(u64u *)(d + n - 8) = b;
    } else if (n >= 4) {
        uint32_t a = *(const u32u *)s, b = *(const u32u *)(s + n - 4);
        *(u32u *)d = a;
        *(u32u *)(d + n - 4) = b;
    } else if (n >= 2) {
        uint16_t a = *(const u16u *)s, b = *(const u16u *)(s + n - 2);
        *(u16u *)d = a;
        *(u16u *)(d + n - 2) = b;
    } else if (n == 1) {
        *d = *s;
    }
}

/*
 * Large copies (n > 256): copy 8 bytes at a time with rep movsq, and copy the tail as the overlapping last 8 bytes.
 * rep movsb (one byte at a time) is fast on current CPUs, but QEMU TCG (without KVM) emulates each iteration, making
 * it 8x slower; in the test that builds a 120MB string (oom in test-restart), Ruby threads could not run for 5
 * seconds during the copy and the watchdog stopped it (2026-12-24). memcpy regions do not overlap, so rewriting the
 * last 8 bytes is fine
 */
static inline void copy_large(unsigned char *d, const unsigned char *s, size_t n)
{
    uint64_t tail = *(const u64u *)(s + n - 8);
    size_t q = n >> 3;
    unsigned char *dd = d;
    const unsigned char *ss = s;
    __asm__ __volatile__("rep movsq" : "+D"(dd), "+S"(ss), "+c"(q) : : "memory");
    *(u64u *)(d + n - 8) = tail;
}

void *memcpy(void *restrict dst, const void *restrict src, size_t n)
{
    unsigned char *d = dst;
    const unsigned char *s = src;
    if (n <= 16) {
        copy_small(d, s, n);
        return dst;
    }
    if (n <= 256) {
        size_t i = 0;
        for (; i + 32 <= n; i += 32) {
            uint64_t a = *(const u64u *)(s + i), b = *(const u64u *)(s + i + 8);
            uint64_t c = *(const u64u *)(s + i + 16), e = *(const u64u *)(s + i + 24);
            *(u64u *)(d + i) = a;
            *(u64u *)(d + i + 8) = b;
            *(u64u *)(d + i + 16) = c;
            *(u64u *)(d + i + 24) = e;
        }
        size_t rest = n - i;
        if (rest > 16) {
            /* 17-31 bytes left: two 16-byte copies (the second one overlapping from the back) */
            uint64_t a = *(const u64u *)(s + i), b = *(const u64u *)(s + i + 8);
            uint64_t c = *(const u64u *)(s + n - 16), e = *(const u64u *)(s + n - 8);
            *(u64u *)(d + i) = a;
            *(u64u *)(d + i + 8) = b;
            *(u64u *)(d + n - 16) = c;
            *(u64u *)(d + n - 8) = e;
        } else if (rest) {
            copy_small(d + i, s + i, rest);
        }
        return dst;
    }
    copy_large(d, s, n);
    return dst;
}

/*
 * memset (second round on 2026-12-24; about 1% of hash and array_sort_map in AKATSUKI_PROFILE).
 * musl's version (src/string/x86_64/memset.s) is fast up to 126 bytes, but above that it uses rep stosq, which is
 * slow to start. Here it writes 32 bytes at a time up to 256 bytes (the last write overlapping from the back), and
 * uses rep stosq above that
 */
void *memset(void *dst, int c, size_t n)
{
    unsigned char *d = dst;
    uint64_t v = (uint64_t)(unsigned char)c * 0x0101010101010101ULL;
    if (n <= 16) {
        if (n >= 8) {
            *(u64u *)d = v;
            *(u64u *)(d + n - 8) = v;
        } else if (n >= 4) {
            *(u32u *)d = (uint32_t)v;
            *(u32u *)(d + n - 4) = (uint32_t)v;
        } else if (n >= 2) {
            *(u16u *)d = (uint16_t)v;
            *(u16u *)(d + n - 2) = (uint16_t)v;
        } else if (n == 1) {
            *d = (unsigned char)v;
        }
        return dst;
    }
    if (n <= 256) {
        size_t i = 0;
        for (; i + 32 <= n; i += 32) {
            *(u64u *)(d + i) = v;
            *(u64u *)(d + i + 8) = v;
            *(u64u *)(d + i + 16) = v;
            *(u64u *)(d + i + 24) = v;
        }
        if (i < n) {
            /* 1-31 bytes left: write the last 32 bytes overlapping from the back (n > 16, so the last 16 bytes always
             * fit) */
            if (n >= 32) {
                *(u64u *)(d + n - 32) = v;
                *(u64u *)(d + n - 24) = v;
            }
            *(u64u *)(d + n - 16) = v;
            *(u64u *)(d + n - 8) = v;
            if (n < 32) {
                *(u64u *)d = v; /* 17-31 bytes: the first 16 bytes */
                *(u64u *)(d + 8) = v;
            }
        }
        return dst;
    }
    /* Write 8 bytes at a time with rep stosq, and the tail as the overlapping last 8 bytes (rep stosb is 8x slower
     * under QEMU TCG; see copy_large) */
    *(u64u *)(d + n - 8) = v;
    size_t q = n >> 3;
    __asm__ __volatile__("rep stosq" : "+D"(d), "+c"(q) : "a"(v) : "memory");
    return dst;
}

void *memmove(void *dst, const void *src, size_t n)
{
    unsigned char *d = dst;
    const unsigned char *s = src;
    if (n <= 16) {
        copy_small(d, s, n); /* reads finish before writes */
        return dst;
    }
    if (d == s) {
        return dst;
    }
    if (d < s || d >= s + n) {
        /* Copying forward is safe (the destination is in front, or the regions do not overlap) */
        if (d + n <= s || d >= s + n) {
            return memcpy(dst, src, n);
        }
        while (n >= 8) {
            *(u64u *)d = *(const u64u *)s;
            d += 8;
            s += 8;
            n -= 8;
        }
        while (n--) {
            *d++ = *s++;
        }
        return dst;
    }
    /* The destination is behind and overlapping: copy from the back */
    d += n;
    s += n;
    while (n >= 8) {
        d -= 8;
        s -= 8;
        n -= 8;
        *(u64u *)d = *(const u64u *)s;
    }
    while (n--) {
        *--d = *--s;
    }
    return dst;
}
