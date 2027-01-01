/*
 * Initializes CRuby and loads the app's startup steps (/akatsuki/entry.rb in the archive)
 *
 * CRuby is initialized without going through the ruby command, so things that only the command's startup
 * (process_options and gem_prelude in ruby.c) sets up are supplied here (docs/spec.md Q-23):
 *   - $0 (ruby_script)
 *   - RUBY_DESCRIPTION
 *   - $LOAD_PATH (the standard library is in /lib) and loading RubyGems
 *
 * App-specific steps go in entry.rb, which the build tool generates from the Dockerfile's ENTRYPOINT and CMD
 * (lib/akatsuki/entry.rb).
 */
#include <ruby.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include "jit.h"

/* CRuby's YJIT (yjit/src/yjit.rs). Absent in CRuby built without YJIT, so it is a weak reference */
extern void rb_yjit_init_builtin_cmes(void) __attribute__((weak));
extern void rb_yjit_init(bool yjit_enabled) __attribute__((weak));
extern bool rb_yjit_parse_option(const char *s) __attribute__((weak));

#define ENTRY_SCRIPT "/akatsuki/entry.rb"
/* Default upper limit (seconds) on waiting for NTP. Can be changed with the AKATSUKI_CLOCK_WAIT environment variable
 * (0 means no wait) */
#define CLOCK_WAIT_DEFAULT_SEC 30
/* Default upper limit (seconds) on waiting for DHCP. Can be changed with the AKATSUKI_NETWORK_WAIT environment
 * variable (0 means no wait) */
#define NETWORK_WAIT_DEFAULT_SEC 120

bool akatsuki_clock_synchronized(void); /* services.c */
bool akatsuki_network_up(void);         /* net.c */

static void trace(const char *message)
{
    printf("%s\n", message);
    fflush(stdout);
}

/* Replacement for the ruby command's startup (standard library location and RubyGems) */
static const char prelude[] =
    "$stdout.sync = true\n"
    "Object.const_set(:RUBY_DESCRIPTION,\n"
    "  \"ruby #{RUBY_VERSION} (#{RUBY_RELEASE_DATE} revision #{RUBY_REVISION}) [#{RUBY_PLATFORM}]\") unless defined?(RUBY_DESCRIPTION)\n"
    /* Ruby 4.0's Ruby::DESCRIPTION (normally Init_ruby_description defines it together with RUBY_DESCRIPTION).
     * RubyVM::YJIT.enable removes both and redefines them with +YJIT added, so without it a NameError occurs */
    "Ruby.const_set(:DESCRIPTION, RUBY_DESCRIPTION) if defined?(Ruby) && !Ruby.const_defined?(:DESCRIPTION, false)\n"
    "$LOAD_PATH.unshift '/lib'\n"
    "require 'rubygems'\n";

static double monotonic_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/*
 * Before starting the app, wait to receive an address via DHCP. A Docker container's app starts after the network
 * is up, so apps may assume they can connect to databases etc. from the start (Rails connects to the database
 * with db:prepare at startup). Previously there was only the NTP wait (30 seconds), so if several DHCP answers did
 * not arrive (lwIP retransmits at intervals of 2, 4, 8, 16 seconds...), Rails started without a network and hung
 * (once in test-db on Cloud Hypervisor). If nothing is received by the limit, proceed without a network
 */
