/*
 * mmap / munmap
 *
 * Hands out the Microkit memory region heap (meta.py) in pages.
 * Both musl's malloc and CRuby's GC allocate from here (brk always fails).
 *
 * CRuby's GC sometimes mmaps a larger area to get aligned heap pages and then
 * munmaps the excess before and after. So munmap of only part of a range is supported.
 * A per-page in-use flag is kept, and free contiguous pages are searched for from the start.
 */
#include <errno.h>
#include <string.h>
#include <sys/mman.h>
#include "sys.h"
#include "restart.h"
#include "jit.h"
#include "sched_api.h"

#include <stdbool.h>

#ifndef MREMAP_MAYMOVE
#define MREMAP_MAYMOVE 1 /* Linux value (musl defines it only with _GNU_SOURCE) */
#endif
#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000 /* Linux value (musl defines it only with _GNU_SOURCE) */
#endif

#define PAGE_SIZE_ 4096u
#define HEAP_PAGES (AKATSUKI_HEAP_SIZE / PAGE_SIZE_)
#define WORD_PAGES 64u
#define HEAP_WORDS ((HEAP_PAGES + WORD_PAGES - 1) / WORD_PAGES)

uintptr_t heap_vaddr; /* setvar_vaddr of the heap region (meta.py) */

/*
 * Per-page in-use mark (1 bit) and a mark for whether it was ever handed out (dirty). 64 pages are packed into one word, and
 * fully used words are skipped at once (bench/micro: searching bit by bit examined tens of thousands of pages on each
 * mmap after the GC returned heap pages). Pages never handed out are still the heap Microkit zero-filled, so they are
 * not zeroed again
 */
static uint64_t page_used[HEAP_WORDS];
static uint64_t page_dirty[HEAP_WORDS];
static size_t search_hint;
static size_t pages_in_use;
static size_t peak_pages;

static int used(size_t i)
{
    return (page_used[i / WORD_PAGES] >> (i % WORD_PAGES)) & 1;
}

static void set_used(size_t i, int v)
{
    if (v) {
        page_used[i / WORD_PAGES] |= 1ull << (i % WORD_PAGES);
        page_dirty[i / WORD_PAGES] |= 1ull << (i % WORD_PAGES);
    } else {
        page_used[i / WORD_PAGES] &= ~(1ull << (i % WORD_PAGES));
    }
}

static int dirty(size_t i)
{
    return (page_dirty[i / WORD_PAGES] >> (i % WORD_PAGES)) & 1;
}

/*
 * Record of who took heap pages (for measurement; 2026-12-25). Each page holds the number of its taker (index into memstat),
 * and for each taker the current page count and the page count at peak heap usage are counted. A taker is the address that
 * called mmap (runtime.mk links ruby.elf with --wrap=mmap and __wrap_mmap records it; jemalloc, CRuby, etc.), or one
 * of these kinds: thread stacks (akatsuki_mmap_stack in thread.c), musl's malloc (MAP_UNINITIALIZED), file mappings,
 * and others (Ruby's main stack, etc.). With AKATSUKI_MEMSTAT=1, shown at exit (akatsuki_mem_report)
 */
#define MEMSTAT_MAX 64
#define MEMSTAT_OTHER 0
#define MEMSTAT_STACK 1
#define MEMSTAT_LIBC 2
#define MEMSTAT_FILE 3
#define MEMSTAT_FIRST_CALLER 4
struct memstat {
    uintptr_t caller; /* address that called mmap (MEMSTAT_FIRST_CALLER and later) */
    size_t pages;     /* current page count */
    size_t at_peak;   /* page count at peak heap usage */
    size_t calls;     /* number of allocations */
    size_t largest;   /* largest page count taken at once */
    size_t frees;     /* number of frees (munmap; partial frees count too) */
    size_t freed;     /* total pages freed */
};
static struct memstat memstat[MEMSTAT_MAX];
static size_t memstat_used = MEMSTAT_FIRST_CALLER;
static uint8_t page_tag[HEAP_PAGES];
static uintptr_t mmap_caller;        /* set by __wrap_mmap only during sys_mmap */
static int mmap_tag_override = -1;   /* when sys_mremap moves a region, it inherits the original owner */

