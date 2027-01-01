/*
 * Console terminal (tty) handling (one-off tasks such as akatsuki run APP bin/rails console; docs/spec.md §11.6)
 *
 * The Ruby PD's stdin and stdout are connected to the serial port (sDDF serial). A small equivalent of the Linux kernel's
 * terminal layer (line discipline) is provided here.
 *
 * When not a terminal (default; running as a server; same as docker run without -t):
 *   isatty is false (ioctl returns -ENOTTY). Received characters are passed through as is, with Enter ('\r') turned
 *   into a newline. No echo
 *
 * When a terminal (AKATSUKI_TTY; set by akatsuki run when started from a host terminal; corresponds to docker run -it):
 *   - isatty becomes true, and termios (TCGETS / TCSETS) and the window size (TIOCGWINSZ) are handled
 *   - Canonical mode (ICANON; default): input is edited a line at a time and then passed on. Echo, Backspace, Ctrl-U
 *     (erase line), Ctrl-W (erase word), Ctrl-D at the start of a line (end of input)
 *   - Raw mode (while Reline edits a line; IO#raw from io/console): passed on a character at a time. Echo and newline
 *     translation follow termios
 *   - With ISIG, Ctrl-C is SIGINT (Ruby's Interrupt). It is handled when the character arrives, so it works even if
 *     Ruby is not reading stdin (even in the middle of a long operation)
 *
 * Receive processing (tty_drain) and the state here are protected by a no-switch section (called both from notification
 * handling, services_handle_badges, and from the read system call).
 */
#include <errno.h>
#include <string.h>
#include <termios.h>
#include <sys/ioctl.h>
#include "sys.h"
#include "sched_api.h"

/* Size of Linux's struct termios (the TCGETS / TCSETS argument). musl's struct termios starts with the same layout,
 * followed by speed fields. musl's tcgetattr passes that struct directly to ioctl, so only the leading part is read
 * and written */
#define KERNEL_TERMIOS_SIZE 36

#define SIGINT_NUM 2
#define IN_CAP 4096   /* input that can be handed to the reader (in canonical mode, completed lines) */
#define LINE_CAP 4096 /* line being edited */

static bool tty_on;
static struct termios tio = {
    /* Behavior when not a terminal: Enter becomes a newline, and newlines are sent as "\r\n". No echo or line editing */
    .c_iflag = ICRNL,
    .c_oflag = OPOST | ONLCR,
    .c_cflag = B115200 | CS8 | CREAD | CLOCAL,
    .c_lflag = 0,
};
static struct winsize winsize = { .ws_row = 24, .ws_col = 80 };

static char in_buf[IN_CAP];
static size_t in_head, in_len;
static char line[LINE_CAP];
static size_t line_len;
static bool eof_pending; /* Ctrl-D at the start of a line; the next read returns 0 */

void console_tty_init(bool on, int rows, int cols)
{
    sched_critical_enter();
    tty_on = on;
    if (on) {
        /* Same as the Linux terminal default (stty sane) */
        tio.c_iflag = ICRNL | IXON | IUTF8;
        tio.c_oflag = OPOST | ONLCR;
        tio.c_lflag = ISIG | ICANON | IEXTEN | ECHO | ECHOE | ECHOK | ECHOCTL | ECHOKE;
        memset(tio.c_cc, 0, sizeof(tio.c_cc));
        tio.c_cc[VINTR] = 0x03;    /* Ctrl-C */
        tio.c_cc[VQUIT] = 0x1c;    /* Ctrl-\ */
        tio.c_cc[VERASE] = 0x7f;   /* Backspace (DEL) */
        tio.c_cc[VKILL] = 0x15;    /* Ctrl-U */
        tio.c_cc[VEOF] = 0x04;     /* Ctrl-D */
        tio.c_cc[VTIME] = 0;
        tio.c_cc[VMIN] = 1;
        tio.c_cc[VSTART] = 0x11;   /* Ctrl-Q */
        tio.c_cc[VSTOP] = 0x13;    /* Ctrl-S */
        tio.c_cc[VSUSP] = 0x1a;    /* Ctrl-Z */
        tio.c_cc[VREPRINT] = 0x12; /* Ctrl-R */
        tio.c_cc[VDISCARD] = 0x0f; /* Ctrl-O */
        tio.c_cc[VWERASE] = 0x17;  /* Ctrl-W */
        tio.c_cc[VLNEXT] = 0x16;   /* Ctrl-V */
    }
    if (rows > 0 && cols > 0) {
        winsize.ws_row = (unsigned short)rows;
        winsize.ws_col = (unsigned short)cols;
    }
    sched_critical_exit();
}

