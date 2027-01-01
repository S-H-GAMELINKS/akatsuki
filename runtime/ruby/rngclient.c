/*
 * Calls to the rng PD (virtio-rng) (docs/spec.md Q-8)
 *
 * Called by random.c for seeding and reseeding. PPC uses the Microkit headers, so this file is kept separate and
 * compiled with the same flags as services.c. Callers call it inside a no-switch section (there is one IPC buffer).
 */
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <microkit.h>
#include "sys.h"

/* Must match meta.py */
#define RNG_CH 13
#define RNG_MAX 64 /* RNG_MAX in rngpd.c */

size_t akatsuki_rng_read(void *buf, size_t len)
{
    if (len > RNG_MAX) {
        len = RNG_MAX;
    }
    microkit_mr_set(0, len);
    microkit_ppcall(RNG_CH, microkit_msginfo_new(0, 1));
    size_t got = (size_t)microkit_mr_get(0);
    if (got > len) {
        got = len;
    }
    uint8_t *p = buf;
    for (size_t i = 0; i < (got + 7) / 8; i++) {
        uint64_t w = microkit_mr_get(1 + i);
        size_t n = got - i * 8 < 8 ? got - i * 8 : 8;
        memcpy(p + i * 8, &w, n);
        microkit_mr_set(1 + i, 0); /* do not leave data in the IPC buffer */
    }
    return got;
}
