/*
 * Protocol between the fs PD and the ruby PD (used by bin/rails server)
 *
 * The fs PD holds a writable file system (in memory; like tmpfs).
 * The ruby PD writes a request into shared memory (struct fs_shared) and calls the fs PD with a PPC (microkit_ppcall).
 * The fs PD writes the result into the same shared memory and returns. PPC is synchronous, so one request at a time.
 *
 * All threads in the ruby PD share one seL4 thread, so the ruby PD calls it inside a no-switch section
 * (protecting the shared memory and the IPC buffer; the preemptor cannot stop it either).
 *
 * Paths are names inside the fs PD's file system, with no leading / and no "." or ".."
 * (the ruby PD normalises them before passing). Example: "rails/tmp/pids/server.pid". The root is "".
 *
 * Time: the fs PD has no clock, so the ruby PD passes the modification time (mtime) with each request (now_*).
 *
 * Compiled in both PDs (the fs PD uses sDDF's small libc, the ruby PD uses musl), so only fixed-width integer types are used.
 */
#pragma once

#include <stdint.h>

#define FS_PATH_MAX 512
#define FS_DATA_MAX 65536 /* Limit of one read or write. The ruby PD splits large reads and writes */

enum fs_op {
    FS_OP_OPEN = 1, /* path, flags (FS_O_*) -> node. mode is used on creation */
    FS_OP_READ,     /* node, offset, length -> data, result (bytes read) */
    FS_OP_WRITE,    /* node, offset, length, data -> result (bytes written) */
    FS_OP_STAT,     /* path (when node is FS_NODE_NONE) or node -> st */
    FS_OP_MKDIR,    /* path, mode */
    FS_OP_RMDIR,    /* path */
    FS_OP_UNLINK,   /* path */
    FS_OP_RENAME,   /* path -> path2 */
    FS_OP_TRUNCATE, /* node, length */
    FS_OP_READDIR,  /* node (directory), offset (resume position) -> path (name), st, offset (next position). End is result 0 */
    FS_OP_UTIMES,   /* path (when node is FS_NODE_NONE) or node. Sets the modification time to now_* */
    FS_OP_CONFIG,   /* -> data (contents of the disk config area), result (bytes; 0 if the area is empty) */
};

/*
 * Disk config area (passes secrets etc. from outside the boot image; like Docker's docker run -e)
 *
 * The first FS_CONFIG_BLOCKS blocks of the data partition (the first partition of sDDF blk)
 * (1 block is 4096 bytes, sDDF's transfer unit). The FAT volume starts after it.
 * Contents: a FS_CONFIG_MAGIC line first, then environment variables (one per line, NAME=VALUE; same format as
 * /akatsuki/environment), up to the first NUL. The body is at most FS_DATA_MAX bytes. Written by tools/mkdisk.rb and tools/diskconfig.rb on the host.
 *
 * FS_CONFIG_MAGIC also marks an Akatsuki data disk (written even if the config is empty; akatsuki disk create always adds it).
 * To avoid destroying the boot disk or another disk by mistake, the fs PD does not use a disk without the mark (no FAT
 * formatting, writes, or writes of the restart state). FS_OP_CONFIG returns -FS_ERR_NOT_AKATSUKI_DISK, and the ruby PD
 * powers off (does not restart). When there are several virtio-blk devices, the pci PD picks the marked one (pcipd.c)
 */
#define FS_CONFIG_BLOCKS 64 /* 256 KiB */
#define FS_CONFIG_MAGIC "AKATSUKI-CONFIG 1\n"
#define FS_ERR_NOT_AKATSUKI_DISK 19 /* ENODEV */

/*
 * Restart state (restart.h: consecutive restart count, reason for the last stop). Stored in the last block of the config
 * area (the config body is at most FS_DATA_MAX, so only the first 17 blocks are used). It survives a machine reset
 * (Cloud Hypervisor recreates the VM on reset and CMOS is lost too). The fs PD reads and writes it at the power PD's request.
 * When tools/diskconfig.rb on the host rewrites the config area, it goes back to 0 (a config change counts as a fresh start).
 * Contents: FS_RESTART_MAGIC (8 bytes), then count, reason, detail (64 bits each, little-endian)
 */
#define FS_RESTART_BLOCK (FS_CONFIG_BLOCKS - 1)
#define FS_RESTART_MAGIC "AKRSTRT1"

/* flags of FS_OP_OPEN (Linux O_* values as is) */
#define FS_O_CREAT 0100
#define FS_O_EXCL 0200
#define FS_O_TRUNC 01000
#define FS_O_DIRECTORY 0200000

#define FS_NODE_NONE UINT64_MAX

/* Type (same values as the upper bits of Linux st_mode) */
#define FS_TYPE_DIR 0040000
#define FS_TYPE_REG 0100000

struct fs_stat {
    uint64_t node;
    uint32_t type; /* FS_TYPE_* */
    uint32_t perm; /* lower 12 bits (0644 etc.) */
    uint64_t size;
    int64_t mtime_sec;
    int64_t mtime_nsec;
};

struct fs_shared {
    /* Request */
    uint32_t op;
    uint32_t flags;
    uint32_t mode;
    uint64_t node;
    uint64_t offset;
    uint64_t length;
    int64_t now_sec;
    int64_t now_nsec;
    char path[FS_PATH_MAX];
    char path2[FS_PATH_MAX];
    /* Result (result is a non-negative value or -errno) */
    int64_t result;
    struct fs_stat st;
    /* Read/write data */
    uint8_t data[FS_DATA_MAX];
};