bool console_output_crlf(void)
{
    return (tio.c_oflag & (OPOST | ONLCR)) == (OPOST | ONLCR);
}

/* ---- Echo ---- */

static void echo(const char *s, size_t n)
{
    if (tio.c_lflag & ECHO) {
        console_write(s, n);
    }
}

/* Echo of typed characters. With ECHOCTL, control characters are shown like ^C */
static void echo_char(unsigned char c)
{
    if (!(tio.c_lflag & ECHO)) {
        return;
    }
    if ((c < 0x20 && c != '\t' && c != '\n') || c == 0x7f) {
        if (tio.c_lflag & ECHOCTL) {
            char s[2] = { '^', (char)(c ^ 0x40) };
            console_write(s, 2);
            return;
        }
    }
    char ch = (char)c;
    console_write(&ch, 1);
}

/* On-screen width (of one UTF-8 character). East Asian characters and emoji count as 2 columns (roughly is fine) */
static int char_width(const char *p, size_t n)
{
    unsigned char lead = (unsigned char)p[0];
    if (n >= 4 || (n == 3 && lead >= 0xe3)) {
        return 2;
    }
    return 1;
}

/* Erase the last character (UTF-8) of the line being edited */
static void erase_char(void)
{
    if (line_len == 0) {
        return;
    }
    size_t end = line_len;
    size_t start = end - 1;
    while (start > 0 && ((unsigned char)line[start] & 0xc0) == 0x80) {
        start--;
    }
    unsigned char c = (unsigned char)line[start];
    int width = c < 0x20 || c == 0x7f ? ((tio.c_lflag & ECHOCTL) ? 2 : 0) : char_width(line + start, end - start);
    line_len = start;
    if ((tio.c_lflag & ECHO) && (tio.c_lflag & ECHOE)) {
        for (int i = 0; i < width; i++) {
            echo("\b \b", 3);
        }
    }
}

static void erase_word(void)
{
    while (line_len > 0 && (line[line_len - 1] == ' ' || line[line_len - 1] == '\t')) {
        erase_char();
    }
    while (line_len > 0 && line[line_len - 1] != ' ' && line[line_len - 1] != '\t') {
        erase_char();
    }
}

/* ---- Input ---- */

static void push_input(const char *s, size_t n)
{
    for (size_t i = 0; i < n && in_len < IN_CAP; i++) {
        in_buf[(in_head + in_len) % IN_CAP] = s[i];
        in_len++;
    }
}

static void flush_input(void)
{
    in_head = 0;
    in_len = 0;
    line_len = 0;
    eof_pending = false;
}

/* Hand a completed line to the reader */
static void commit_line(void)
{
    push_input(line, line_len);
    line_len = 0;
}

