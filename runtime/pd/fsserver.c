/*
 * fs PD: writable file system (used by bin/rails server)
 *
 * An in-memory file system (equivalent to Linux tmpfs). Handles the writable locations of the ruby PD
 * (/rails/tmp, /rails/log, /tmp). The read-only archive (app and gems) is handled inside the ruby PD
 * as before.
 *
 * The ruby PD writes a request into shared memory (struct fs_shared in fs_protocol.h) and calls by PPC.
 * This PD handles them one at a time in protected() and returns.
 *
 * Structure:
 *   - Node table: files and directories. Each has its parent node number and name (0 is the root)
 *   - Data: the fs_data region is allocated in pages. A file's data is kept in a contiguous region;
 *     when it runs out, a larger region is allocated and copied (doubling)
 *
 * Limitations:
 *   - Deleting an open file frees its data immediately (on Linux it remains until closed)
 *   - No symbolic links, hard links, or owners
 *
 * Uses only sDDF's small libc (memcpy etc.). errno values are defined here, identical to Linux.
 *
 * Everything under /rails/storage is persisted on a FAT volume on the NVMe disk (fsfat.c).
 * Path-based requests under /rails/storage and node-based requests for FAT nodes are forwarded to fsfat.c.
 */
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <microkit.h>
#include "fs_protocol.h"
#include "fsfat.h"
#include "restart.h"
#include "akatsuki_config.h"

/* Size of the in-memory writable area (memory.tmpfs in akatsuki.yaml; TMPFS_MIB in runtime.mk; same value as
 * meta.py) */
#define FS_DATA_SIZE AKATSUKI_TMPFS_SIZE

#define PAGE_SIZE 4096u
#define NPAGES (FS_DATA_SIZE / PAGE_SIZE)
#define MAX_NODES 4096
#define NAME_MAX_ 255

/* Linux errno values */
#define E_NOENT 2
#define E_NOMEM 12
#define E_EXIST 17
#define E_NOTDIR 20
#define E_ISDIR 21
#define E_INVAL 22
#define E_NOSPC 28
#define E_NAMETOOLONG 36
#define E_NOSYS 38
#define E_NOTEMPTY 39

uintptr_t fs_shared_vaddr;
uintptr_t fs_data_vaddr;
#define SHARED ((struct fs_shared *)fs_shared_vaddr)

struct node {
    bool used;
    uint32_t type; /* FS_TYPE_* */
    uint32_t perm;
    int32_t parent;
    uint16_t name_len;
    char name[NAME_MAX_ + 1];
    uint64_t size;
    uint64_t first_page; /* first page of data (meaningless if cap_pages is 0) */
    uint64_t cap_pages;
    int64_t mtime_sec;
    int64_t mtime_nsec;
};

static struct node nodes[MAX_NODES];
static uint8_t page_used[NPAGES / 8];

/* ---- Page allocation ---- */

static bool page_is_used(uint64_t i)
{
    return page_used[i / 8] & (1u << (i % 8));
}

static void page_set(uint64_t i, bool used)
{
    if (used) {
        page_used[i / 8] |= (uint8_t)(1u << (i % 8));
    } else {
        page_used[i / 8] &= (uint8_t)~(1u << (i % 8));
    }
}

/* Find and allocate n contiguous free pages. -1 if none */
static int64_t pages_alloc(uint64_t n)
{
    uint64_t run = 0;
    for (uint64_t i = 0; i < NPAGES; i++) {
        run = page_is_used(i) ? 0 : run + 1;
        if (run == n) {
            uint64_t first = i + 1 - n;
            for (uint64_t j = first; j <= i; j++) {
                page_set(j, true);
            }
            return (int64_t)first;
        }
    }
    return -1;
}

static void pages_free(uint64_t first, uint64_t n)
{
    for (uint64_t i = first; i < first + n; i++) {
        page_set(i, false);
    }
}

