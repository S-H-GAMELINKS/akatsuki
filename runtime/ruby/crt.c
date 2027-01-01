/*
 * Startup of the ruby PD (environment variables are read from the config area of the disk and from the app's
 * /akatsuki/environment; the random seed comes from CPU instructions)
 *
 * Performs the initialization that sel4runtime and libsel4muslcsys provide for CAmkES components.
 *
 * 0. Make the sDDF clients (serial and timer) usable
 * 1. Determine the stack range (scanned by CRuby's GC)
 * 2. Point musl's system call entry __sysinfo at akatsuki_vsyscall
 * 3. Call musl's own __init_libc. The auxiliary vector (auxv) carries the location of this ELF's program headers, so
 *    musl finds PT_TLS and properly sets up TLS and struct pthread (including errno and the locale)
 * 4. Run constructors (the ones libmicrokit's main runs before init() are emptied by the linker script)
 * 5. Start the scheduler. The caller (the init context, on the PD's stack) becomes CRuby's main thread
 * 6. Run CRuby
 */
#include <elf.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include "fs_protocol.h"
#include "sys.h"
#include "sched_api.h"
#include "restart.h"

void akatsuki_threads_init_main(void); /* thread.c */

/* musl-internal names (referable because of static linking) */
extern size_t __sysinfo;
void __init_libc(char **envp, char *pn);

/* GNU ld defines this at the location of the loaded ELF header (ruby.ld specifies FILEHDR PHDRS) */
extern const Elf64_Ehdr __ehdr_start;

/* Defined in ruby.ld */
extern void (*__akatsuki_init_array_start[])(void);
extern void (*__akatsuki_init_array_end[])(void);

/* Shared object handle (the argument used when registering cleanup of C++ global objects with __cxa_atexit; referenced by
 * libc++, C++ gem extensions and YJIT). Normally gcc's crtbegin.o defines it, but the ruby PD does not link that, so
 * it is defined here (2026-12-28). The ruby PD is a single static ELF, so its own address will do as the value */
void *__dso_handle = &__dso_handle;

int akatsuki_ruby_main(void);

uintptr_t akatsuki_stack_top;
uintptr_t akatsuki_stack_bottom;

static unsigned char at_random[16];

/* Limits on the number of environment variables and the space for their strings */
#define MAX_ENV 64
#define ENV_BUF_SIZE 8192
static size_t boot_vector[MAX_ENV + 16];
static char env_buf[ENV_BUF_SIZE];

/* The app's environment variables (corresponds to ENV in a Dockerfile). Used when not in the archive */
static const char *const DEFAULT_ENV[] = { "HOME=/", "PATH=/usr/local/bin:/usr/bin:/bin", "LANG=C.UTF-8" };

static size_t env_count;
static size_t env_used;

/* Whether an environment variable with the same name (before =) already exists */
static bool env_has(const char *line, size_t len)
{
    size_t name_len = 0;
    while (name_len < len && line[name_len] != '=') {
        name_len++;
    }
    for (size_t k = 0; k < env_count; k++) {
        const char *e = (const char *)boot_vector[k];
        size_t j = 0;
        while (j < name_len && e[j] == line[j]) {
            j++;
        }
        if (j == name_len && e[j] == '=') {
            return true;
        }
    }
    return false;
}

/*
 * Adds environment variable text (one NAME=VALUE per line; lines starting with # and empty lines are skipped) to
 * boot_vector. A name that already exists is not added (the first one added wins). Returns the number added. With
 * show_names, names are printed (values are not)
 */
static size_t env_add_text(const char *p, size_t size, bool show_names)
{
    size_t added = 0;
    const char *end = p + size;
    while (p < end && *p != '\0') {
        const char *line = p;
        while (p < end && *p != '\n' && *p != '\0') {
            p++;
        }
        size_t len = (size_t)(p - line);
        if (p < end && *p == '\n') {
            p++;
        }
        if (len > 0 && line[len - 1] == '\r') {
            len--;
        }
        if (len == 0 || line[0] == '#' || env_has(line, len)) {
            continue;
        }
        if (env_count >= MAX_ENV || env_used + len + 1 > ENV_BUF_SIZE) {
            akatsuki_log("akatsuki: too many environment variables, ignoring the rest\n");
            break;
        }
        char *dst = env_buf + env_used;
        for (size_t k = 0; k < len; k++) {
            dst[k] = line[k];
        }
        dst[len] = '\0';
        env_used += len + 1;
        boot_vector[env_count++] = (size_t)dst;
        added++;
        if (show_names) {
            /* Print only the name (values may be secret) */
            char name[64];
            size_t k = 0;
            while (k < len && k < sizeof(name) - 1 && line[k] != '=') {
                name[k] = line[k];
                k++;
            }
            name[k] = '\0';
            akatsuki_log("akatsuki:   ");
            akatsuki_log(name);
            akatsuki_log("\n");
        }
    }
    return added;
}

