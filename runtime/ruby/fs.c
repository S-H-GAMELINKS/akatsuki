/*
 * File system (the read-only archive, writable locations and the current directory).
 * Reads from stdin are also passed from here to services.c
 *
 * Read-only part: the embedded CPIO archive (newc format) is used as is.
 * The archive lives in a read-only memory region that Microkit fills from a file (include/archive.h).
 * Entries are files only (find -type f), and names have no leading /.
 * Directories are treated as existing implicitly when "there is a file whose name starts with that name".
 *
 * A Rails app has about 10,000 files, so name lookup uses a hash table (both files and directories).
 * require looks up names not found in each $LOAD_PATH directory many times, so linear search is too slow.
 * Directory listings (getdents64) and paths relative to a directory fd (openat, fstatat) are also
 * handled. zeitwerk (scanning app/), tzinfo (the time zone list) and Dir.glob use them.
 *
 * Writable part (used by bin/rails server): everything under WRITABLE_MOUNTS is handed to the fs PD (fsserver.c).
 * rails server creates tmp/cache etc., and Puma's tmp_restart plugin creates tmp/restart.txt.
 * Like a Docker volume, at boot the archive's contents at that location (.keep etc.) are copied to the fs PD.
 * Calls to the fs PD are made inside a no-switch section (fsclient.c).
 *
 * Current directory: rails server does Dir.chdir(Rails.root). Relative paths are resolved
 * against the current directory, "." and ".." are removed, and then the name is looked up in the archive or the fs PD.
 */
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include "akatsuki_config.h"
#include "archive.h"
#include "fs_protocol.h"
#include "sys.h"
#include "sched_api.h"

/* The archive is a memory region Microkit fills from a file (include/archive.h; ARCHIVE_VADDR in meta.py) */
#define _cpio_archive ((const char *)AKATSUKI_ARCHIVE_VADDR)

#define AT_FDCWD_ (-100)
#define AT_REMOVEDIR_ 0x200
#define AT_EMPTY_PATH_ 0x1000

/* The archive holds the Rails app and gems (Bundler's install location). Mastodon (285 gems plus assets) is about 25,000 */
#define MAX_FILES 65536

/*
 * Writable locations (fs PD). Like names in the archive, no leading /.
 * The app location (AKATSUKI_APP_ROOT) is the Dockerfile's WORKDIR (rails for Rails, opt/mastodon for Mastodon;
 * APP_ROOT in runtime.mk). home is for HOME (/home/rails; crt.c). Bundler warns if it cannot write to the home directory.
 * <app>/storage holds the SQLite database file (storage/production.sqlite3 in config/database.yml)
 */
static const char *const WRITABLE_MOUNTS[] = { AKATSUKI_APP_ROOT "/tmp", AKATSUKI_APP_ROOT "/log",
                                               AKATSUKI_APP_ROOT "/storage", "tmp", "home" };
/* Directories created in the fs PD at boot (inside the writable locations) */
static const char *const INITIAL_DIRS[] = { "home/rails" };
#define NMOUNTS (sizeof(WRITABLE_MOUNTS) / sizeof(WRITABLE_MOUNTS[0]))

struct file_entry {
    const char *name;
    size_t name_len;
    const char *data;
    size_t size;
};

static struct file_entry files[MAX_FILES];
static int nfiles;
/* Archive files that have been opened (for measurement; with AKATSUKI_FSTRACE=1 the list is printed at exit;
 * fs_trace_report). Used to confirm that files removed with exclude in akatsuki.yaml are not used at runtime (2026-12-26) */
static uint8_t file_opened[MAX_FILES / 8];

/* Current directory (no leading /; the root is "") */
static char cwd[FS_PATH_MAX];
/* Paths of fs PD directory fds (used as the base for openat) */
static char wdir_path[MAX_FDS][FS_PATH_MAX];

/*
 * Hash table (open addressing) mapping names to files and directories.
 * A directory name is a prefix of a file name, so the name is borrowed from the file name.
 * index is the index into files for a file, -1 for a directory
 */
#define HASH_SIZE 131072 /* a power of 2; at least twice the total number of files and directories (twice MAX_FILES) */
struct hash_entry {
    const char *name;
    uint32_t len;
    int32_t index;
};
static struct hash_entry table[HASH_SIZE];
static int ndirs;

static uint32_t hash_name(const char *name, size_t len)
{
    uint32_t h = 2166136261u; /* FNV-1a */
    for (size_t i = 0; i < len; i++) {
        h = (h ^ (uint8_t)name[i]) * 16777619u;
    }
    return h;
}

/* Returns the entry if found, otherwise the empty entry where it should be inserted */
static struct hash_entry *hash_slot(const char *name, size_t len)
{
    uint32_t i = hash_name(name, len) & (HASH_SIZE - 1);
    while (table[i].name) {
        if (table[i].len == len && memcmp(table[i].name, name, len) == 0) {
            return &table[i];
        }
        i = (i + 1) & (HASH_SIZE - 1);
    }
    return &table[i];
}