static uint8_t *node_data(const struct node *nd)
{
    return (uint8_t *)(fs_data_vaddr + nd->first_page * PAGE_SIZE);
}

/* Grow the file's data region to at least size bytes */
static int64_t ensure_capacity(struct node *nd, uint64_t size)
{
    if (size <= nd->cap_pages * PAGE_SIZE) {
        return 0;
    }
    uint64_t want = nd->cap_pages ? nd->cap_pages * 2 : 1;
    while (want * PAGE_SIZE < size) {
        want *= 2;
    }
    int64_t first = pages_alloc(want);
    if (first < 0) {
        /* If doubling fails, try the exact size */
        want = (size + PAGE_SIZE - 1) / PAGE_SIZE;
        first = pages_alloc(want);
        if (first < 0) {
            return -E_NOSPC;
        }
    }
    uint8_t *dst = (uint8_t *)(fs_data_vaddr + (uint64_t)first * PAGE_SIZE);
    if (nd->cap_pages) {
        memcpy(dst, node_data(nd), nd->size);
        pages_free(nd->first_page, nd->cap_pages);
    }
    nd->first_page = (uint64_t)first;
    nd->cap_pages = want;
    return 0;
}

/* ---- Nodes ---- */

static void touch(struct node *nd, const struct fs_shared *s)
{
    nd->mtime_sec = s->now_sec;
    nd->mtime_nsec = s->now_nsec;
}

static int32_t find_child(int32_t dir, const char *name, uint64_t len)
{
    for (int32_t i = 1; i < MAX_NODES; i++) {
        if (nodes[i].used && nodes[i].parent == dir && nodes[i].name_len == len &&
            memcmp(nodes[i].name, name, len) == 0) {
            return i;
        }
    }
    return -1;
}

static bool has_children(int32_t dir)
{
    for (int32_t i = 1; i < MAX_NODES; i++) {
        if (nodes[i].used && nodes[i].parent == dir) {
            return true;
        }
    }
    return false;
}

/* Look up the node for a path. -E_NOENT if not found, -E_NOTDIR if an intermediate component is not a directory */
static int64_t lookup(const char *path)
{
    int32_t cur = 0;
    const char *p = path;
    while (*p) {
        const char *end = p;
        while (*end && *end != '/') {
            end++;
        }
        if (nodes[cur].type != FS_TYPE_DIR) {
            return -E_NOTDIR;
        }
        int32_t c = find_child(cur, p, (uint64_t)(end - p));
        if (c < 0) {
            return -E_NOENT;
        }
        cur = c;
        p = *end ? end + 1 : end;
    }
    return cur;
}

/* Return the parent directory of a path and the name of its last component */
static int64_t lookup_parent(const char *path, const char **name, uint64_t *name_len)
{
    const char *last = path;
    for (const char *p = path; *p; p++) {
        if (*p == '/') {
            last = p + 1;
        }
    }
    *name = last;
    *name_len = strlen(last);
    if (*name_len == 0) {
        return -E_INVAL; /* the root itself */
    }
    if (*name_len > NAME_MAX_) {
        return -E_NAMETOOLONG;
    }
    int64_t parent;
    if (last == path) {
        parent = 0;
    } else {
        /* Temporarily cut out the parent path (up to the last "/") and look it up */
        char buf[FS_PATH_MAX];
        uint64_t n = (uint64_t)(last - 1 - path);
        memcpy(buf, path, n);
        buf[n] = '\0';
        parent = lookup(buf);
    }
    if (parent < 0) {
        return parent;
    }
    if (nodes[parent].type != FS_TYPE_DIR) {
        return -E_NOTDIR;
    }
    return parent;
}