/*
 * Lays out environment variables in boot_vector and returns the count. Corresponds to Docker's docker run -e and ENV:
 *   1. The config area of the disk (read by the fs PD; things such as secrets passed from outside the boot image;
 *      FS_OP_CONFIG in fs_protocol.h)
 *   2. /akatsuki/environment in the archive (apps/<app>/environment; included in the boot image)
 * For the same name, 1 wins (just as docker run -e wins over ENV in a Dockerfile)
 */
static size_t load_environment(void)
{
    struct fs_shared *s = fsc_shared();
    int64_t r = fsc_call(FS_OP_CONFIG);
    if (r > 0) {
        akatsuki_log("akatsuki: environment from the disk's config area:\n");
        size_t n = env_add_text((const char *)s->data, (size_t)r, true);
        /* Do not leave it in shared memory */
        volatile uint8_t *d = s->data;
        for (int64_t k = 0; k < r; k++) {
            d[k] = 0;
        }
        akatsuki_log_num("akatsuki: environment variables from the disk's config area=", (long)n);
    } else if (r == -FS_ERR_NOT_AKATSUKI_DISK) {
        /* It has grabbed another disk, such as the boot disk. Power off without using it (no reboot; fs_protocol.h) */
        akatsuki_fail(FAIL_NO_DISK, "no usable Akatsuki data disk (no Akatsuki mark, or no usable partition table); "
                                    "attach the disk made by akatsuki disk create (akatsuki disk config DISK --clear "
                                    "adds the mark to an older disk)");
    } else if (r < 0) {
        akatsuki_log_num("akatsuki: cannot read the disk's config area, errno=", (long)-r);
    }

    size_t size;
    const char *p = fs_archive_data("akatsuki/environment", &size);
    if (!p) {
        akatsuki_log("akatsuki: /akatsuki/environment is missing, using the default environment\n");
        for (size_t k = 0; k < sizeof(DEFAULT_ENV) / sizeof(DEFAULT_ENV[0]); k++) {
            env_add_text(DEFAULT_ENV[k], strlen(DEFAULT_ENV[k]), false);
        }
        return env_count;
    }
    size_t n = env_add_text(p, size, false);
    akatsuki_log_num("akatsuki: environment variables from /akatsuki/environment=", (long)n);
    return env_count;
}

static long boot_getenv_num(const char *name, long def);

/* Starts Ruby on a stack taken from the heap (called from the end of init after switching stacks; does not return) */
static __attribute__((noreturn, noinline, used)) void ruby_main_on_heap_stack(void)
{
    /* For measurement: shift the main thread's stack by AKATSUKI_STACK_SHIFT bytes before starting Ruby
     * (to see whether speed depends on the stack position; json in bench/micro) */
    long shift = boot_getenv_num("AKATSUKI_STACK_SHIFT", 0);
    if (shift > 0 && shift < 65536) {
        volatile char *pad = __builtin_alloca((size_t)shift);
        pad[0] = 0;
    }
    akatsuki_finish(akatsuki_ruby_main());
}

/* Looks up a value in the laid-out environment variables (getenv cannot be used before libc is initialized) */
static const char *boot_getenv(const char *name)
{
    size_t len = strlen(name);
    for (size_t k = 0; k < env_count; k++) {
        const char *e = (const char *)boot_vector[k];
        if (strncmp(e, name, len) == 0 && e[len] == '=') {
            return e + len + 1;
        }
    }
    return NULL;
}

/* Numeric environment variable (before libc is initialized, so digits are parsed by hand; strtol uses TLS for errno) */
static long parse_num(const char *s, long def)
{
    if (!s || !(*s >= '0' && *s <= '9')) {
        return def;
    }
    long v = 0;
    for (; *s >= '0' && *s <= '9'; s++) {
        v = v * 10 + (*s - '0');
    }
    return v;
}

static long boot_getenv_num(const char *name, long def)
{
    return parse_num(boot_getenv(name), def);
}

/* AKATSUKI_RESTART (same syntax as docker run --restart): no, on-failure[:N] (default), always, unless-stopped.
 * When stopped by the power button, none of them reboots (power.c), so always and unless-stopped are the same */