static void wait_for_network(void)
{
    const char *env = getenv("AKATSUKI_NETWORK_WAIT");
    long limit = env ? strtol(env, NULL, 10) : NETWORK_WAIT_DEFAULT_SEC;
    if (limit <= 0 || akatsuki_network_up()) {
        return;
    }
    printf("akatsuki: waiting for DHCP before starting the app (up to %ld s)\n", limit);
    fflush(stdout);
    double t0 = monotonic_sec();
    while (!akatsuki_network_up() && monotonic_sec() - t0 < (double)limit) {
        struct timespec ts = { 0, 100 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    if (akatsuki_network_up()) {
        printf("akatsuki: network up after waiting %.1f s\n", monotonic_sec() - t0);
    } else {
        printf("akatsuki: no DHCP answer within %ld s; starting without the network\n", limit);
    }
    fflush(stdout);
}

/*
 * Before starting the app, wait for the wall clock to be set via NTP. A Docker container has the host's correct time
 * from the moment it starts, so apps may assume the time is correct from the start (Rails stops if a migration's timestamp
 * is more than a day ahead of "now"). The RTC time may be off (make test skews it on purpose).
 * NTP starts after DHCP and proceeds in parallel with CRuby initialization. On KVM initialization is fast, so without
 * waiting it would not be in time. If there is no answer by the limit, proceed with the RTC time (so it can boot in
 * environments without a network)
 */
static void wait_for_clock(void)
{
    const char *env = getenv("AKATSUKI_CLOCK_WAIT");
    long limit = env ? strtol(env, NULL, 10) : CLOCK_WAIT_DEFAULT_SEC;
    /* Without a network, NTP will not answer (do not wait further after wait_for_network has given up) */
    if (limit <= 0 || akatsuki_clock_synchronized() || !akatsuki_network_up()) {
        return;
    }
    printf("akatsuki: waiting for NTP before starting the app (up to %ld s)\n", limit);
    double t0 = monotonic_sec();
    while (!akatsuki_clock_synchronized() && monotonic_sec() - t0 < (double)limit) {
        /* Return to the scheduler (network processing proceeds) */
        struct timespec ts = { 0, 100 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    if (akatsuki_clock_synchronized()) {
        printf("akatsuki: clock synchronized after waiting %.1f s\n", monotonic_sec() - t0);
    } else {
        printf("akatsuki: NTP did not answer within %ld s; starting with the RTC time\n", limit);
    }
    fflush(stdout);
}

/*
 * Watchdog (restart.h): the Ruby thread akatsuki-watchdog increments heartbeat every second, and the preemptor watches it.
 * This thread takes the GVL before incrementing, so it stops when Ruby threads cannot run (a C infinite loop holding
 * the GVL, an infinite loop inside a no-switch section, a scheduler deadlock).
 * If it stops for the configured time (AKATSUKI_WATCHDOG_TIMEOUT seconds; default 60; 0 disables it), the power PD reboots
 */
extern long akatsuki_watchdog_timeout_sec; /* crt.c */
void akatsuki_watchdog_arm(long timeout_sec);
void akatsuki_watchdog_beat(void);

static VALUE watchdog_thread(void *arg)
{
    (void)arg;
    for (;;) {
        akatsuki_watchdog_beat();
        rb_thread_wait_for((struct timeval){ 1, 0 });
    }
    return Qnil;
}

static void start_watchdog(void)
{
    if (akatsuki_watchdog_timeout_sec <= 0) {
        trace("akatsuki: watchdog disabled (AKATSUKI_WATCHDOG_TIMEOUT=0)");
        return;
    }
    VALUE th = rb_thread_create(watchdog_thread, NULL);
    rb_funcall(th, rb_intern("name="), 1, rb_str_new_cstr("akatsuki-watchdog"));
    akatsuki_watchdog_arm(akatsuki_watchdog_timeout_sec);
    printf("akatsuki: watchdog: restarting if Ruby threads cannot run for %ld s\n", akatsuki_watchdog_timeout_sec);
    fflush(stdout);
}

/*
 * For tests (AKATSUKI_TEST_FAULT): cause a failure only on the first boot (AKATSUKI_RESTART_COUNT=0).
 * After the reboot it boots normally, so recovery from failures can be confirmed (integration/restart-test.sh).
 *   segv:  invalid memory access (a CPU exception; reaches the preemptor's fault handler)
 *   abort: abort() (the same way CRuby's rb_bug ends)
 *   hang:  infinite loop in C while holding the GVL (watchdog)
 *   panic: fatal error in glue code (same as an lwIP assertion failure)
 *   exit:  exit 3 (exits with a nonzero status). Reported via the return value
 *   oom:   exhaust memory (before that, also confirm that one oversized allocation ends with just a NoMemoryError)
 */
void akatsuki_panic(const char *message);

static bool test_fault(int *state)
{
    const char *fault = getenv("AKATSUKI_TEST_FAULT");
    const char *count = getenv("AKATSUKI_RESTART_COUNT");
    if (!fault || !*fault || (count && strcmp(count, "0") != 0)) {
        return false;
    }
    printf("akatsuki: test: injecting a failure (AKATSUKI_TEST_FAULT=%s)\n", fault);
    fflush(stdout);
    if (strcmp(fault, "segv") == 0) {
        *(volatile int *)16 = 1;
    } else if (strcmp(fault, "abort") == 0) {
        abort();
    } else if (strcmp(fault, "hang") == 0) {
        rb_thread_wait_for((struct timeval){ 2, 0 }); /* wait for the watchdog thread to start running */
        for (;;) {
            __asm__ __volatile__("pause");
        }
    } else if (strcmp(fault, "panic") == 0) {
        akatsuki_panic("test (AKATSUKI_TEST_FAULT=panic)");
    } else if (strcmp(fault, "exit") == 0) {
        rb_eval_string_protect("exit 3", state);
        return true;
    } else if (strcmp(fault, "oom") == 0) {
        /* Allocating 120MiB at a time raises NoMemoryError as one oversized allocation once free space drops below 120MiB
         * (no reboot). Then using up memory 1MiB at a time reboots due to memory exhaustion (out_of_memory in mem.c) */
        rb_eval_string_protect(
            "big = []\n"
            "begin\n"
            "  loop { big << ('x' * (120 << 20)) }\n"
            "rescue NoMemoryError\n"
            "  puts \"akatsuki: test: NoMemoryError for a single oversize request after #{big.size} big strings\"\n"
            "end\n"
            "small = []\n"
            "loop { small << ('x' * (1 << 20)) }\n",
            state);
        return true;
    }
    printf("akatsuki: test: unknown AKATSUKI_TEST_FAULT, ignored\n");
    return false;
}

/* Turns the result of rb_eval_string_protect into the process exit status (same idea as ruby_cleanup in the ruby command):
 * no exception = 0, SystemExit = its status, any other exception = 1 */
static int exit_status(int state)
{
    if (state == 0) {
        return 0;
    }
    VALUE err = rb_errinfo();
    if (rb_obj_is_kind_of(err, rb_eSystemExit)) {
        return NUM2INT(rb_attr_get(err, rb_intern("status")));
    }
    trace("ruby exception in " ENTRY_SCRIPT);
    rb_p(err);
    return 1;
}

int akatsuki_ruby_main(void)
{
    int state = 0;

    /* Record the top of the stack before Ruby allocates anything (it becomes the range scanned by the GC) */
    RUBY_INIT_STACK;

    /* Like the ruby command's main, pass the arguments before ruby_init. This sets origarg so that Ruby code can
     * assign to $0 (otherwise set_arg0 in ruby.c prints "$0 not initialized").
     * setproctitle, called on assignment, does nothing because no area to rewrite is provided */
    static char arg0[] = ENTRY_SCRIPT;
    static char *argv_storage[] = { arg0, NULL };
    int argc = 1;
    char **argv = argv_storage;
    ruby_sysinit(&argc, &argv);

    trace("CRuby initialize");
    ruby_init();
    /* Read the GC configuration environment variables (RUBY_GC_HEAP_*, RUBY_GC_MALLOC_LIMIT*, etc.). Normally the
     * ruby command's startup (process_options in ruby.c) calls this after ruby_init and before loading anything. It
     * was not called until 2026-12-27, so RUBY_GC_* settings that work in Docker had no effect in Akatsuki */
    extern void ruby_gc_set_params(void);
    ruby_gc_set_params();

    /* Register the statically linked encodings and extensions, and load the core parts written in Ruby */
    extern void Init_enc(void);
    Init_enc();
    /* Instead of CRuby's Init_ext (extinit.c), register the gem C extensions (versions in Gemfile.lock) and
     * the CRuby extensions not replaced by gem versions (exts.c) */
    extern void akatsuki_init_exts(void);
    akatsuki_init_exts();
    extern void rb_call_builtin_inits(void);
    rb_call_builtin_inits();
    /* Table of C methods for which YJIT generates special machine code. Normally the ruby command's startup
     * (ruby_opt_init in ruby.c) builds it before the prelude. Without it, YJIT panics when compiling calls to C
     * methods after RubyVM::YJIT.enable */
    if (rb_yjit_init_builtin_cmes) {
        rb_yjit_init_builtin_cmes();
    }
    /* M:N thread settings (RUBY_MN_THREADS, RUBY_MAX_CPU). Normally called by the ruby command's startup
     * (process_options in ruby.c). CRuby initializes the scheduler with M:N threads enabled, and this resets the main
     * Ractor as RUBY_MN_THREADS specifies (disabled by default). Without this call, CRuby built with epoll requests
     * the M:N stack area (512MiB) on the first Thread.new, is refused and stops (2026-12-24) */
    extern void ruby_mn_threads_params(void);
    ruby_mn_threads_params();
    trace("ruby_init done");

    /* Initial value of $0 ($PROGRAM_NAME). Normally set by the ruby command's startup (ruby_process_options).
     * entry.rb may reassign $0 to match the Dockerfile's CMD */
    ruby_script(ENTRY_SCRIPT);

    rb_eval_string_protect(prelude, &state);
    /* YJIT (after the prelude, like ruby_opt_init in ruby.c). Enabled if RUBY_YJIT_ENABLE=1 (same as ruby --yjit).
     * If 0, the app can enable it later with RubyVM::YJIT.enable (Rails' config.yjit) */
    if (state == 0 && rb_yjit_init) {
        /* Match the machine code reservation size to Akatsuki's region (include/jit.h; memory.jit in akatsuki.yaml)
         * (same as ruby --yjit-exec-mem-size=N; YJIT reserves 128MiB by default, and the reservation fails if larger
         * than the region) */
        if (rb_yjit_parse_option) {
            char opt[40];
            snprintf(opt, sizeof(opt), "exec-mem-size=%lu", (unsigned long)(AKATSUKI_JIT_SIZE >> 20));
            rb_yjit_parse_option(opt);
        }
        const char *yjit = getenv("RUBY_YJIT_ENABLE");
        rb_yjit_init(yjit && (strcmp(yjit, "1") == 0 || strcmp(yjit, "true") == 0));
    }
    if (state == 0) {
        wait_for_network();
        wait_for_clock();
        start_watchdog();
        if (!test_fault(&state)) {
            rb_eval_string_protect("load '" ENTRY_SCRIPT "'", &state);
        }
    }
    int status = exit_status(state);

    trace("Finalize CRuby");
    ruby_finalize();
    return status;
}