static int64_t node_create(int32_t parent, const char *name, uint64_t len, uint32_t type, uint32_t perm,
                           const struct fs_shared *s)
{
    for (int32_t i = 1; i < MAX_NODES; i++) {
        if (!nodes[i].used) {
            struct node *nd = &nodes[i];
            memset(nd, 0, sizeof(*nd));
            nd->used = true;
            nd->type = type;
            nd->perm = perm & 07777;
            nd->parent = parent;
            nd->name_len = (uint16_t)len;
            memcpy(nd->name, name, len);
            nd->name[len] = '\0';
            touch(nd, s);
            touch(&nodes[parent], s);
            return i;
        }
    }
    return -E_NOSPC;
}

static void node_free(int32_t i)
{
    if (nodes[i].cap_pages) {
        pages_free(nodes[i].first_page, nodes[i].cap_pages);
    }
    nodes[i].used = false;
}

static void fill_stat(int32_t i, struct fs_stat *st)
{
    const struct node *nd = &nodes[i];
    st->node = (uint64_t)i;
    st->type = nd->type;
    st->perm = nd->perm;
    st->size = nd->type == FS_TYPE_DIR ? 4096 : nd->size;
    st->mtime_sec = nd->mtime_sec;
    st->mtime_nsec = nd->mtime_nsec;
}

static bool valid_node(uint64_t node)
{
    return node < MAX_NODES && nodes[node].used;
}

/* ---- Request handling ---- */

static int64_t op_open(struct fs_shared *s)
{
    int64_t i = lookup(s->path);
    if (i >= 0) {
        if ((s->flags & FS_O_CREAT) && (s->flags & FS_O_EXCL)) {
            return -E_EXIST;
        }
        if ((s->flags & FS_O_DIRECTORY) && nodes[i].type != FS_TYPE_DIR) {
            return -E_NOTDIR;
        }
        if ((s->flags & FS_O_TRUNC) && nodes[i].type == FS_TYPE_REG) {
            nodes[i].size = 0;
            touch(&nodes[i], s);
        }
        fill_stat((int32_t)i, &s->st);
        return i;
    }
    if (i != -E_NOENT || !(s->flags & FS_O_CREAT)) {
        return i;
    }
    const char *name;
    uint64_t len;
    int64_t parent = lookup_parent(s->path, &name, &len);
    if (parent < 0) {
        return parent;
    }
    i = node_create((int32_t)parent, name, len, FS_TYPE_REG, s->mode, s);
    if (i >= 0) {
        fill_stat((int32_t)i, &s->st);
    }
    return i;
}

static int64_t op_read(struct fs_shared *s)
{
    if (!valid_node(s->node)) {
        return -E_INVAL;
    }
    struct node *nd = &nodes[s->node];
    if (nd->type == FS_TYPE_DIR) {
        return -E_ISDIR;
    }
    if (s->offset >= nd->size) {
        return 0;
    }
    uint64_t n = nd->size - s->offset;
    if (n > s->length) {
        n = s->length;
    }
    if (n > FS_DATA_MAX) {
        n = FS_DATA_MAX;
    }
    memcpy(s->data, node_data(nd) + s->offset, n);
    return (int64_t)n;
}

static int64_t op_write(struct fs_shared *s)
{
    if (!valid_node(s->node) || s->length > FS_DATA_MAX) {
        return -E_INVAL;
    }
    struct node *nd = &nodes[s->node];
    if (nd->type == FS_TYPE_DIR) {
        return -E_ISDIR;
    }
    uint64_t end = s->offset + s->length;
    int64_t r = ensure_capacity(nd, end);
    if (r < 0) {
        return r;
    }
    if (s->offset > nd->size) {
        memset(node_data(nd) + nd->size, 0, s->offset - nd->size); /* fill the hole with zeros */
    }
    memcpy(node_data(nd) + s->offset, s->data, s->length);
    if (end > nd->size) {
        nd->size = end;
    }
    touch(nd, s);
    return (int64_t)s->length;
}