static int memstat_tag_for_caller(uintptr_t caller)
{
    for (size_t i = MEMSTAT_FIRST_CALLER; i < memstat_used; i++) {
        if (memstat[i].caller == caller) {
            return (int)i;
        }
    }
    if (memstat_used == MEMSTAT_MAX) {
        return MEMSTAT_OTHER;
    }
    memstat[memstat_used].caller = caller;
    return (int)memstat_used++;
}

static void memstat_note_peak(void)
{
    for (size_t i = 0; i < memstat_used; i++) {
        memstat[i].at_peak = memstat[i].pages;
    }
}

static void memstat_take(size_t first, size_t n, int tag)
{
    for (size_t i = 0; i < n; i++) {
        page_tag[first + i] = (uint8_t)tag;
    }
    memstat[tag].pages += n;
    memstat[tag].calls++;
    if (n > memstat[tag].largest) {
        memstat[tag].largest = n;
    }
}

/* mmap from CRuby, jemalloc, etc. (--wrap=mmap in runtime.mk). Records the calling address, then calls musl's mmap */
void *__real_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off);
void *__wrap_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off)
{
    sched_critical_enter(); /* so mmap_caller is not confused with another thread's mmap (nestable) */
    mmap_caller = (uintptr_t)__builtin_return_address(0);
    void *p = __real_mmap(addr, len, prot, flags, fd, off);
    mmap_caller = 0;
    sched_critical_exit();
    return p;
}

void akatsuki_mem_init(void)
{
    memset(page_used, 0, sizeof(page_used));
    memset(page_dirty, 0, sizeof(page_dirty));
    search_hint = 0;
}

/* Finds n free pages between start and just before limit, whose first address is a multiple of align pages. -1 if none */
static long find_run_in(size_t start, size_t limit, size_t n, size_t align)
{
    size_t i = start;
    while (i < limit) {
        /* Skip used pages (fully used words at once) */
        if (i % WORD_PAGES == 0 && i + WORD_PAGES <= limit && page_used[i / WORD_PAGES] == ~0ull) {
            i += WORD_PAGES;
            continue;
        }
        if (used(i)) {
            i++;
            continue;
        }
        /* Find the end of the free run (fully free words at once) */
        size_t a = i;
        while (i < limit) {
            if (i % WORD_PAGES == 0 && i + WORD_PAGES <= limit && page_used[i / WORD_PAGES] == 0) {
                i += WORD_PAGES;
                continue;
            }
            if (used(i)) {
                break;
            }
            i++;
        }
        size_t s = (a + align - 1) / align * align;
        if (s + n <= i) {
            return (long)s;
        }
    }
    return -1;
}

/*
 * Number of pages to align the start address to (2026-12-26). If the size is a multiple of 64KiB, hand out from a
 * 64KiB-aligned address; if a multiple of 2MiB, from a 2MiB-aligned one (boundary-sensitive allocations come in
 * multiples of that size. Aligning non-multiples too increased the gaps before boundaries and caused fragmentation).
 * When jemalloc wants a boundary-aligned region (CRuby GC pages are 64KiB-aligned), it first mmaps the needed size, and if
 * not aligned, retakes a larger one and munmaps the excess before and after. Akatsuki's mmap ignores address hints
 * and hands out free space, so retaking and freeing the excess repeated and fragmented the heap
 */
static size_t run_align(size_t n)
{
    const size_t big = (2u << 20) / PAGE_SIZE_, mid = (64u << 10) / PAGE_SIZE_;
    if (n % big == 0) {
        return big;
    }
    if (n % mid == 0) {
        return mid;
    }
    return 1;
}