static void hash_add_file(int index)
{
    const struct file_entry *f = &files[index];
    struct hash_entry *e = hash_slot(f->name, f->name_len);
    e->name = f->name;
    e->len = f->name_len;
    e->index = index;
    /* Register all parent directories (a and a/b for a/b/c.rb) */
    for (size_t n = f->name_len; n > 0; n--) {
        if (f->name[n - 1] != '/') {
            continue;
        }
        struct hash_entry *d = hash_slot(f->name, n - 1);
        if (d->name) {
            break; /* everything above is already registered */
        }
        d->name = f->name;
        d->len = n - 1;
        d->index = -1;
        ndirs++;
    }
}

static unsigned long hex8(const char *p)
{
    unsigned long v = 0;
    for (int i = 0; i < 8; i++) {
        char c = p[i];
        v <<= 4;
        if (c >= '0' && c <= '9') {
            v |= c - '0';
        } else if (c >= 'a' && c <= 'f') {
            v |= c - 'a' + 10;
        } else if (c >= 'A' && c <= 'F') {
            v |= c - 'A' + 10;
        }
    }
    return v;
}

/* ---- Writable locations (fs PD) ---- */

static bool is_writable(const char *name, size_t len)
{
    for (size_t i = 0; i < NMOUNTS; i++) {
        size_t m = strlen(WRITABLE_MOUNTS[i]);
        if (len >= m && memcmp(name, WRITABLE_MOUNTS[i], m) == 0 && (len == m || name[m] == '/')) {
            return true;
        }
    }
    return false;
}

/* Starts a request (enters a no-switch section and returns the shared memory). Ended by req_end */
static struct fs_shared *req_begin(void)
{
    sched_critical_enter();
    struct fs_shared *s = fsc_shared();
    s->node = FS_NODE_NONE;
    s->flags = 0;
    s->mode = 0;
    s->offset = 0;
    s->length = 0;
    s->path[0] = '\0';
    s->path2[0] = '\0';
    return s;
}

static void req_end(void)
{
    sched_critical_exit();
}

static void set_path(char *dst, const char *name)
{
    size_t n = strlen(name);
    if (n >= FS_PATH_MAX) {
        n = FS_PATH_MAX - 1;
    }
    memcpy(dst, name, n);
    dst[n] = '\0';
}

/* Requests that pass only a path (mkdir, rmdir, unlink, utimes) */
static long wfs_path_op(uint32_t op, const char *name, uint32_t mode)
{
    struct fs_shared *s = req_begin();
    set_path(s->path, name);
    s->mode = mode;
    long r = (long)fsc_call(op);
    req_end();
    return r;
}

static void fill_wstat(struct stat *st, const struct fs_stat *f)
{
    memset(st, 0, sizeof(*st));
    st->st_dev = 2;
    st->st_ino = f->node + 1;
    st->st_mode = f->type | f->perm;
    st->st_nlink = 1;
    st->st_size = f->size;
    st->st_blksize = 4096;
    st->st_blocks = (f->size + 511) / 512;
    st->st_mtim.tv_sec = f->mtime_sec;
    st->st_mtim.tv_nsec = f->mtime_nsec;
    st->st_atim = st->st_mtim;
    st->st_ctim = st->st_mtim;
}

/* stat by either name (path) or node */
static long wfs_stat(const char *name, uint64_t node, struct stat *st)
{
    struct fs_shared *s = req_begin();
    if (name) {
        set_path(s->path, name);
    }
    s->node = node;
    long r = (long)fsc_call(FS_OP_STAT);
    struct fs_stat f = s->st;
    req_end();
    if (r == 0) {
        fill_wstat(st, &f);
    }
    return r;
}

/* Create all intermediate directories in name (and name itself if last is true) */
static void wfs_mkdirs(const char *name, bool last)
{
    char buf[FS_PATH_MAX];
    size_t n = strlen(name);
    for (size_t i = 1; i <= n && i < FS_PATH_MAX; i++) {
        if ((i == n && last) || name[i] == '/') {
            memcpy(buf, name, i);
            buf[i] = '\0';
            wfs_path_op(FS_OP_MKDIR, buf, 0755); /* -EEXIST if it already exists; ignored */
        }
    }
}

static long wfs_write_at(uint64_t node, const void *buf, size_t count, uint64_t offset)
{
    size_t total = 0;
    while (total < count) {
        size_t chunk = count - total;
        if (chunk > FS_DATA_MAX) {
            chunk = FS_DATA_MAX;
        }
        struct fs_shared *s = req_begin();
        s->node = node;
        s->offset = offset + total;
        s->length = chunk;
        memcpy(s->data, (const char *)buf + total, chunk);
        long r = (long)fsc_call(FS_OP_WRITE);
        req_end();
        if (r < 0) {
            return total ? (long)total : r;
        }
        total += (size_t)r;
    }
    return (long)total;
}