static int64_t op_stat(struct fs_shared *s)
{
    int64_t i;
    if (s->node != FS_NODE_NONE) {
        i = valid_node(s->node) ? (int64_t)s->node : -E_INVAL;
    } else {
        i = lookup(s->path);
    }
    if (i < 0) {
        return i;
    }
    fill_stat((int32_t)i, &s->st);
    return 0;
}

static int64_t op_mkdir(struct fs_shared *s)
{
    if (lookup(s->path) >= 0) {
        return -E_EXIST;
    }
    const char *name;
    uint64_t len;
    int64_t parent = lookup_parent(s->path, &name, &len);
    if (parent < 0) {
        return parent;
    }
    int64_t i = node_create((int32_t)parent, name, len, FS_TYPE_DIR, s->mode, s);
    return i < 0 ? i : 0;
}

static int64_t op_remove(struct fs_shared *s, bool dir)
{
    int64_t i = lookup(s->path);
    if (i < 0) {
        return i;
    }
    if (i == 0) {
        return -E_INVAL;
    }
    if (dir) {
        if (nodes[i].type != FS_TYPE_DIR) {
            return -E_NOTDIR;
        }
        if (has_children((int32_t)i)) {
            return -E_NOTEMPTY;
        }
    } else if (nodes[i].type == FS_TYPE_DIR) {
        return -E_ISDIR;
    }
    touch(&nodes[nodes[i].parent], s);
    node_free((int32_t)i);
    return 0;
}

static int64_t op_rename(struct fs_shared *s)
{
    int64_t from = lookup(s->path);
    if (from < 0) {
        return from;
    }
    if (from == 0) {
        return -E_INVAL;
    }
    const char *name;
    uint64_t len;
    int64_t parent = lookup_parent(s->path2, &name, &len);
    if (parent < 0) {
        return parent;
    }
    /* A directory cannot be moved under itself */
    for (int64_t p = parent; p > 0; p = nodes[p].parent) {
        if (p == from) {
            return -E_INVAL;
        }
    }
    int32_t to = find_child((int32_t)parent, name, len);
    if (to == from) {
        return 0;
    }
    if (to >= 0) {
        /* Overwrite. As on Linux, a file can replace a file, and an empty directory can replace a directory */
        if (nodes[to].type == FS_TYPE_DIR) {
            if (nodes[from].type != FS_TYPE_DIR) {
                return -E_ISDIR;
            }
            if (has_children(to)) {
                return -E_NOTEMPTY;
            }
        } else if (nodes[from].type == FS_TYPE_DIR) {
            return -E_NOTDIR;
        }
        node_free(to);
    }
    touch(&nodes[nodes[from].parent], s);
    nodes[from].parent = (int32_t)parent;
    nodes[from].name_len = (uint16_t)len;
    memcpy(nodes[from].name, name, len);
    nodes[from].name[len] = '\0';
    touch(&nodes[parent], s);
    return 0;
}

static int64_t op_truncate(struct fs_shared *s)
{
    if (!valid_node(s->node)) {
        return -E_INVAL;
    }
    struct node *nd = &nodes[s->node];
    if (nd->type == FS_TYPE_DIR) {
        return -E_ISDIR;
    }
    if (s->length > nd->size) {
        int64_t r = ensure_capacity(nd, s->length);
        if (r < 0) {
            return r;
        }
        memset(node_data(nd) + nd->size, 0, s->length - nd->size);
    }
    nd->size = s->length;
    touch(nd, s);
    return 0;
}

static int64_t op_readdir(struct fs_shared *s)
{
    if (!valid_node(s->node) || nodes[s->node].type != FS_TYPE_DIR) {
        return -E_NOTDIR;
    }
    for (uint64_t i = s->offset ? s->offset : 1; i < MAX_NODES; i++) {
        if (nodes[i].used && nodes[i].parent == (int32_t)s->node) {
            memcpy(s->path, nodes[i].name, nodes[i].name_len + 1u);
            fill_stat((int32_t)i, &s->st);
            s->offset = i + 1;
            return 1;
        }
    }
    s->offset = MAX_NODES;
    return 0;
}