static int parse_restart_policy(const char *s, long *max)
{
    *max = 0;
    if (!s || !*s) {
        return RESTART_ON_FAILURE;
    }
    if (strcmp(s, "no") == 0) {
        return RESTART_NO;
    }
    if (strcmp(s, "always") == 0 || strcmp(s, "unless-stopped") == 0) {
        return RESTART_ALWAYS;
    }
    if (strncmp(s, "on-failure", 10) == 0 && (s[10] == '\0' || s[10] == ':')) {
        if (s[10] == ':') {
            *max = parse_num(s + 11, 0);
        }
        return RESTART_ON_FAILURE;
    }
    akatsuki_log("akatsuki: unknown AKATSUKI_RESTART (use no, on-failure[:N], always or unless-stopped); using on-failure\n");
    return RESTART_ON_FAILURE;
}

static void format_dec(char *dst, long v)
{
    char tmp[24];
    int n = 0;
    if (v < 0) {
        v = 0;
    }
    do {
        tmp[n++] = (char)('0' + v % 10);
        v /= 10;
    } while (v);
    while (n) {
        *dst++ = tmp[--n];
    }
    *dst = '\0';
}

/* Watchdog timeout (seconds). Used by ruby_main.c when creating Ruby threads */
long akatsuki_watchdog_timeout_sec = 60;