static long wfs_read_at(uint64_t node, void *buf, size_t count, uint64_t offset)
{
    size_t total = 0;
    while (total < count) {
        size_t chunk = count - total;
        if (chunk > FS_DATA_MAX) {
            chunk = FS_DATA_MAX;
        }
        struct fs_shared *s = req_begin();
        s->node = node;
        s->offset = offset + total;
        s->length = chunk;
        long r = (long)fsc_call(FS_OP_READ);
        if (r > 0) {
            memcpy((char *)buf + total, s->data, (size_t)r);
        }
        req_end();
        if (r < 0) {
            return total ? (long)total : r;
        }
        total += (size_t)r;
        if ((size_t)r < chunk) {
            break; /* end of file */
        }
    }
    return (long)total;
}

/* At boot, create the writable locations and copy the archive's contents at those locations */
static void wfs_init(void)
{
    for (size_t i = 0; i < NMOUNTS; i++) {
        wfs_mkdirs(WRITABLE_MOUNTS[i], true);
    }
    for (size_t i = 0; i < sizeof(INITIAL_DIRS) / sizeof(INITIAL_DIRS[0]); i++) {
        wfs_mkdirs(INITIAL_DIRS[i], true);
    }
    int copied = 0;
    for (int i = 0; i < nfiles; i++) {
        const struct file_entry *f = &files[i];
        if (!is_writable(f->name, f->name_len) || f->name_len >= FS_PATH_MAX) {
            continue;
        }
        char name[FS_PATH_MAX];
        memcpy(name, f->name, f->name_len);
        name[f->name_len] = '\0';
        wfs_mkdirs(name, false);
        struct fs_shared *s = req_begin();
        set_path(s->path, name);
        s->flags = O_CREAT | O_TRUNC;
        s->mode = 0644;
        long node = (long)fsc_call(FS_OP_OPEN);
        req_end();
        if (node >= 0 && f->size > 0) {
            wfs_write_at((uint64_t)node, f->data, f->size, 0);
        }
        copied++;
    }
    akatsuki_log_num("akatsuki: writable files copied to the fs PD=", copied);
}

void fs_init(void)
{
    const char *p = _cpio_archive;
    const char *end = _cpio_archive + AKATSUKI_ARCHIVE_MAX; /* in practice it ends with TRAILER!!! */
    long dropped = 0;

    while (p + 110 <= end && memcmp(p, "070701", 6) == 0) {
        unsigned long filesize = hex8(p + 54);
        unsigned long namesize = hex8(p + 94);
        const char *name = p + 110;
        const char *data = name + namesize;
        data += (-(uintptr_t)(data - _cpio_archive)) & 3;
        if (namesize >= 11 && memcmp(name, "TRAILER!!!", 10) == 0) {
            break;
        }
        if (nfiles < MAX_FILES) {
            files[nfiles].name = name;
            files[nfiles].name_len = namesize - 1; /* excluding the trailing NUL */
            files[nfiles].data = data;
            files[nfiles].size = filesize;
            nfiles++;
        } else {
            dropped++;
        }
        p = data + filesize;
        p += (-(uintptr_t)(p - _cpio_archive)) & 3;
    }
    for (int i = 0; i < nfiles; i++) {
        hash_add_file(i);
    }
    akatsuki_log_num("akatsuki: files in archive=", nfiles);
    akatsuki_log_num("akatsuki: directories in archive=", ndirs);
    if (dropped) {
        /* Dropped files are invisible (require raises LoadError, etc.). Raise MAX_FILES */
        akatsuki_log_num("akatsuki: ERROR: too many files in the archive; not visible (raise MAX_FILES in fs.c)=", dropped);
    }
    wfs_init();
}

/* ---- Paths ---- */

/*
 * Normalizes a path. Removes the leading "/", collapses "//" and ".", and goes up one level on ".." (never above the root)
 */
static size_t normalize(const char *path, char *out, size_t cap)
{
    size_t n = 0;
    const char *p = path;
    while (*p) {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *c = p;
        while (*p && *p != '/') {
            p++;
        }
        size_t clen = (size_t)(p - c);
        if (clen == 1 && c[0] == '.') {
            continue;
        }
        if (clen == 2 && c[0] == '.' && c[1] == '.') {
            while (n > 0 && out[n - 1] != '/') {
                n--;
            }
            if (n > 0) {
                n--; /* the "/" separator */
            }
            continue;
        }
        if (n > 0 && n < cap) {
            out[n++] = '/';
        }
        for (size_t i = 0; i < clen && n < cap; i++) {
            out[n++] = c[i];
        }
    }
    if (n >= cap) {
        n = cap - 1;
    }
    out[n] = '\0';
    return n;
}

static const struct file_entry *find_file(const char *name, size_t len)
{
    const struct hash_entry *e = hash_slot(name, len);
    return e->name && e->index >= 0 ? &files[e->index] : NULL;
}

/* If it is a directory, returns its name (borrowed from the start of a file name in the archive). The root is "" */
static const char *find_dir(const char *name, size_t len)
{
    if (len == 0) {
        return "";
    }
    const struct hash_entry *e = hash_slot(name, len);
    return e->name && e->index < 0 ? e->name : NULL;
}

static int is_dir(const char *name, size_t len)
{
    return find_dir(name, len) != NULL;
}

/*
 * Builds a normalized name from dirfd and path. If path is relative, it is resolved against dirfd (the current directory
 * for AT_FDCWD, otherwise a directory fd)
 */