static void tty_input(unsigned char c)
{
    if (tio.c_iflag & ISTRIP) {
        c &= 0x7f;
    }
    if (c == '\r') {
        if (tio.c_iflag & IGNCR) {
            return;
        }
        if (tio.c_iflag & ICRNL) {
            c = '\n';
        }
    } else if (c == '\n' && (tio.c_iflag & INLCR)) {
        c = '\r';
    }

    if ((tio.c_lflag & ISIG) && c != 0) {
        if (c == tio.c_cc[VINTR]) {
            /* Like Linux: discard input (unless NOFLSH), show ^C, and raise SIGINT */
            if (!(tio.c_lflag & NOFLSH)) {
                flush_input();
            }
            echo_char(c);
            if (tio.c_lflag & ICANON) {
                echo("\n", 1);
            }
            akatsuki_signal_raise(SIGINT_NUM);
            return;
        }
        if (c == tio.c_cc[VQUIT] || c == tio.c_cc[VSUSP]) {
            return; /* SIGQUIT and SIGTSTP are not handled (there is no job control to stop) */
        }
    }

    if (!(tio.c_lflag & ICANON)) {
        /* Raw mode: pass on a character at a time */
        char ch = (char)c;
        push_input(&ch, 1);
        echo_char(c);
        return;
    }

    /* Canonical mode: a line at a time */
    if (c != 0 && (c == tio.c_cc[VERASE] || c == '\b')) {
        erase_char();
        return;
    }
    if (c != 0 && c == tio.c_cc[VKILL]) {
        while (line_len > 0) {
            erase_char();
        }
        return;
    }
    if ((tio.c_lflag & IEXTEN) && c != 0 && c == tio.c_cc[VWERASE]) {
        erase_word();
        return;
    }
    if (c != 0 && c == tio.c_cc[VEOF]) {
        if (line_len == 0) {
            eof_pending = true;
        } else {
            commit_line(); /* no newline; pass on what has been typed so far */
        }
        return;
    }
    if (c == '\n') {
        if (line_len < LINE_CAP) {
            line[line_len++] = '\n';
        }
        echo("\n", 1);
        commit_line();
        return;
    }
    if (line_len < LINE_CAP - 1) {
        line[line_len++] = (char)c;
        echo_char(c);
    }
}

/* Feed characters in the receive queue through terminal processing (inside a no-switch section) */
static void tty_drain(void)
{
    int c;
    /* What cannot be stored stays in the receive queue until the reader takes input (flow control) */
    while (in_len < IN_CAP && !eof_pending && (c = console_rx_getc()) >= 0) {
        tty_input((unsigned char)c);
    }
}

bool console_readable(void)
{
    sched_critical_enter();
    tty_drain();
    bool r = in_len > 0 || eof_pending;
    sched_critical_exit();
    return r;
}

long console_read(char *buf, size_t len, bool block)
{
    if (len == 0) {
        return 0;
    }
    if (!console_rx_present()) {
        return block ? 0 : -EAGAIN; /* console without receive: end of input */
    }
    for (;;) {
        sched_critical_enter();
        tty_drain();
        if (in_len > 0) {
            size_t n = 0;
            bool canon = tty_on && (tio.c_lflag & ICANON);
            while (n < len && in_len > 0) {
                char c = in_buf[in_head];
                in_head = (in_head + 1) % IN_CAP;
                in_len--;
                buf[n++] = c;
                if (canon && c == '\n') {
                    break; /* like Linux, at most one line per read */
                }
            }
            sched_critical_exit();
            return (long)n;
        }
        if (eof_pending) {
            eof_pending = false;
            sched_critical_exit();
            return 0;
        }
        sched_critical_exit();
        if (!block) {
            return -EAGAIN;
        }
        if (wait_event(true, 0) < 0) {
            return -EINTR; /* signal (Ctrl-C etc.) */
        }
    }
}

long console_ioctl(unsigned long request, long arg)
{
    if (!tty_on) {
        return -ENOTTY;
    }
    switch (request) {
    case TCGETS:
        memcpy((void *)arg, &tio, KERNEL_TERMIOS_SIZE);
        return 0;
    case TCSETS:
    case TCSETSW:
    case TCSETSF:
        memcpy(&tio, (const void *)arg, KERNEL_TERMIOS_SIZE);
        if (request == TCSETSF) {
            flush_input();
        } else if (!(tio.c_lflag & ICANON) && line_len > 0) {
            commit_line(); /* switching to raw mode passes on the line being edited as is (same as Linux) */
        }
        return 0;
    case TIOCGWINSZ:
        memcpy((void *)arg, &winsize, sizeof(winsize));
        return 0;
    case TIOCSWINSZ:
        memcpy(&winsize, (const void *)arg, sizeof(winsize));
        return 0;
    case TCFLSH:
        if (arg == TCIFLUSH || arg == TCIOFLUSH) {
            flush_input();
        }
        return 0;
    case TCSBRK:  /* tcdrain. The transmit queue is sent immediately */
    case TCXONC:
    case TIOCSPGRP:
        return 0;
    case TIOCGPGRP:
        *(int *)arg = 1; /* a single process (same as getpid) */
        return 0;
    case FIONREAD:
        *(int *)arg = (int)in_len;
        return 0;
    default:
        return -ENOTTY;
    }
}