/*
 * Finds n free pages starting from the first free spot (first-fit; 2026-12-26). -1 if none.
 * Searching from where the last search ended (next-fit) does not fill gaps left behind (e.g. before 64KiB boundaries)
 * and fragments the heap. search_hint is used to skip the fully used part at the start (there is no free space
 * before it)
 */
static long find_run(size_t n)
{
    return find_run_in(search_hint, HEAP_PAGES, n, run_align(n));
}

/*
 * Finds n free pages from the back end of the heap (file mappings; sys_mmap). -1 if none.
 * File mappings (CRuby's parser Prism mmaps and reads a file on every require and returns it right away; about 7,000 times
 * during Mastodon boot) are short-lived. Taking them from the front left file-sized holes between long-lived
 * allocations (jemalloc, GC), fragmenting the heap (2026-12-26, measured on Mastodon: with a 400MiB
 * heap, 42MiB free was split into 1,595 pieces, the largest 80KiB). Take them from the back end so they do not mix
 * with long-lived allocations
 */
static long find_run_top(size_t n)
{
    size_t run = 0;
    for (size_t i = HEAP_PAGES; i > 0;) {
        /* At word boundaries, skip fully used words and count fully free words at once */
        if (i % WORD_PAGES == 0 && i >= WORD_PAGES) {
            uint64_t w = page_used[i / WORD_PAGES - 1];
            if (w == ~0ull) {
                run = 0;
                i -= WORD_PAGES;
                continue;
            }
            if (w == 0) {
                if (run + WORD_PAGES >= n) {
                    return (long)(i - (n - run));
                }
                run += WORD_PAGES;
                i -= WORD_PAGES;
                continue;
            }
        }
        i--;
        if (used(i)) {
            run = 0;
        } else if (++run == n) {
            return (long)i;
        }
    }
    return -1;
}

/*
 * Could not allocate n pages from the heap (docs/spec.md §11.5). Just as a Docker container that hits its memory limit is
 * killed by the OOM killer and restarted by the restart policy, reboot here (power PD; FAIL_OOM in restart.h).
 * On Linux, too, Ruby's GC is not invoked before the OOM killer, so no retry after GC is attempted.
 * However, if there is enough free space (1/8 of the heap or more) and a single allocation is larger than the free
 * space, only that allocation fails (Ruby raises NoMemoryError and Puma fails only that request; same as an oversized
 * allocation failing on Linux), so that one oversized request does not stop the whole server
 */
/* How free space is scattered (input for judging exhaustion; printed by out_of_memory): number of free runs and pages
 * in the largest */
static void free_runs(size_t *count, size_t *largest)
{
    size_t run = 0;
    *count = 0;
    *largest = 0;
    for (size_t i = 0; i <= HEAP_PAGES; i++) {
        if (i < HEAP_PAGES && !used(i)) {
            run++;
            continue;
        }
        if (run) {
            (*count)++;
            if (run > *largest) {
                *largest = run;
            }
        }
        run = 0;
    }
}

static void out_of_memory(size_t n)
{
    size_t free_pages = HEAP_PAGES - pages_in_use;
    size_t runs, largest;
    free_runs(&runs, &largest);
    akatsuki_log_num("akatsuki: mmap failed, KiB requested=", (long)(n * 4));
    akatsuki_log_num("akatsuki:   heap free, MiB=", (long)((free_pages * PAGE_SIZE_) >> 20));
    akatsuki_log_num("akatsuki:   free runs=", (long)runs);
    akatsuki_log_num("akatsuki:   largest free run, KiB=", (long)(largest * 4));
    akatsuki_mem_report(); /* who has taken how much */
    if (n > free_pages && free_pages >= HEAP_PAGES / 8) {
        akatsuki_log("akatsuki:   a single request larger than the free memory; failing only this request\n");
        return;
    }
    akatsuki_fail(FAIL_OOM, "the heap is exhausted (AKATSUKI_HEAP_SIZE)");
}

/* YJIT machine code region (include/jit.h). Handed out sequentially from the start (YJIT reserves it only once at
 * startup) */
static size_t jit_used;