static long resolve(int dirfd, const char *path, char *out, size_t cap, size_t *len)
{
    const char *base = "";
    size_t blen = 0;
    if (path[0] != '/') {
        if (dirfd == AT_FDCWD_) {
            base = cwd;
            blen = strlen(cwd);
        } else {
            struct fd_entry *d = fd_get(dirfd);
            if (!d) {
                return -EBADF;
            }
            if (d->kind == FD_DIR) {
                base = d->path ? d->path : "";
                blen = d->path_len;
            } else if (d->kind == FD_WDIR) {
                base = wdir_path[dirfd];
                blen = strlen(base);
            } else {
                return -ENOTDIR;
            }
        }
    }
    char joined[FS_PATH_MAX * 2];
    size_t plen = strlen(path);
    if (blen + 1 + plen + 1 > sizeof(joined)) {
        return -ENAMETOOLONG;
    }
    memcpy(joined, base, blen);
    joined[blen] = '/';
    memcpy(joined + blen + 1, path, plen + 1);
    *len = normalize(joined, out, cap);
    return 0;
}

static void fill_stat(struct stat *st, int dir, size_t size, unsigned long ino)
{
    memset(st, 0, sizeof(*st));
    st->st_dev = 1;
    st->st_ino = ino;
    st->st_mode = dir ? (S_IFDIR | 0555) : (S_IFREG | 0444);
    st->st_nlink = 1;
    st->st_size = size;
    st->st_blksize = 4096;
    st->st_blocks = (size + 511) / 512;
    /* Archive modification times are set to the boot time */
    st->st_mtim.tv_sec = akatsuki_epoch_ns / 1000000000LL;
    st->st_atim = st->st_mtim;
    st->st_ctim = st->st_mtim;
}

/* Whether it is in the archive (file or directory) */
static bool archive_exists(const char *name, size_t len)
{
    return find_file(name, len) || is_dir(name, len);
}

/*
 * Files whose contents are generated on the fly (read-only). If the name matches, they take precedence over the archive.
 *   etc/resolv.conf: DNS servers received via DHCP (net.c). Read by musl's getaddrinfo and Ruby's Resolv
 * The contents are regenerated on every open (they change before and after DHCP). While open, they do not change
 * until the next open
 */
static char resolv_conf_buf[512];

static const char *generated_file(const char *name, size_t len, size_t *size)
{
    static const char resolv[] = "etc/resolv.conf";
    if (len == sizeof(resolv) - 1 && memcmp(name, resolv, len) == 0) {
        *size = net_resolv_conf(resolv_conf_buf, sizeof(resolv_conf_buf));
        return resolv_conf_buf;
    }
    return NULL;
}

/* /dev/urandom and /dev/random (2026-12-28). Reads return secure random numbers (ChaCha20 in random.c; same as getrandom).
 * Like Linux, writes are accepted and discarded. Opened by C and C++ libraries (libc++'s std::random_device, libsass,
 * etc.) */
static bool is_random_device(const char *name, size_t len)
{
    return (len == 11 && memcmp(name, "dev/urandom", 11) == 0) || (len == 10 && memcmp(name, "dev/random", 10) == 0);
}

/* ---- open, read, write ---- */

static long wfs_open(const char *name, int flags, int mode)
{
    struct fs_shared *s = req_begin();
    set_path(s->path, name);
    s->flags = (uint32_t)flags & (O_CREAT | O_EXCL | O_TRUNC | O_DIRECTORY);
    s->mode = (uint32_t)mode & 0777 & ~022u; /* umask 022 */
    long node = (long)fsc_call(FS_OP_OPEN);
    uint32_t type = s->st.type;
    req_end();
    if (node < 0) {
        return node;
    }
    bool dir = type == FS_TYPE_DIR;
    if (dir && (flags & O_ACCMODE) != O_RDONLY) {
        return -EISDIR;
    }
    int fd = fd_alloc(dir ? FD_WDIR : FD_WFILE);
    if (fd < 0) {
        return fd;
    }
    fd_table[fd].fs_node = (uint64_t)node;
    fd_table[fd].fs_accmode = flags & O_ACCMODE;
    fd_table[fd].fs_append = (flags & O_APPEND) != 0;
    fd_table[fd].offset = 0;
    fd_table[fd].cloexec = (flags & O_CLOEXEC) != 0;
    if (dir) {
        set_path(wdir_path[fd], name);
    }
    return fd;
}

