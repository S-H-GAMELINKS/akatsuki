/*
 * Line-buffered debug output (docs/spec.md §11.10)
 *
 * Microkit's microkit_dbg_putc / puts / put8 / put32 (dbg.o in libmicrokit) write to the kernel one character at a time
 * with seL4_DebugPutChar. Each PD writes in small pieces (name, value, newline), so if a higher-priority PD runs in
 * between, its characters get mixed into the middle of a line ("heap MiB=01002048", "omrng: vmirtio-rng reonady"). Test
 * matching fails and logs are hard to read.
 *
 * This file defines the same four functions, buffers until a newline (or BUF_SIZE), and writes it all at once (the same
 * idea as _sddf_putchar in sDDF's sddf_printf). runtime.mk puts this file first in every PD linked with the sDDF
 * tooling, so libmicrokit's dbg.o is not used (all four are defined, so it is not pulled in). A PD is a single thread,
 * so one buffer is enough. Partial output without a newline is not printed until the next newline (output right before
 * stopping always ends with a newline).
 *
 * The release kernel (KERNEL_CONFIG=release in runtime.mk) has no seL4_DebugPutChar, so lines are put into the sDDF
 * serial transmit queue and the serial virtualiser is notified (2026-12-24). meta.py makes the PD a serial client, and
 * runtime.mk writes its configuration (<ELF name>_serial_client_config.data) into .dbg_serial_config. PDs that are not
 * clients (sDDF components, the ruby PD during startup) have an empty configuration and drop output (normal release
 * behavior). If the queue is full, what does not fit is dropped (the PD is not made to wait). With the debug kernel,
 * output goes to the kernel as before.
 */
#include <stdbool.h>
#include <stdint.h>
#include <microkit.h>
#include <sddf/serial/config.h>
#include <sddf/serial/queue.h>

/* Serial client configuration (used in release; see meta.py, runtime.mk) */
__attribute__((__section__(".dbg_serial_config"), used)) serial_client_config_t dbg_serial_config;

#define BUF_SIZE 256

static char buf[BUF_SIZE];
static unsigned len;

static void flush(void)
{
#ifdef CONFIG_PRINTING
    for (unsigned i = 0; i < len; i++) {
        seL4_DebugPutChar(buf[i]);
    }
#else
    static serial_queue_handle_t q;
    static int state; /* 0: not checked yet, 1: write to serial, -1: no configuration (drop) */
    if (state == 0) {
        if (serial_config_check_magic(&dbg_serial_config) && dbg_serial_config.tx.queue.vaddr != NULL) {
            serial_queue_init(&q, dbg_serial_config.tx.queue.vaddr, dbg_serial_config.tx.data.size,
                              dbg_serial_config.tx.data.vaddr);
            state = 1;
        } else {
            state = -1;
        }
    }
    if (state == 1 && len > 0) {
        serial_enqueue_batch(&q, len, buf);
        microkit_notify(dbg_serial_config.tx.id);
    }
#endif
    len = 0;
}

void microkit_dbg_putc(int c)
{
    buf[len++] = (char)c;
    if (c == '\n' || len == BUF_SIZE) {
        flush();
    }
}

void microkit_dbg_puts(const char *s)
{
    while (*s) {
        microkit_dbg_putc(*s++);
    }
}

static void put_dec(uint32_t x)
{
    char tmp[11];
    int i = 0;
    do {
        tmp[i++] = (char)('0' + x % 10);
        x /= 10;
    } while (x);
    while (i > 0) {
        microkit_dbg_putc(tmp[--i]);
    }
}

void microkit_dbg_put8(seL4_Uint8 x)
{
    put_dec(x);
}

void microkit_dbg_put32(seL4_Uint32 x)
{
    put_dec(x);
}
