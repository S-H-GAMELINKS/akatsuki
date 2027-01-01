/*
 * qsort_r and qsort (Ruby PD; replace musl's versions; bench/micro)
 *
 * musl's qsort is smoothsort, which does many comparisons; Array#sort of 300,000 elements was 6x slower than glibc
 * (comparing the Linux alpine and slim images). CRuby's own qsort (mmkubo; used with
 * ac_cv_func_qsort_r=no) was also 2.8x slower than glibc, and sort was 70% of array_sort_map's time (AKATSUKI_PROFILE).
 *
 * Here, like glibc (since 2.39), a merge sort (stable) using a work area is used. Ruby's comparison functions (sort_2 etc.)
 * are function calls, so fewer comparisons pay off. For 8-byte elements (VALUE), copies are done 64 bits at a time.
 * The work area is on the stack up to 1024 bytes, otherwise malloc'ed. If malloc fails, an in-place heapsort is used.
 * (If the comparison function longjmps on an exception, the malloc'ed area is not freed; glibc's qsort is the same)
 *
 * musl's qsort (qsort_nr.c) calls __qsort_r, so qsort_r, __qsort_r and qsort are defined here so that musl's qsort.o and
 * qsort_nr.o are not linked
 */
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef int (*cmp_r_t)(const void *, const void *, void *);

/* ---- 8-byte elements ---- */

static void msort8(uint64_t *b, size_t n, uint64_t *t, cmp_r_t cmp, void *arg)
{
    if (n <= 1) {
        return;
    }
    if (n == 2) {
        if (cmp(&b[0], &b[1], arg) > 0) {
            uint64_t x = b[0];
            b[0] = b[1];
            b[1] = x;
        }
        return;
    }
    size_t n1 = n / 2, n2 = n - n1;
    uint64_t *b1 = b, *b2 = b + n1;
    msort8(b1, n1, t, cmp, arg);
    msort8(b2, n2, t, cmp, arg);

    /* Merge the first and second halves into t, and copy back to b all but the rest of the second half (already in place) */
    uint64_t *tp = t;
    while (n1 > 0 && n2 > 0) {
        if (cmp(b1, b2, arg) <= 0) {
            *tp++ = *b1++;
            n1--;
        } else {
            *tp++ = *b2++;
            n2--;
        }
    }
    if (n1 > 0) {
        memcpy(tp, b1, n1 * 8);
    }
    memcpy(b, t, (n - n2) * 8);
}

/* ---- Elements of arbitrary size ---- */

static void msort_any(char *b, size_t n, size_t s, char *t, cmp_r_t cmp, void *arg)
{
    if (n <= 1) {
        return;
    }
    size_t n1 = n / 2, n2 = n - n1;
    char *b1 = b, *b2 = b + n1 * s;
    msort_any(b1, n1, s, t, cmp, arg);
    msort_any(b2, n2, s, t, cmp, arg);

    char *tp = t;
    while (n1 > 0 && n2 > 0) {
        if (cmp(b1, b2, arg) <= 0) {
            memcpy(tp, b1, s);
            b1 += s;
            n1--;
        } else {
            memcpy(tp, b2, s);
            b2 += s;
            n2--;
        }
        tp += s;
    }
    if (n1 > 0) {
        memcpy(tp, b1, n1 * s);
    }
    memcpy(b, t, (n - n2) * s);
}

/* ---- When no work area is available: heapsort (in place; not stable) ---- */

static void swap_bytes(char *a, char *b, size_t s)
{
    while (s >= 8) {
        uint64_t x, y;
        memcpy(&x, a, 8);
        memcpy(&y, b, 8);
        memcpy(a, &y, 8);
        memcpy(b, &x, 8);
        a += 8;
        b += 8;
        s -= 8;
    }
    while (s--) {
        char c = *a;
        *a++ = *b;
        *b++ = c;
    }
}

static void sift_down(char *base, size_t root, size_t n, size_t s, cmp_r_t cmp, void *arg)
{
    for (;;) {
        size_t child = 2 * root + 1;
        if (child >= n) {
            return;
        }
        if (child + 1 < n && cmp(base + child * s, base + (child + 1) * s, arg) < 0) {
            child++;
        }
        if (cmp(base + root * s, base + child * s, arg) >= 0) {
            return;
        }
        swap_bytes(base + root * s, base + child * s, s);
        root = child;
    }
}

static void heapsort_any(char *base, size_t n, size_t s, cmp_r_t cmp, void *arg)
{
    for (size_t i = n / 2; i-- > 0;) {
        sift_down(base, i, n, s, cmp, arg);
    }
    for (size_t end = n; end-- > 1;) {
        swap_bytes(base, base + end * s, s);
        sift_down(base, 0, end, s, cmp, arg);
    }
}

/* ---- Entry points ---- */

void __qsort_r(void *base, size_t nel, size_t width, cmp_r_t cmp, void *arg)
{
    if (nel <= 1 || width == 0) {
        return;
    }
    size_t total = nel * width;
    if (total / width != nel) {
        heapsort_any(base, nel, width, cmp, arg); /* size overflows (never happens in practice) */
        return;
    }
    char stack_buf[1024] __attribute__((aligned(16)));
    char *t = stack_buf;
    if (total > sizeof(stack_buf)) {
        t = malloc(total);
        if (!t) {
            heapsort_any(base, nel, width, cmp, arg);
            return;
        }
    }
    if (width == 8 && ((uintptr_t)base & 7) == 0) {
        msort8(base, nel, (uint64_t *)t, cmp, arg);
    } else {
        msort_any(base, nel, width, t, cmp, arg);
    }
    if (t != stack_buf) {
        free(t);
    }
}

void qsort_r(void *base, size_t nel, size_t width, cmp_r_t cmp, void *arg) __attribute__((alias("__qsort_r")));

static int call_plain(const void *a, const void *b, void *f)
{
    return ((int (*)(const void *, const void *))f)(a, b);
}

void qsort(void *base, size_t nel, size_t width, int (*cmp)(const void *, const void *))
{
    __qsort_r(base, nel, width, call_plain, (void *)cmp);
}