long sys_open_at(int dirfd, const char *path, int flags, int mode)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_random_device(name, len)) {
        if (flags & O_DIRECTORY) {
            return -ENOTDIR;
        }
        int fd = fd_alloc(FD_RANDOM);
        if (fd < 0) {
            return fd;
        }
        fd_table[fd].cloexec = (flags & O_CLOEXEC) != 0;
        return fd;
    }
    if (is_writable(name, len)) {
        return wfs_open(name, flags, mode);
    }
    if ((flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC))) {
        return archive_exists(name, len) || (flags & O_CREAT) ? -EROFS : -ENOENT;
    }

    size_t gsize;
    const char *gdata = generated_file(name, len, &gsize);
    const struct file_entry *f = find_file(name, len);
    const char *dir;
    int fd;
    if (gdata) {
        if (flags & O_DIRECTORY) {
            return -ENOTDIR;
        }
        fd = fd_alloc(FD_FILE);
        if (fd < 0) {
            return fd;
        }
        fd_table[fd].data = gdata;
        fd_table[fd].size = gsize;
        fd_table[fd].path = "etc/resolv.conf";
        fd_table[fd].path_len = len;
    } else if (f) {
        if (flags & O_DIRECTORY) {
            return -ENOTDIR;
        }
        fd = fd_alloc(FD_FILE);
        if (fd < 0) {
            return fd;
        }
        fd_table[fd].data = f->data;
        fd_table[fd].size = f->size;
        fd_table[fd].path = f->name;
        fd_table[fd].path_len = f->name_len;
        size_t fi = (size_t)(f - files);
        file_opened[fi / 8] |= (uint8_t)(1u << (fi % 8));
    } else if ((dir = find_dir(name, len)) != NULL) {
        fd = fd_alloc(FD_DIR);
        if (fd < 0) {
            return fd;
        }
        /* A directory's name is borrowed from the start of some file name in the archive (the root is empty) */
        fd_table[fd].path = dir;
        fd_table[fd].path_len = len;
    } else {
        return -ENOENT;
    }
    fd_table[fd].offset = 0;
    fd_table[fd].cloexec = (flags & O_CLOEXEC) != 0;
    return fd;
}

long sys_read_fd(int fd, void *buf, size_t count)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    switch (e->kind) {
    case FD_CONSOLE: {
        if (fd != 0) {
            return -EBADF;
        }
        /* stdin is the sDDF serial receive queue (tty.c). Unless O_NONBLOCK, wait until input arrives.
         * On a terminal, Ctrl-D at the start of a line gives 0 (end of input) */
        return console_read(buf, count, !e->nonblock);
    }
    case FD_FILE: {
        /* read is not protected from outside (it may block), so protect the read position update here */
        sched_critical_enter();
        size_t n = 0;
        if (e->offset < e->size) {
            n = e->size - e->offset;
            if (n > count) {
                n = count;
            }
            memcpy(buf, e->data + e->offset, n);
            e->offset += n;
        }
        sched_critical_exit();
        return n;
    }
    case FD_WFILE: {
        if (e->fs_accmode == O_WRONLY) {
            return -EBADF;
        }
        sched_critical_enter();
        long r = wfs_read_at(e->fs_node, buf, count, e->offset);
        if (r > 0) {
            e->offset += (size_t)r;
        }
        sched_critical_exit();
        return r;
    }
    case FD_DIR:
    case FD_WDIR:
        return -EISDIR;
    case FD_RANDOM:
        /* Like getrandom, at most 32MiB - 1 per call. Random generation happens in a no-switch section (random.c) */
        if (count > 33554431) {
            count = 33554431;
        }
        sched_critical_enter();
        akatsuki_random_bytes(buf, count);
        sched_critical_exit();
        return (long)count;
    case FD_SOCKET:
        return net_recv(fd, buf, count, 0);
    case FD_PIPE:
        return e->pipe_write ? -EBADF : pipe_read(e, buf, count);
    case FD_EVENTFD:
        if (count < 8) {
            return -EINVAL;
        }
        for (;;) {
            sched_critical_enter();
            uint64_t v = e->counter;
            e->counter = 0;
            sched_critical_exit();
            if (v) {
                memcpy(buf, &v, 8);
                return 8;
            }
            if (e->nonblock) {
                return -EAGAIN;
            }
            long r = wait_event(false, 0);
            if (r < 0) {
                return r;
            }
        }
    default:
        return -EBADF;
    }
}

/* Writes to an fs PD file (from sys_write_fd in fdev.c; write is not protected from outside) */
long sys_write_file(struct fd_entry *e, const void *buf, size_t count)
{
    if (e->fs_accmode == O_RDONLY) {
        return -EBADF;
    }
    sched_critical_enter();
    if (e->fs_append) {
        struct stat st;
        if (wfs_stat(NULL, e->fs_node, &st) == 0) {
            e->offset = st.st_size;
        }
    }
    long r = wfs_write_at(e->fs_node, buf, count, e->offset);
    if (r > 0) {
        e->offset += (size_t)r;
    }
    sched_critical_exit();
    return r;
}

long sys_pread_fd(int fd, void *buf, size_t count, off_t off)
{
    struct fd_entry *e = fd_get(fd);
    if (e && e->kind == FD_WFILE) {
        return e->fs_accmode == O_WRONLY ? -EBADF : wfs_read_at(e->fs_node, buf, count, (uint64_t)off);
    }
    if (!e || e->kind != FD_FILE) {
        return e ? -ESPIPE : -EBADF;
    }
    if ((size_t)off >= e->size) {
        return 0;
    }
    size_t n = e->size - off;
    if (n > count) {
        n = count;
    }
    memcpy(buf, e->data + off, n);
    return n;
}

