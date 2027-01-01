/*
 * rtc PD: returns the wall-clock time (docs/spec.md Q-25)
 *
 * Reads the x86 CMOS RTC (I/O ports 0x70 and 0x71) and returns UNIX time (seconds, UTC) as the PPC return value
 * (message register 0). QEMU's RTC returns the host time (UTC) by default.
 *
 * The ruby PD calls it only once at startup, then adds the time since sDDF timer start to build CLOCK_REALTIME
 * (akatsuki_wallclock_init in services.c). The RTC resolution is one second, so finer accuracy is not possible.
 * Reducing the error on a cloud requires NTP correction.
 *
 * Only this PD touches the device directly (the Microkit way; the ruby PD is not given I/O ports).
 */
#include <stdbool.h>
#include <stdint.h>
#include <microkit.h>
#include "restart.h"

/* Must match meta.py */
#define RTC_IOPORT 0
#define CMOS_ADDR 0x70
#define CMOS_DATA 0x71

static uint8_t cmos_read(uint8_t reg)
{
    microkit_x86_ioport_write_8(RTC_IOPORT, CMOS_ADDR, reg);
    return microkit_x86_ioport_read_8(RTC_IOPORT, CMOS_DATA);
}

struct rtc_time {
    uint8_t sec, min, hour, day, mon, year, century;
};

static void read_raw(struct rtc_time *t)
{
    /* Values are inconsistent during an update (bit 7 of status register A), so wait for it to finish */
    while (cmos_read(0x0a) & 0x80) {
    }
    t->sec = cmos_read(0x00);
    t->min = cmos_read(0x02);
    t->hour = cmos_read(0x04);
    t->day = cmos_read(0x07);
    t->mon = cmos_read(0x08);
    t->year = cmos_read(0x09);
    t->century = cmos_read(0x32); /* century (location given by the ACPI FADT; 0x32 on QEMU) */
}

static uint8_t bcd(uint8_t v)
{
    return (uint8_t)((v & 0x0f) + (v >> 4) * 10);
}

/* Days since 1970-01-01 (Howard Hinnant's days_from_civil) */
static int64_t days_from_civil(int64_t y, unsigned m, unsigned d)
{
    y -= m <= 2;
    int64_t era = (y >= 0 ? y : y - 399) / 400;
    unsigned yoe = (unsigned)(y - era * 400);
    unsigned doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + (int64_t)doe - 719468;
}

static int64_t rtc_epoch(void)
{
    /* A carry during reading corrupts the value, so read until two consecutive reads match */
    struct rtc_time a, b;
    read_raw(&a);
    for (;;) {
        read_raw(&b);
        if (a.sec == b.sec && a.min == b.min && a.hour == b.hour && a.day == b.day && a.mon == b.mon &&
            a.year == b.year && a.century == b.century) {
            break;
        }
        a = b;
    }
    uint8_t status_b = cmos_read(0x0b);
    bool pm = (b.hour & 0x80) != 0;
    b.hour &= 0x7f;
    if (!(status_b & 0x04)) { /* BCD if bit 2 is 0 */
        b.sec = bcd(b.sec);
        b.min = bcd(b.min);
        b.hour = bcd(b.hour);
        b.day = bcd(b.day);
        b.mon = bcd(b.mon);
        b.year = bcd(b.year);
        b.century = bcd(b.century);
    }
    if (!(status_b & 0x02)) { /* 12-hour mode if bit 1 is 0 */
        b.hour = (uint8_t)(b.hour % 12 + (pm ? 12 : 0));
    }
    int64_t year = (b.century ? b.century * 100 : 2000) + b.year;
    int64_t days = days_from_civil(year, b.mon, b.day);
    return days * 86400 + b.hour * 3600 + b.min * 60 + b.sec;
}

/*
 * The restart count and reason used to be kept here in CMOS non-volatile memory. Cloud Hypervisor recreates the VM on
 * reset, which also clears CMOS, so they moved to the data disk (power PD and fs PD; restart.h)
 */

void init(void)
{
    microkit_dbg_puts("rtc: ready\n");
}

microkit_msginfo protected(microkit_channel ch, microkit_msginfo msginfo)
{
    (void)ch;
    (void)msginfo;
    /* RTC_OP_TIME (restart.h) */
    microkit_mr_set(0, (seL4_Word)rtc_epoch());
    return microkit_msginfo_new(0, 1);
}

void notified(microkit_channel ch)
{
    (void)ch;
}