void init(void)
{
    services_init();
    akatsuki_log("akatsuki: starting\n");
    /* Boot image configuration (akatsuki.yaml; build/config/akatsuki_config.h) */
    akatsuki_log_num("akatsuki: config: heap MiB=", (long)(AKATSUKI_HEAP_SIZE >> 20));
    akatsuki_log_num("akatsuki: config: tmpfs MiB=", (long)(AKATSUKI_TMPFS_SIZE >> 20));
    akatsuki_log_num("akatsuki: config: jit MiB=", (long)(AKATSUKI_JIT_SIZE >> 20));
    akatsuki_log_num("akatsuki: config: max threads=", (long)SCHED_MAX_THREADS);
    akatsuki_log_num("akatsuki: config: max sockets=", (long)AKATSUKI_MAX_SOCKETS);
    /* Wall clock (rtc PD). Determined before copying to the fs PD, so file modification times are real times too */
    akatsuki_wallclock_init();

    /* init() is called near the top of the PD's stack. The address rounded up to a page boundary is treated as the top */
    uintptr_t sp = (uintptr_t)__builtin_frame_address(0);
    akatsuki_stack_top = (sp + 0xfff) & ~(uintptr_t)0xfff;
    akatsuki_stack_bottom = akatsuki_stack_top - AKATSUKI_STACK_SIZE;

    __sysinfo = (size_t)akatsuki_vsyscall;
    akatsuki_mem_init();
    fs_init();

    /* Place auxv (type/value pairs, terminated by AT_NULL) right after envp (NULL-terminated), the same layout as at
     * Linux process start. Environment variables come from the config area of the disk and the app's
     * /akatsuki/environment */
    size_t i = load_environment();

    /* Secure random numbers (random.c). Without an entropy source, stop here (do not run Rails with insecure random
     * numbers) */
    const char *insecure = boot_getenv("AKATSUKI_INSECURE_RANDOM");
    if (akatsuki_random_init(insecure && strcmp(insecure, "1") == 0) != 0) {
        akatsuki_log("akatsuki: FATAL: no entropy source (RDSEED/RDRAND/virtio-rng), or the ChaCha20 self-test failed.\n");
        akatsuki_log("akatsuki: refusing to start with predictable random numbers. For testing only, set\n");
        akatsuki_log("akatsuki: AKATSUKI_INSECURE_RANDOM=1 in the environment\n");
        akatsuki_log("akatsuki: (QEMU: add +rdrand,+rdseed to -cpu, or -device virtio-rng-pci)\n");
        return;
    }
    akatsuki_log("akatsuki: random: ChaCha20 seeded from ");
    akatsuki_log(akatsuki_random_source());
    akatsuki_log(" (self-test ok)\n");
    akatsuki_random_bytes(at_random, sizeof(at_random));

    /* How to stop (power PD): the deadline when it does not stop (AKATSUKI_STOP_TIMEOUT seconds; default 10;
     * corresponds to docker stop -t). On failure (restart.h): the restart policy (AKATSUKI_RESTART; same syntax as
     * docker run --restart) and the watchdog timeout (AKATSUKI_WATCHDOG_TIMEOUT seconds; default 60; 0 disables it;
     * used by ruby_main.c) */
    /* Profiling (AKATSUKI_PROFILE=1; at the end the preemptor prints rip counts) */
    /* For measurement: spin while waiting for notifications (services_wait_notification in services.c) */
    const char *idle_poll = boot_getenv("AKATSUKI_IDLE_POLL");
    extern bool akatsuki_idle_poll;
    akatsuki_idle_poll = idle_poll && strcmp(idle_poll, "1") == 0;
    /* For measurement: record timestamps along the network path (net.c, include/net_trace.h) */
    const char *net_trace = boot_getenv("AKATSUKI_NET_TRACE");
    if (net_trace && strcmp(net_trace, "1") == 0) {
        net_trace_enable();
    }
    /* For measurement: print the cost of entering and leaving the kernel and of refilling the TLB
     * (akatsuki_kernel_bench in services.c) */
    const char *kernel_bench = boot_getenv("AKATSUKI_KERNEL_BENCH");
    if (kernel_bench && (strcmp(kernel_bench, "1") == 0 || strcmp(kernel_bench, "2") == 0)) {
        akatsuki_kernel_bench(kernel_bench[0] - '0');
    }
    /* For measurement: how long ACKs to external peers are delayed (µs; default 10000; flush_acks in net.c) */
    net_set_ack_delay_us(boot_getenv_num("AKATSUKI_ACK_DELAY_US", 10000));
    const char *profile = boot_getenv("AKATSUKI_PROFILE");
    if (profile && strcmp(profile, "1") == 0) {
        sched_profile_start();
    }
    long stop_timeout = boot_getenv_num("AKATSUKI_STOP_TIMEOUT", 10);
    akatsuki_watchdog_timeout_sec = boot_getenv_num("AKATSUKI_WATCHDOG_TIMEOUT", 60);
    long restart_max = 0;
    int policy = parse_restart_policy(boot_getenv("AKATSUKI_RESTART"), &restart_max);

    /* One-off task (AKATSUKI_COMMAND; akatsuki run APP COMMAND...; corresponds to docker compose run; run by entry.rb):
     * power off when done (even on failure). A person or a tool waiting for completion is watching, so no watchdog either */
    const char *task = boot_getenv("AKATSUKI_COMMAND");
    if (task && *task) {
        akatsuki_log("akatsuki: one-off command (no restart, no watchdog): ");
        akatsuki_log(task);
        akatsuki_log("\n");
        policy = RESTART_NO;
        restart_max = 0;
        akatsuki_watchdog_timeout_sec = 0;
    }
    /* Whether the console is a terminal (AKATSUKI_TTY=ROWSxCOLS; set by akatsuki run when started from a host
     * terminal; tty.c) */
    const char *tty = boot_getenv("AKATSUKI_TTY");
    if (tty && *tty && strcmp(tty, "0") != 0) {
        long rows = parse_num(tty, 0);
        const char *x = strchr(tty, 'x');
        long cols = x ? parse_num(x + 1, 0) : 0;
        console_tty_init(true, (int)rows, (int)cols);
        akatsuki_log("akatsuki: console is a terminal (AKATSUKI_TTY)\n");
    }
    const char *ignore = boot_getenv("AKATSUKI_TEST_IGNORE_SIGTERM");
    akatsuki_power_init(stop_timeout, ignore && strcmp(ignore, "1") == 0, policy, restart_max);

    /* If the previous run stopped on a failure and rebooted, report it and set AKATSUKI_RESTART_COUNT (docker inspect's
     * RestartCount; a value set in the config area of the disk etc. takes precedence) */
    long restart_count, restart_detail;
    int restart_reason;
    akatsuki_restart_state(&restart_count, &restart_reason, &restart_detail);
    if (restart_count > 0) {
        akatsuki_log_num("akatsuki: restarted after a failure; restarts in a row=", restart_count);
        akatsuki_log("akatsuki:   the previous boot stopped by: ");
        akatsuki_log(fail_reason_name((uint64_t)restart_reason));
        if (restart_reason == FAIL_EXIT) {
            akatsuki_log_num(", status=", restart_detail);
        } else {
            akatsuki_log("\n");
        }
    }
    char count_env[48];
    strcpy(count_env, "AKATSUKI_RESTART_COUNT=");
    format_dec(count_env + strlen(count_env), restart_count);
    env_add_text(count_env, strlen(count_env), false);
    i = env_count;

    boot_vector[i++] = 0;
    boot_vector[i++] = AT_PHDR;
    boot_vector[i++] = (size_t)&__ehdr_start + __ehdr_start.e_phoff;
    boot_vector[i++] = AT_PHNUM;
    boot_vector[i++] = __ehdr_start.e_phnum;
    boot_vector[i++] = AT_PHENT;
    boot_vector[i++] = __ehdr_start.e_phentsize;
    boot_vector[i++] = AT_PAGESZ;
    boot_vector[i++] = 4096;
    boot_vector[i++] = AT_RANDOM;
    boot_vector[i++] = (size_t)at_random;
    boot_vector[i++] = AT_NULL;
    boot_vector[i++] = 0;
    __init_libc((char **)boot_vector, "ruby");
    akatsuki_log("akatsuki: libc initialized\n");

    for (void (**f)(void) = __akatsuki_init_array_start; f < __akatsuki_init_array_end; f++) {
        (*f)();
    }

    akatsuki_threads_init_main();
    sched_init();
    sched_start();
    akatsuki_log("akatsuki: scheduler started\n");
    net_init(); /* initialize lwIP and start DHCP (results arrive via notifications) */

    /*
     * Ruby's main thread runs on a stack taken from the heap (2MiB pages) (2026-12-24).
     * On the stack Microkit provides to the PD (0x7fff_ffff_xxxx, 4KiB pages), the speed of the same work varied by up to 2x
     * depending on the stack position (depth) (json in bench/micro: shifting the stack by 0-8192 bytes before
     * starting Ruby varied it between 21 and 44 ms). Other threads (Puma etc.) already run on stacks musl takes from
     * the heap
     */
    long st = sys_mmap(0, AKATSUKI_STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (st < 0) {
        akatsuki_panic("akatsuki: could not allocate the main thread's stack");
    }
    akatsuki_stack_bottom = (uintptr_t)st;
    akatsuki_stack_top = (uintptr_t)st + AKATSUKI_STACK_SIZE;
    akatsuki_threads_init_main(); /* update the stack range scanned by CRuby's GC (musl's struct pthread) to the new one */
    __asm__ __volatile__("mov %0, %%rsp\n\t"
                         "call *%1\n\t"
                         "ud2"
                         :
                         : "r"(akatsuki_stack_top), "r"(ruby_main_on_heap_stack)
                         : "memory");
    __builtin_unreachable();
}

/*
 * Ruby has finished (returned from ruby_main, or exit_group). Just as a container stops when its process ends in Docker,
 * tell the power PD. The power PD powers off or reboots according to the state and the policy (AKATSUKI_RESTART).
 * With AKATSUKI_EXIT_ACTION=halt it is not told (stays stopped; for inspecting logs)
 */
void akatsuki_finish(int status)
{
    akatsuki_watchdog_disarm(); /* no Ruby threads run anymore */
    akatsuki_log_num("akatsuki: ruby finished, status=", status);
    akatsuki_log_num("akatsuki: heap in use at exit, KiB=", (long)(akatsuki_mem_pages_in_use() * 4));
    akatsuki_log_num("akatsuki: heap peak, KiB=", (long)(akatsuki_mem_peak_pages() * 4));
    const char *memstat = boot_getenv("AKATSUKI_MEMSTAT");
    if (memstat && strcmp(memstat, "1") == 0) {
        akatsuki_jemalloc_report();
        akatsuki_mem_report();
    }
    const char *fstrace = boot_getenv("AKATSUKI_FSTRACE");
    if (fstrace && strcmp(fstrace, "1") == 0) {
        fs_trace_report();
    }
    akatsuki_log_num("akatsuki: thread switches=", (long)sched_switch_count());
    akatsuki_log_num("akatsuki:   preempted (through the preemptor)=", (long)sched_slow_switch_count());
    akatsuki_log_num("akatsuki:   yielded, next one resumed by the preemptor=", (long)sched_resume_switch_count());
    akatsuki_log_num("akatsuki:   idle waits=", (long)sched_idle_wait_count());
    sched_profile_dump();
    net_trace_report(); /* with AKATSUKI_NET_TRACE=1 (net.c) */
    const char *stats = boot_getenv("AKATSUKI_SYSCALL_STATS");
    if (stats && strcmp(stats, "1") == 0) {
        extern void akatsuki_syscall_stats_log(void); /* vsyscall.c */
        akatsuki_syscall_stats_log();
    }

    const char *action = boot_getenv("AKATSUKI_EXIT_ACTION");
    if (action && strcmp(action, "halt") == 0) {
        akatsuki_log("akatsuki: halted (AKATSUKI_EXIT_ACTION=halt)\n");
    } else {
        akatsuki_power_exit(status);
    }
    akatsuki_halt();
}

void notified(unsigned int ch)
{
    (void)ch;
}