long sys_pwrite_fd(int fd, const void *buf, size_t count, off_t off)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind != FD_WFILE) {
        return e->kind == FD_FILE ? -EBADF : -ESPIPE;
    }
    if (e->fs_accmode == O_RDONLY) {
        return -EBADF;
    }
    return wfs_write_at(e->fs_node, buf, count, (uint64_t)off);
}

long sys_lseek_fd(int fd, off_t off, int whence)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind != FD_FILE && e->kind != FD_DIR && e->kind != FD_WFILE && e->kind != FD_WDIR) {
        return -ESPIPE;
    }
    off_t size = (off_t)e->size;
    if (e->kind == FD_WFILE && whence == SEEK_END) {
        struct stat st;
        long r = wfs_stat(NULL, e->fs_node, &st);
        if (r < 0) {
            return r;
        }
        size = st.st_size;
    }
    off_t base = whence == SEEK_SET ? 0 : whence == SEEK_CUR ? (off_t)e->offset : size;
    off_t pos = base + off;
    if (pos < 0) {
        return -EINVAL;
    }
    e->offset = pos;
    return pos;
}

/* ---- stat, access ---- */

long sys_stat_path(int dirfd, const char *path, void *st, int flags)
{
    char name[FS_PATH_MAX];
    size_t len;
    if (path[0] == '\0' && (flags & AT_EMPTY_PATH_)) {
        return sys_fstat_fd(dirfd, st);
    }
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_writable(name, len)) {
        return wfs_stat(name, FS_NODE_NONE, st);
    }
    size_t gsize;
    if (is_random_device(name, len)) {
        memset(st, 0, sizeof(struct stat));
        ((struct stat *)st)->st_mode = S_IFCHR | 0666; /* character device (same as Linux) */
        ((struct stat *)st)->st_blksize = 4096;
        return 0;
    }
    if (generated_file(name, len, &gsize)) {
        fill_stat(st, 0, gsize, 1); /* i-node number 1 does not collide with archive files (from 2) */
        return 0;
    }
    const struct file_entry *f = find_file(name, len);
    if (f) {
        fill_stat(st, 0, f->size, (unsigned long)(f - files) + 2);
        return 0;
    }
    if (is_dir(name, len)) {
        /* Directory i-node numbers are chosen so they do not collide with files (derived from the hash table position) */
        fill_stat(st, 1, 0, MAX_FILES + 2 + (unsigned long)(hash_slot(name, len) - table));
        return 0;
    }
    return -ENOENT;
}

long sys_fstat_fd(int fd, void *st)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    switch (e->kind) {
    case FD_FILE:
        fill_stat(st, 0, e->size, 2);
        return 0;
    case FD_DIR:
        fill_stat(st, 1, 0, 1);
        return 0;
    case FD_WFILE:
    case FD_WDIR:
        return wfs_stat(NULL, e->fs_node, st);
    case FD_PIPE:
        memset(st, 0, sizeof(struct stat));
        ((struct stat *)st)->st_mode = S_IFIFO | 0600;
        ((struct stat *)st)->st_blksize = 4096;
        return 0;
    case FD_SOCKET:
        memset(st, 0, sizeof(struct stat));
        ((struct stat *)st)->st_mode = S_IFSOCK | 0777;
        ((struct stat *)st)->st_blksize = 4096;
        return 0;
    default:
        /* Show the console etc. as character devices */
        memset(st, 0, sizeof(struct stat));
        ((struct stat *)st)->st_mode = S_IFCHR | 0666;
        ((struct stat *)st)->st_blksize = 4096;
        return 0;
    }
}

long sys_access_path(int dirfd, const char *path, int mode)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    struct stat st;
    r = sys_stat_path(dirfd, path, &st, 0);
    if (r < 0) {
        return r;
    }
    if ((mode & W_OK) && !is_writable(name, len)) {
        return -EROFS;
    }
    return 0;
}

/* ---- Operations on writable locations ---- */

long sys_mkdir_at(int dirfd, const char *path, int mode)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_writable(name, len)) {
        return wfs_path_op(FS_OP_MKDIR, name, (uint32_t)mode & 0777 & ~022u);
    }
    return archive_exists(name, len) ? -EEXIST : -EROFS;
}

long sys_unlink_at(int dirfd, const char *path, int flags)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_writable(name, len)) {
        return wfs_path_op((flags & AT_REMOVEDIR_) ? FS_OP_RMDIR : FS_OP_UNLINK, name, 0);
    }
    return archive_exists(name, len) ? -EROFS : -ENOENT;
}

long sys_rename_at(int olddirfd, const char *oldpath, int newdirfd, const char *newpath)
{
    char from[FS_PATH_MAX], to[FS_PATH_MAX];
    size_t flen, tlen;
    long r = resolve(olddirfd, oldpath, from, sizeof(from), &flen);
    if (r < 0) {
        return r;
    }
    r = resolve(newdirfd, newpath, to, sizeof(to), &tlen);
    if (r < 0) {
        return r;
    }
    bool fw = is_writable(from, flen), tw = is_writable(to, tlen);
    if (fw && tw) {
        struct fs_shared *s = req_begin();
        set_path(s->path, from);
        set_path(s->path2, to);
        r = (long)fsc_call(FS_OP_RENAME);
        req_end();
        return r;
    }
    if (fw || tw) {
        return -EXDEV; /* cannot move between the archive and the fs PD (different file systems) */
    }
    return archive_exists(from, flen) ? -EROFS : -ENOENT;
}