/* Linux's MAP_UNINITIALIZED (not in musl's headers) */
#define AKATSUKI_MAP_UNINITIALIZED 0x4000000

/* Number of leading pages handed out without zero-filling (nonzero only while akatsuki_mmap_stack calls sys_mmap) */
static size_t zero_skip_pages;

/*
 * Allocation of thread stacks (pthread_create in thread.c; 2026-12-24).
 * Anonymous mmap promises zero-filled memory, so sys_mmap zero-fills pages that were returned once each time it hands
 * them out. Linux zeroes only touched pages, when touched, so most of a barely touched stack is never filled. In
 * Akatsuki, in a server that creates a thread per connection (like Puma), the memset filling the stack (about 1MB)
 * every time was 44% of the time (tcp_connect in bench/micro). Stack contents need not be zero (glibc also
 * reuses stacks without filling them), so only the pages containing the last zero_tail bytes (TLS, struct pthread,
 * thread-specific data; musl assumes these are zero) are filled
 */
void *akatsuki_mmap_stack(size_t len, size_t zero_tail)
{
    size_t n = (len + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    size_t tail = (zero_tail + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    sched_critical_enter();
    zero_skip_pages = tail < n ? n - tail : 0;
    mmap_tag_override = MEMSTAT_STACK;
    long p = sys_mmap(0, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    mmap_tag_override = -1;
    zero_skip_pages = 0;
    sched_critical_exit();
    return p < 0 ? MAP_FAILED : (void *)p;
}

long sys_mmap(uintptr_t addr, size_t len, int prot, int flags, int fd, off_t off)
{
    if (len == 0) {
        return -EINVAL;
    }
    if (flags & MAP_FIXED) {
        return -ENOMEM; /* not supported */
    }
    /*
     * Anonymous PROT_NONE + MAP_FIXED_NOREPLACE reservations are the address range for YJIT machine code
     * (rb_jit_reserve_addr_space in jit.c; searches near its own functions with MAP_FIXED_NOREPLACE). Hand out from
     * the executable region (address hints are ignored; YJIT also handles calls to distant addresses). mimalloc also
     * reserves with PROT_NONE, but without MAP_FIXED_NOREPLACE, so it gets heap (Akatsuki's mprotect does nothing, so
     * it can be used as is)
     */
    if (prot == PROT_NONE && (flags & MAP_ANONYMOUS) && (flags & MAP_FIXED_NOREPLACE)) {
        size_t n = (len + PAGE_SIZE_ - 1) & ~(size_t)(PAGE_SIZE_ - 1);
        if (jit_used + n > AKATSUKI_JIT_SIZE) {
            akatsuki_log_num("akatsuki: JIT memory exhausted, MiB requested=", (long)(len >> 20));
            return -ENOMEM;
        }
        long p = (long)(AKATSUKI_JIT_VADDR + jit_used);
        jit_used += n;
        akatsuki_log_num("akatsuki: JIT memory reserved, MiB=", (long)(n >> 20));
        return p;
    }
    (void)addr;
    size_t n = (len + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    if (len >= 8u * 1024u * 1024u) {
        /* Record CRuby's large reservations (those that assume, as on Linux, that physical memory is assigned only as
         * used) */
        akatsuki_log_num("akatsuki: large mmap request, MiB=", (long)(len >> 20));
    }
    /*
     * Refuse extremely large reservations. The heap has physical memory assigned from the start, so a
     * reservation directly reduces usable memory. CRuby's shape lookup cache (shape_cache in shape.c, 384MiB) is such
     * a case, and if mmap fails it runs without the cache
     */
    if (len > AKATSUKI_MMAP_MAX) {
        akatsuki_log_num("akatsuki: refused large mmap, MiB=", (long)(len >> 20));
        return -ENOMEM;
    }
    bool file_map = !(flags & MAP_ANONYMOUS) && fd >= 0;
    long first = file_map ? find_run_top(n) : find_run(n);
    if (first < 0) {
        out_of_memory(n);
        return -ENOMEM;
    }
    char *p = (char *)(heap_vaddr + (uintptr_t)first * PAGE_SIZE_);
    /*
     * Anonymous mappings promise zero-fill. Only pages handed out and returned before (dirty) are filled. Pages never
     * handed out are still the heap Microkit created, and are zero (consecutive dirty pages are filled together)
     */
    /*
     * With MAP_UNINITIALIZED (same value as Linux), no fill. Akatsuki's musl malloc sets it (malloc'ed memory need not be
     * zero, and calloc fills by itself; the musl steps in cruby/Makefile)
     */
    size_t zero_from = (flags & AKATSUKI_MAP_UNINITIALIZED) ? n : (zero_skip_pages < n ? zero_skip_pages : n);
    for (size_t i = zero_from; i < n;) {
        if (!dirty(first + i)) {
            i++;
            continue;
        }
        size_t j = i;
        while (j < n && dirty(first + j)) {
            j++;
        }
        memset(p + i * PAGE_SIZE_, 0, (j - i) * PAGE_SIZE_);
        i = j;
    }
    for (size_t i = 0; i < n; i++) {
        set_used(first + i, 1);
    }
    /* search_hint is the position "with no free space before it". Advance it by the used amount only when allocating
     * from there */
    if (!file_map && (size_t)first == search_hint) {
        search_hint = first + n;
        while (search_hint < HEAP_PAGES && used(search_hint)) {
            search_hint++;
        }
    }
    int tag = mmap_tag_override >= 0                  ? mmap_tag_override
              : (flags & AKATSUKI_MAP_UNINITIALIZED) ? MEMSTAT_LIBC
              : (!(flags & MAP_ANONYMOUS) && fd >= 0) ? MEMSTAT_FILE
              : mmap_caller                          ? memstat_tag_for_caller(mmap_caller)
                                                     : MEMSTAT_OTHER;
    memstat_take((size_t)first, n, tag);
    pages_in_use += n;
    if (pages_in_use > peak_pages) {
        peak_pages = pages_in_use;
        memstat_note_peak();
    }

    if (!(flags & MAP_ANONYMOUS) && fd >= 0) {
        /* A file mapping just copies the contents (the archive is read-only, so there is no need to share) */
        const char *data;
        size_t size;
        if (fs_lookup_fd(fd, &data, &size) < 0) {
            sys_munmap((uintptr_t)p, len);
            return -EBADF;
        }
        if ((size_t)off < size) {
            size_t copy = size - off;
            if (copy > len) {
                copy = len;
            }
            memcpy(p, data + off, copy);
        }
    }
    return (long)p;
}

long sys_munmap(uintptr_t addr, size_t len)
{
    if (addr >= AKATSUKI_JIT_VADDR && addr < AKATSUKI_JIT_VADDR + AKATSUKI_JIT_SIZE) {
        return 0; /* the YJIT region is never returned (it is reserved only once) */
    }
    if (addr < heap_vaddr || addr >= heap_vaddr + AKATSUKI_HEAP_SIZE || (addr & (PAGE_SIZE_ - 1))) {
        return -EINVAL;
    }
    size_t first = (addr - heap_vaddr) / PAGE_SIZE_;
    size_t n = (len + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    if (first + n > HEAP_PAGES) {
        n = HEAP_PAGES - first;
    }
    int last_tag = -1;
    for (size_t i = 0; i < n; i++) {
        if (used(first + i)) {
            int t = page_tag[first + i];
            set_used(first + i, 0);
            pages_in_use--;
            memstat[t].pages--;
            memstat[t].freed++;
            if (t != last_tag) {
                memstat[t].frees++;
                last_tag = t;
            }
        }
    }
    if (first < search_hint) {
        search_hint = first;
    }
    return 0;
}

/*
 * mremap (2026-12-24. It used to return -ENOMEM, so musl's realloc did a new allocation, copy and free every time)
 *
 * musl's oldmalloc calls mremap(MREMAP_MAYMOVE) when reallocing large chunks taken with mmap. Linux grows them by remapping
 * pages, so no copy happens. The heap is one contiguous mapping and cannot be remapped, but this is done instead:
 *   - shrink: just return the trailing pages
 *   - grow: if the pages right after are free, grow in place (the added part is zero-filled)
 *   - otherwise, with MREMAP_MAYMOVE, take a new location, copy, and return the old one (the same as musl does itself,
 *     but avoids extra work inside malloc)
 */
long sys_mremap(uintptr_t old, size_t old_len, size_t new_len, int flags)
{
    if (old < heap_vaddr || old >= heap_vaddr + AKATSUKI_HEAP_SIZE || (old & (PAGE_SIZE_ - 1)) || new_len == 0) {
        return -EINVAL;
    }
    size_t first = (old - heap_vaddr) / PAGE_SIZE_;
    size_t n_old = (old_len + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    size_t n_new = (new_len + PAGE_SIZE_ - 1) / PAGE_SIZE_;
    if (first + n_old > HEAP_PAGES) {
        return -EINVAL;
    }
    if (n_new <= n_old) {
        if (n_new < n_old) {
            sys_munmap(old + n_new * PAGE_SIZE_, (n_old - n_new) * PAGE_SIZE_);
        }
        return (long)old;
    }
    /* Can it grow in place (the n_new - n_old pages right after are free) */
    bool in_place = first + n_new <= HEAP_PAGES;
    for (size_t i = first + n_old; in_place && i < first + n_new; i++) {
        if (used(i)) {
            in_place = false;
        }
    }
    if (in_place) {
        for (size_t i = first + n_old; i < first + n_new; i++) {
            if (dirty(i)) {
                memset((char *)(heap_vaddr + i * PAGE_SIZE_), 0, PAGE_SIZE_);
            }
            set_used(i, 1);
            page_tag[i] = page_tag[first];
        }
        memstat[page_tag[first]].pages += n_new - n_old;
        pages_in_use += n_new - n_old;
        if (pages_in_use > peak_pages) {
            peak_pages = pages_in_use;
            memstat_note_peak();
        }
        /* search_hint is the position "with no free space before it". Advance only when the grown part starts exactly
         * there */
        if (search_hint == first + n_old) {
            search_hint = first + n_new;
            while (search_hint < HEAP_PAGES && used(search_hint)) {
                search_hint++;
            }
        }
        return (long)old;
    }
    if (!(flags & MREMAP_MAYMOVE)) {
        return -ENOMEM;
    }
    int saved_override = mmap_tag_override;
    mmap_tag_override = page_tag[first]; /* inherit the original owner */
    long p = sys_mmap(0, new_len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    mmap_tag_override = saved_override;
    if (p < 0) {
        return p;
    }
    memcpy((void *)p, (const void *)old, n_old * PAGE_SIZE_);
    sys_munmap(old, n_old * PAGE_SIZE_);
    return p;
}

size_t akatsuki_mem_pages_in_use(void)
{
    return pages_in_use;
}

size_t akatsuki_mem_peak_pages(void)
{
    return peak_pages;
}

/*
 * Shows who has taken heap pages (with AKATSUKI_MEMSTAT=1; called by akatsuki_finish in crt.c).
 * Addresses are within ruby.elf (convert to function names with addr2line -f -e ruby.elf). Sorted by count at peak
 * heap usage, descending
 */
static void memstat_hex(char *buf, uintptr_t v)
{
    static const char digits[] = "0123456789abcdef";
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = 0; i < 16; i++) {
        buf[2 + i] = digits[(v >> ((15 - i) * 4)) & 0xf];
    }
    buf[18] = '\0';
}

/*
 * jemalloc statistics (2026-12-27). Printed only when jemalloc is built with statistics (when --disable-stats is removed
 * from JEMALLOC_OPTS in cruby/native.mk). In normal builds mallctl returns ENOENT, so nothing is printed.
 * mallctl is a weak reference (so it works in builds without jemalloc)
 *   allocated: currently allocated (malloc'ed by Ruby and C libraries and not yet freed, including what awaits GC)
 *   active:    total of pages containing allocations (the difference from allocated is free space inside pages)
 *   metadata:  jemalloc's bookkeeping
 *   mapped:    amount jemalloc has taken with mmap (dirty_decay_ms:-1, so once taken it is never returned)
 *   pdirty:    pages freed and kept empty by jemalloc (used for the next allocations)
 * Called only at exit (crt.c). Not called on exhaustion (out_of_memory), since jemalloc may be calling mmap while
 * holding a lock
 */
extern int mallctl(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) __attribute__((weak));

void akatsuki_jemalloc_report(void)
{
    if (!mallctl) {
        return;
    }
    unsigned long long epoch = 1;
    size_t len = sizeof(epoch);
    mallctl("epoch", &epoch, &len, &epoch, len); /* refresh the statistics */
    static const char *const keys[] = {
        "stats.allocated", "stats.active", "stats.metadata", "stats.resident", "stats.mapped", "stats.retained",
        "stats.arenas.0.small.allocated", "stats.arenas.0.large.allocated",
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        size_t v = 0;
        len = sizeof(v);
        if (mallctl(keys[i], &v, &len, NULL, 0) != 0) {
            return; /* build without statistics */
        }
        akatsuki_log("akatsuki: memstat: jemalloc ");
        akatsuki_log(keys[i]);
        akatsuki_log_num(", KiB=", (long)(v / 1024));
    }
    static const char *const page_keys[] = {"stats.arenas.0.pactive", "stats.arenas.0.pdirty", "stats.arenas.0.pmuzzy"};
    for (size_t i = 0; i < sizeof(page_keys) / sizeof(page_keys[0]); i++) {
        size_t v = 0;
        len = sizeof(v);
        if (mallctl(page_keys[i], &v, &len, NULL, 0) == 0) {
            akatsuki_log("akatsuki: memstat: jemalloc ");
            akatsuki_log(page_keys[i]);
            akatsuki_log_num(", KiB=", (long)(v * 4));
        }
    }
}

void akatsuki_mem_report(void)
{
    static const char *const names[MEMSTAT_FIRST_CALLER] = {"other", "thread-stacks", "musl-malloc", "file-maps"};
    bool done[MEMSTAT_MAX] = {false};
    akatsuki_log_num("akatsuki: memstat: heap peak, KiB=", (long)(peak_pages * 4));
    for (size_t k = 0; k < memstat_used; k++) {
        size_t best = MEMSTAT_MAX;
        for (size_t i = 0; i < memstat_used; i++) {
            if (!done[i] && memstat[i].calls && (best == MEMSTAT_MAX || memstat[i].at_peak > memstat[best].at_peak)) {
                best = i;
            }
        }
        if (best == MEMSTAT_MAX) {
            break;
        }
        done[best] = true;
        char who[24];
        if (best < MEMSTAT_FIRST_CALLER) {
            akatsuki_log("akatsuki: memstat: ");
            akatsuki_log(names[best]);
            akatsuki_log("\n");
        } else {
            memstat_hex(who, memstat[best].caller);
            akatsuki_log("akatsuki: memstat: caller ");
            akatsuki_log(who);
            akatsuki_log("\n");
        }
        akatsuki_log_num("akatsuki: memstat:   at peak, KiB=", (long)(memstat[best].at_peak * 4));
        akatsuki_log_num("akatsuki: memstat:   at exit, KiB=", (long)(memstat[best].pages * 4));
        akatsuki_log_num("akatsuki: memstat:   calls=", (long)memstat[best].calls);
        akatsuki_log_num("akatsuki: memstat:   largest, KiB=", (long)(memstat[best].largest * 4));
        akatsuki_log_num("akatsuki: memstat:   frees=", (long)memstat[best].frees);
        akatsuki_log_num("akatsuki: memstat:   freed, KiB=", (long)(memstat[best].freed * 4));
    }
}