static int64_t op_utimes(struct fs_shared *s)
{
    int64_t i;
    if (s->node != FS_NODE_NONE) {
        i = valid_node(s->node) ? (int64_t)s->node : -E_INVAL;
    } else {
        i = lookup(s->path);
    }
    if (i < 0) {
        return i;
    }
    touch(&nodes[i], s);
    return 0;
}

static int64_t handle(struct fs_shared *s)
{
    /* Always terminate strings (do not trust the ruby PD too much) */
    s->path[FS_PATH_MAX - 1] = '\0';
    s->path2[FS_PATH_MAX - 1] = '\0';

    /* The persistent location (/rails/storage) is forwarded to fsfat.c */
    bool by_node = s->op == FS_OP_READ || s->op == FS_OP_WRITE || s->op == FS_OP_TRUNCATE || s->op == FS_OP_READDIR ||
                   ((s->op == FS_OP_STAT || s->op == FS_OP_UTIMES) && s->node != FS_NODE_NONE);
    bool fat = by_node ? fat_is_node(s->node) : fat_is_path(s->path);
    if (s->op == FS_OP_RENAME && fat != fat_is_path(s->path2)) {
        return -18; /* EXDEV: cannot move between memory and FAT (different file systems) */
    }
    if (s->op == FS_OP_CONFIG) {
        return fat_read_config(s);
    }
    if (fat) {
        return fat_handle(s);
    }

    switch (s->op) {
    case FS_OP_OPEN:
        return op_open(s);
    case FS_OP_READ:
        return op_read(s);
    case FS_OP_WRITE:
        return op_write(s);
    case FS_OP_STAT:
        return op_stat(s);
    case FS_OP_MKDIR:
        return op_mkdir(s);
    case FS_OP_RMDIR:
        return op_remove(s, true);
    case FS_OP_UNLINK:
        return op_remove(s, false);
    case FS_OP_RENAME:
        return op_rename(s);
    case FS_OP_TRUNCATE:
        return op_truncate(s);
    case FS_OP_READDIR:
        return op_readdir(s);
    case FS_OP_UTIMES:
        return op_utimes(s);
    default:
        return -E_NOSYS;
    }
}

/* ---- Microkit entry points ---- */

void init(void)
{
    nodes[0].used = true;
    nodes[0].type = FS_TYPE_DIR;
    nodes[0].perm = 0755;
    nodes[0].parent = -1;
    fat_init();
    microkit_dbg_puts("fs: ready (in-memory, " AKATSUKI_TMPFS_MIB_STR " MiB; /" AKATSUKI_APP_ROOT
                      "/storage on the sDDF blk disk)\n");
}

/* Channel to the power PD (must match FS_POWER_CH in meta.py). Reads and writes the restart state (restart.h) */
#define POWER_CH 20

static microkit_msginfo power_request(microkit_msginfo msginfo)
{
    switch (microkit_msginfo_get_label(msginfo)) {
    case FS_RESTART_GET: {
        uint64_t v[3];
        int err = fat_restart_get(&v[0], &v[1], &v[2]);
        for (int i = 0; i < 3; i++) {
            microkit_mr_set(i, v[i]);
        }
        return microkit_msginfo_new(err ? 1 : 0, 3);
    }
    case FS_RESTART_SET:
        return microkit_msginfo_new(
            fat_restart_set(microkit_mr_get(0), microkit_mr_get(1), microkit_mr_get(2)) ? 1 : 0, 0);
    default:
        return microkit_msginfo_new(1, 0);
    }
}

microkit_msginfo protected(microkit_channel ch, microkit_msginfo msginfo)
{
    if (ch == POWER_CH) {
        return power_request(msginfo);
    }
    struct fs_shared *s = SHARED;
    s->result = handle(s);
    return microkit_msginfo_new(0, 0);
}

void notified(microkit_channel ch)
{
    (void)ch;
}