static long wfs_truncate(uint64_t node, off_t length)
{
    if (length < 0) {
        return -EINVAL;
    }
    struct fs_shared *s = req_begin();
    s->node = node;
    s->length = (uint64_t)length;
    long r = (long)fsc_call(FS_OP_TRUNCATE);
    req_end();
    return r;
}

long sys_ftruncate_fd(int fd, off_t length)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind != FD_WFILE) {
        return e->kind == FD_FILE ? -EROFS : -EINVAL;
    }
    if (e->fs_accmode == O_RDONLY) {
        return -EBADF;
    }
    return wfs_truncate(e->fs_node, length);
}

long sys_truncate_path(const char *path, off_t length)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(AT_FDCWD_, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (!is_writable(name, len)) {
        return archive_exists(name, len) ? -EROFS : -ENOENT;
    }
    struct stat st;
    r = wfs_stat(name, FS_NODE_NONE, &st);
    if (r < 0) {
        return r;
    }
    return wfs_truncate(st.st_ino - 1, length);
}

/* Sets the modification time to now (the given time is not used; enough for touch) */
long sys_utimens_at(int dirfd, const char *path, int flags)
{
    (void)flags;
    if (!path) {
        /* futimens: dirfd is the file's fd */
        struct fd_entry *e = fd_get(dirfd);
        if (!e) {
            return -EBADF;
        }
        if (e->kind != FD_WFILE && e->kind != FD_WDIR) {
            return -EROFS;
        }
        struct fs_shared *s = req_begin();
        s->node = e->fs_node;
        long r = (long)fsc_call(FS_OP_UTIMES);
        req_end();
        return r;
    }
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(dirfd, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_writable(name, len)) {
        return wfs_path_op(FS_OP_UTIMES, name, 0);
    }
    return archive_exists(name, len) ? -EROFS : -ENOENT;
}

/* ---- Current directory ---- */

long sys_chdir(const char *path)
{
    char name[FS_PATH_MAX];
    size_t len;
    long r = resolve(AT_FDCWD_, path, name, sizeof(name), &len);
    if (r < 0) {
        return r;
    }
    if (is_writable(name, len)) {
        struct stat st;
        r = wfs_stat(name, FS_NODE_NONE, &st);
        if (r < 0) {
            return r;
        }
        if (!S_ISDIR(st.st_mode)) {
            return -ENOTDIR;
        }
    } else if (!is_dir(name, len)) {
        return find_file(name, len) ? -ENOTDIR : -ENOENT;
    }
    memcpy(cwd, name, len + 1);
    return 0;
}

long sys_fchdir(int fd)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind == FD_DIR) {
        size_t n = e->path_len < FS_PATH_MAX ? e->path_len : FS_PATH_MAX - 1;
        if (n) {
            memcpy(cwd, e->path, n);
        }
        cwd[n] = '\0';
        return 0;
    }
    if (e->kind == FD_WDIR) {
        set_path(cwd, wdir_path[fd]);
        return 0;
    }
    return -ENOTDIR;
}

/* Linux's getcwd returns the length including the terminating NUL */
long sys_getcwd(char *buf, size_t size)
{
    size_t n = strlen(cwd);
    if (size < n + 2) {
        return -ERANGE;
    }
    buf[0] = '/';
    memcpy(buf + 1, cwd, n + 1);
    return (long)(n + 2);
}

/* ---- Directory listing ---- */

/*
 * If file i is under the directory (name dir, length dlen; 0 for the root),
 * returns the name and length of the element directly below it (a file or subdirectory)
 */
static int child_of(int i, const char *dir, size_t dlen, const char **child, size_t *clen, int *is_subdir)
{
    const struct file_entry *f = &files[i];
    size_t start = dlen ? dlen + 1 : 0;
    if (f->name_len <= start || (dlen && (f->name[dlen] != '/' || memcmp(f->name, dir, dlen) != 0))) {
        return 0;
    }
    const char *c = f->name + start;
    const char *slash = memchr(c, '/', f->name_len - start);
    *child = c;
    *clen = slash ? (size_t)(slash - c) : f->name_len - start;
    *is_subdir = slash != NULL;
    return 1;
}

/* Linux's struct linux_dirent64 */
struct dirent64_ {
    uint64_t d_ino;
    int64_t d_off;
    uint16_t d_reclen;
    uint8_t d_type;
    char d_name[];
};

/* Writes one element to buf. false if it does not fit */
static bool put_dirent(void *buf, size_t count, size_t *used, uint64_t ino, uint64_t next, bool dir,
                       const char *name, size_t nlen)
{
    size_t reclen = (offsetof(struct dirent64_, d_name) + nlen + 1 + 7) & ~(size_t)7;
    if (*used + reclen > count) {
        return false;
    }
    struct dirent64_ *d = (struct dirent64_ *)((char *)buf + *used);
    d->d_ino = ino;
    d->d_off = (int64_t)next;
    d->d_reclen = (uint16_t)reclen;
    d->d_type = dir ? 4 /* DT_DIR */ : 8 /* DT_REG */;
    memcpy(d->d_name, name, nlen);
    d->d_name[nlen] = '\0';
    *used += reclen;
    return true;
}

/*
 * Listing of an fs PD directory. For the read position (offset), 0 and 1 are "." and "..",
 * and 2 onward is "the fs PD's continuation position + 1"
 */
static long wfs_getdents64(struct fd_entry *e, void *buf, size_t count)
{
    size_t used = 0;
    for (;;) {
        size_t pos = e->offset;
        char name[FS_PATH_MAX];
        size_t nlen;
        bool dir;
        uint64_t next;
        uint64_t ino;
        if (pos < 2) {
            name[0] = '.';
            name[1] = '.';
            nlen = pos + 1;
            dir = true;
            next = pos + 1;
            ino = pos + 1;
        } else {
            struct fs_shared *s = req_begin();
            s->node = e->fs_node;
            s->offset = pos - 1;
            long r = (long)fsc_call(FS_OP_READDIR);
            if (r <= 0) {
                req_end();
                return used ? (long)used : r;
            }
            set_path(name, s->path);
            nlen = strlen(name);
            dir = s->st.type == FS_TYPE_DIR;
            next = s->offset + 1;
            ino = s->st.node + 1;
            req_end();
        }
        if (!put_dirent(buf, count, &used, ino, next, dir, name, nlen)) {
            return used ? (long)used : -EINVAL;
        }
        e->offset = next;
    }
}

/*
 * Listing of an archive directory. Archive names are sorted (mkarchive.rb), so files under the same subdirectory
 * are contiguous. Skipping an element that is the same as the previous file's returns each element exactly once.
 * For the read position (offset), 0 and 1 are "." and "..", and 2 onward is "index into files + 2"
 */
long sys_getdents64(int fd, void *buf, size_t count)
{
    struct fd_entry *e = fd_get(fd);
    if (!e) {
        return -EBADF;
    }
    if (e->kind == FD_WDIR) {
        return wfs_getdents64(e, buf, count);
    }
    if (e->kind != FD_DIR) {
        return -ENOTDIR;
    }
    const char *dir = e->path ? e->path : "";
    size_t dlen = e->path_len;
    size_t used = 0;
    for (;;) {
        size_t pos = e->offset;
        const char *name;
        size_t nlen;
        int is_subdir;
        if (pos < 2) {
            name = pos == 0 ? "." : "..";
            nlen = pos + 1;
            is_subdir = 1;
        } else {
            int i = (int)(pos - 2);
            /* Find the next element to return */
            for (; i < nfiles; i++) {
                if (!child_of(i, dir, dlen, &name, &nlen, &is_subdir)) {
                    continue;
                }
                const char *prev;
                size_t plen;
                int prev_subdir;
                if (i > 0 && child_of(i - 1, dir, dlen, &prev, &plen, &prev_subdir) && plen == nlen &&
                    memcmp(prev, name, nlen) == 0) {
                    continue; /* same subdirectory as the previous file */
                }
                break;
            }
            if (i >= nfiles) {
                e->offset = nfiles + 2;
                return used;
            }
            pos = i + 2;
        }
        if (!put_dirent(buf, count, &used, pos + 1, pos + 1, is_subdir, name, nlen)) {
            return used ? (long)used : -EINVAL;
        }
        e->offset = pos + 1;
    }
}

/* Contents of a file in the archive (name without leading /). NULL if none. Usable after fs_init, even before libc */
const char *fs_archive_data(const char *name, size_t *size)
{
    const struct file_entry *f = find_file(name, strlen(name));
    if (!f) {
        return NULL;
    }
    *size = f->size;
    return f->data;
}

int fs_lookup_fd(int fd, const char **data, size_t *size)
{
    struct fd_entry *e = fd_get(fd);
    if (!e || e->kind != FD_FILE) {
        return -1;
    }
    *data = e->data;
    *size = e->size;
    return 0;
}

/* List of archive files that have been opened and their total size (called by crt.c at exit with AKATSUKI_FSTRACE=1) */
void fs_trace_report(void)
{
    char line[FS_PATH_MAX + 32];
    long count = 0, bytes = 0;
    for (int i = 0; i < nfiles; i++) {
        if (!(file_opened[i / 8] & (1u << (i % 8)))) {
            continue;
        }
        size_t n = files[i].name_len < FS_PATH_MAX ? files[i].name_len : FS_PATH_MAX - 1;
        memcpy(line, "akatsuki: fstrace: ", 19);
        memcpy(line + 19, files[i].name, n);
        line[19 + n] = '\n';
        line[20 + n] = '\0';
        akatsuki_log(line);
        count++;
        bytes += (long)files[i].size;
    }
    akatsuki_log_num("akatsuki: fstrace: files opened=", count);
    akatsuki_log_num("akatsuki: fstrace: bytes of files opened=", bytes);
    akatsuki_log_num("akatsuki: fstrace: files in archive=", nfiles);
}
