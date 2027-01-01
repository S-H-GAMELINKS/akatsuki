/*
 * The persistence part of the fs PD: puts /rails/storage on a FAT volume on the NVMe disk
 *
 * Structure:
 *   ruby PD -PPC-> fs PD -sDDF blk queues-> blk_virt PD (partitions) -> blk_driver PD (NVMe) -> disk
 *
 * - The volume is handled with FatFs (../vendor/fatfs, R0.16; configuration in akatsuki_ffconf.h). The disk layer
 *   (disk_read etc.) is implemented here as an sDDF blk client. The FatFs sector is 4096 bytes, the same as the sDDF
 *   transfer unit
 * - The fs PD sees only the first partition of the disk (the sDDF blk virtualiser reads the MBR). The start of the
 *   partition is the configuration area (FS_CONFIG_BLOCKS in fs_protocol.h), and the FAT volume follows it. If it is
 *   empty, it is formatted as FAT here on first use (without relying on the host's mkfs.fat)
 * - However many times the ruby PD opens the same file, the fs PD shares one FIL for it. SQLite opens the database file
 *   per connection, but FatFs keeps file state (size etc.) per FIL, so writing through separate FILs
 *   would make them disagree
 * - Every write is flushed to disk with f_sync (write-through), instead of passing fsync to the fs PD
 *
 * Waiting: blk requests are issued from inside PPC handling (protected), spinning on seL4_Yield until the response
 * arrives. The blk virtualiser and driver have higher priority than the fs PD, so they run as soon as they are
 * notified. The ruby PD is blocked in the PPC (a no-switch section), so no other requests arrive meanwhile.
 */
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <os/sddf.h>
#include <sddf/blk/config.h>
#include <sddf/blk/queue.h>
#include <sddf/blk/storage_info.h>
#include <sddf/timer/client.h>
#include <sddf/timer/config.h>
#include "ff.h"
#include "diskio.h"
#include "akatsuki_config.h"
#include "fs_protocol.h"
#include "fsfat.h"

__attribute__((__section__(".blk_client_config"))) blk_client_config_t blk_config;
/* Wait for the disk to become ready, with a timeout (disk_initialize) */
__attribute__((__section__(".timer_client_config"))) timer_client_config_t timer_config;

/* Linux errno values */
#define E_NOENT 2
#define E_IO 5
#define E_ACCES 13
#define E_EXIST 17
#define E_NOTDIR 20
#define E_ISDIR 21
#define E_INVAL 22
#define E_MFILE 24
#define E_NOSPC 28
#define E_ROFS 30
#define E_NAMETOOLONG 36
#define E_NOTEMPTY 39

/* <app>/storage (the app location is WORKDIR in the Dockerfile; APP_ROOT in runtime.mk; rails/storage for Rails) */
#define FAT_PREFIX AKATSUKI_APP_ROOT "/storage"
#define FAT_PREFIX_LEN (sizeof(FAT_PREFIX) - 1)
#define FAT_NODE_BASE 0x100000u
#define FAT_MAX_NODES 32

/* FAT files and directories open in the fs PD (node number is FAT_NODE_BASE + index) */
struct fat_node {
    bool used;
    bool dir;
    bool fil_open;
    char path[FS_PATH_MAX]; /* FatFs path (e.g. "/production.sqlite3") */
    FIL fil;
};

static struct fat_node fnodes[FAT_MAX_NODES];
static FATFS fatfs;
static int fat_state; /* 0: not yet, 1: usable, -1: unusable */
static blk_queue_handle_t blk_queue;
static int64_t now_sec; /* used by get_fattime (the time the ruby PD passes with each request) */

/* ---- Time ---- */

static int64_t days_from_civil(int64_t y, unsigned m, unsigned d)
{
    y -= m <= 2;
    int64_t era = (y >= 0 ? y : y - 399) / 400;
    unsigned yoe = (unsigned)(y - era * 400);
    unsigned doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + (int64_t)doe - 719468;
}

static void civil_from_days(int64_t z, int64_t *y, unsigned *m, unsigned *d)
{
    z += 719468;
    int64_t era = (z >= 0 ? z : z - 146096) / 146097;
    unsigned doe = (unsigned)(z - era * 146097);
    unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int64_t yy = (int64_t)yoe + era * 400;
    unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    unsigned mp = (5 * doy + 2) / 153;
    *d = doy - (153 * mp + 2) / 5 + 1;
    *m = mp < 10 ? mp + 3 : mp - 9;
    *y = yy + (*m <= 2);
}

/* FAT date and time (treated as UTC; seconds in 2-second units) */
static void to_fat_time(int64_t t, WORD *fdate, WORD *ftime)
{
    int64_t y;
    unsigned m, d;
    int64_t days = t / 86400;
    int64_t secs = t % 86400;
    civil_from_days(days, &y, &m, &d);
    if (y < 1980) {
        y = 1980;
        m = 1;
        d = 1;
        secs = 0;
    }
    *fdate = (WORD)(((y - 1980) << 9) | (m << 5) | d);
    *ftime = (WORD)(((secs / 3600) << 11) | (((secs / 60) % 60) << 5) | ((secs % 60) / 2));
}

static int64_t from_fat_time(WORD fdate, WORD ftime)
{
    int64_t days = days_from_civil(1980 + (fdate >> 9), (fdate >> 5) & 15, fdate & 31);
    return days * 86400 + (ftime >> 11) * 3600 + ((ftime >> 5) & 63) * 60 + (ftime & 31) * 2;
}

DWORD get_fattime(void)
{
    WORD fdate, ftime;
    to_fat_time(now_sec, &fdate, &ftime);
    return ((DWORD)fdate << 16) | ftime;
}

/* Used by FatFs (not in sDDF's small libc; ff.c is compiled with -Dstrchr=__builtin_strchr) */
char *strchr(const char *s, int c)
{
    for (;; s++) {
        if (*s == (char)c) {
            return (char *)s;
        }
        if (*s == '\0') {
            return 0;
        }
    }
}

/* ---- Disk layer (sDDF blk client) ---- */

static blk_storage_info_t *storage_info(void)
{
    return (blk_storage_info_t *)blk_config.virt.storage_info.vaddr;
}

/*
 * The first FS_CONFIG_BLOCKS blocks of the partition are the configuration area (fs_protocol.h). The FAT volume uses
 * the blocks after it as sectors numbered from 0 (disk_read, disk_write and GET_SECTOR_COUNT apply the offset)
 */
#define FAT_FIRST_BLOCK FS_CONFIG_BLOCKS

/* Issue one request and wait for the response. Returns 0 on success */
static int blk_do(blk_req_code_t code, uint64_t block, uint16_t count)
{
    if (blk_enqueue_req(&blk_queue, code, 0, block, count, 0) != 0) {
        return -1;
    }
    sddf_notify(blk_config.virt.id);
    while (blk_queue_empty_resp(&blk_queue)) {
        seL4_Yield();
    }
    blk_resp_status_t status;
    uint16_t done;
    uint32_t id;
    blk_dequeue_resp(&blk_queue, &status, &done, &id);
    return status == BLK_RESP_OK ? 0 : -1;
}

/* Number of sectors that fit in the data region at once */
static UINT max_sectors(void)
{
    UINT n = (UINT)(blk_config.data.size / BLK_TRANSFER_SIZE);
    return n > 0xffff ? 0xffff : n;
}

DSTATUS disk_status(BYTE pdrv)
{
    return (pdrv == 0 && blk_storage_is_ready(storage_info())) ? 0 : STA_NOINIT;
}

/*
 * Wait for the disk to become ready (the blk virtualiser has finished reading the partition table). For disks whose
 * partition table is unusable (e.g. GRUB's table on the boot disk), the virtualiser never reports ready, so give up
 * after DISK_READY_TIMEOUT_NS (no usable data disk)
 */
#define DISK_READY_TIMEOUT_NS (30ull * 1000 * 1000 * 1000)
static int disk_ready_state; /* 0: not yet, 1: ready, -1: gave up */

DSTATUS disk_initialize(BYTE pdrv)
{
    if (pdrv != 0) {
        return STA_NOINIT;
    }
    if (disk_ready_state != 0) {
        return disk_ready_state > 0 ? 0 : STA_NOINIT;
    }
    uint64_t start = sddf_timer_time_now(timer_config.driver_id);
    while (!blk_storage_is_ready(storage_info())) {
        if (sddf_timer_time_now(timer_config.driver_id) - start > DISK_READY_TIMEOUT_NS) {
            microkit_dbg_puts("fs: ERROR: the data disk did not become ready (no usable partition table)\n");
            disk_ready_state = -1;
            return STA_NOINIT;
        }
        seL4_Yield();
    }
    disk_ready_state = 1;
    return 0;
}

DRESULT disk_read(BYTE pdrv, BYTE *buff, LBA_t sector, UINT count)
{
    (void)pdrv;
    while (count > 0) {
        UINT n = count < max_sectors() ? count : max_sectors();
        if (blk_do(BLK_REQ_READ, FAT_FIRST_BLOCK + sector, (uint16_t)n) != 0) {
            return RES_ERROR;
        }
        memcpy(buff, (void *)blk_config.data.vaddr, (size_t)n * BLK_TRANSFER_SIZE);
        buff += (size_t)n * BLK_TRANSFER_SIZE;
        sector += n;
        count -= n;
    }
    return RES_OK;
}

DRESULT disk_write(BYTE pdrv, const BYTE *buff, LBA_t sector, UINT count)
{
    (void)pdrv;
    if (storage_info()->read_only) {
        return RES_WRPRT;
    }
    while (count > 0) {
        UINT n = count < max_sectors() ? count : max_sectors();
        memcpy((void *)blk_config.data.vaddr, buff, (size_t)n * BLK_TRANSFER_SIZE);
        if (blk_do(BLK_REQ_WRITE, FAT_FIRST_BLOCK + sector, (uint16_t)n) != 0) {
            return RES_ERROR;
        }
        buff += (size_t)n * BLK_TRANSFER_SIZE;
        sector += n;
        count -= n;
    }
    return RES_OK;
}

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buff)
{
    (void)pdrv;
    switch (cmd) {
    case CTRL_SYNC:
        return blk_do(BLK_REQ_FLUSH, 0, 0) == 0 ? RES_OK : RES_ERROR;
    case GET_SECTOR_COUNT:
        *(LBA_t *)buff = storage_info()->capacity > FAT_FIRST_BLOCK ? (LBA_t)(storage_info()->capacity - FAT_FIRST_BLOCK) : 0;
        return RES_OK;
    case GET_SECTOR_SIZE:
        *(WORD *)buff = BLK_TRANSFER_SIZE;
        return RES_OK;
    case GET_BLOCK_SIZE:
        *(DWORD *)buff = 1;
        return RES_OK;
    default:
        return RES_PARERR;
    }
}

/* ---- Volume ---- */

static int64_t fr_errno(FRESULT r)
{
    switch (r) {
    case FR_OK:
        return 0;
    case FR_NO_FILE:
    case FR_NO_PATH:
        return -E_NOENT;
    case FR_EXIST:
        return -E_EXIST;
    case FR_DENIED:
        return -E_ACCES;
    case FR_INVALID_NAME:
        return -E_INVAL;
    case FR_WRITE_PROTECTED:
        return -E_ROFS;
    case FR_TOO_MANY_OPEN_FILES:
        return -E_MFILE;
    default:
        return -E_IO;
    }
}

void fat_init(void)
{
    blk_queue_init(&blk_queue, blk_config.virt.req_queue.vaddr, blk_config.virt.resp_queue.vaddr,
                   blk_config.virt.num_buffers);
}

/*
 * Whether the Akatsuki data disk mark (FS_CONFIG_MAGIC at the start of the configuration area; fs_protocol.h) is
 * present. Read only once. A disk without the mark may be the boot disk or another disk attached by mistake, so it is
 * neither formatted nor written
 */
static int disk_mark; /* 0: not yet, 1: present, -1: absent (or unreadable) */

static bool disk_marked(void)
{
    if (disk_mark != 0) {
        return disk_mark > 0;
    }
    disk_mark = -1;
    if (!blk_config_check_magic(&blk_config)) {
        microkit_dbg_puts("fs: blk client config is missing\n");
        return false;
    }
    if (disk_initialize(0) != 0 || blk_do(BLK_REQ_READ, 0, 1) != 0) {
        microkit_dbg_puts("fs: cannot read the data disk\n");
        return false;
    }
    if (memcmp((const void *)blk_config.data.vaddr, FS_CONFIG_MAGIC, sizeof(FS_CONFIG_MAGIC) - 1) != 0) {
        microkit_dbg_puts("fs: ERROR: the disk has no Akatsuki mark (it was not made by akatsuki disk create); "
                          "not using it, so that a wrong disk is not formatted\n");
        return false;
    }
    disk_mark = 1;
    return true;
}

/* Mount on first use (waits for the disk to become ready, so not done in init) */
static bool fat_ready(void)
{
    if (fat_state != 0) {
        return fat_state > 0;
    }
    fat_state = -1;
    if (!disk_marked()) {
        return false;
    }
    FRESULT r = f_mount(&fatfs, "", 1);
    if (r == FR_NO_FILESYSTEM) {
        microkit_dbg_puts("fs: no FAT volume on the disk, formatting it\n");
        static BYTE work[FF_MAX_SS * 4];
        MKFS_PARM opt = { FM_ANY | FM_SFD, 0, 0, 0, 0 };
        r = f_mkfs("", &opt, work, sizeof(work));
        if (r == FR_OK) {
            r = f_mount(&fatfs, "", 1);
        }
    }
    if (r != FR_OK) {
        microkit_dbg_puts("fs: cannot mount the FAT volume\n");
        return false;
    }
    microkit_dbg_puts("fs: FAT volume mounted on /" FAT_PREFIX " (sDDF blk)\n");
    fat_state = 1;
    return true;
}

/* ---- Configuration area ---- */

int64_t fat_read_config(struct fs_shared *s)
{
    if (!blk_config_check_magic(&blk_config)) {
        return -E_IO;
    }
    if (!disk_marked()) {
        return -FS_ERR_NOT_AKATSUKI_DISK;
    }
    const size_t magic_len = sizeof(FS_CONFIG_MAGIC) - 1;
    /* Read enough blocks for the body (up to FS_DATA_MAX) and the leading line */
    const size_t want = magic_len + FS_DATA_MAX;
    size_t blocks = (want + BLK_TRANSFER_SIZE - 1) / BLK_TRANSFER_SIZE;
    if (blocks > FS_CONFIG_BLOCKS) {
        blocks = FS_CONFIG_BLOCKS;
    }
    size_t got = 0;   /* bytes of the body copied to s->data */
    bool done = false;
    for (size_t b = 0; b < blocks && !done;) {
        size_t n = blocks - b < max_sectors() ? blocks - b : max_sectors();
        if (blk_do(BLK_REQ_READ, b, (uint16_t)n) != 0) {
            return -E_IO;
        }
        const char *src = (const char *)blk_config.data.vaddr;
        size_t len = n * BLK_TRANSFER_SIZE;
        if (b == 0) {
            if (memcmp(src, FS_CONFIG_MAGIC, magic_len) != 0) {
                return 0; /* no configuration area (empty) */
            }
            src += magic_len;
            len -= magic_len;
        }
        for (size_t k = 0; k < len && got < FS_DATA_MAX; k++) {
            if (src[k] == '\0') {
                done = true;
                break;
            }
            s->data[got++] = (uint8_t)src[k];
        }
        if (got >= FS_DATA_MAX) {
            done = true;
        }
        b += n;
    }
    /* Do not leave secrets in the data region (shared with the blk virtualiser) */
    memset((void *)blk_config.data.vaddr, 0, blk_config.data.size);
    return (int64_t)got;
}

/* ---- Restart state (FS_RESTART_BLOCK in fs_protocol.h) ---- */

int fat_restart_get(uint64_t *count, uint64_t *reason, uint64_t *detail)
{
    *count = 0;
    *reason = 0;
    *detail = 0;
    if (!blk_config_check_magic(&blk_config)) {
        return -1;
    }
    if (disk_initialize(0) != 0 || blk_do(BLK_REQ_READ, FS_RESTART_BLOCK, 1) != 0) {
        return -1;
    }
    const uint8_t *p = (const uint8_t *)blk_config.data.vaddr;
    const size_t magic_len = sizeof(FS_RESTART_MAGIC) - 1;
    if (memcmp(p, FS_RESTART_MAGIC, magic_len) == 0) {
        memcpy(count, p + magic_len, 8);
        memcpy(reason, p + magic_len + 8, 8);
        memcpy(detail, p + magic_len + 16, 8);
    }
    return 0;
}

int fat_restart_set(uint64_t count, uint64_t reason, uint64_t detail)
{
    if (!blk_config_check_magic(&blk_config) || storage_info()->read_only || !disk_marked()) {
        return -1;
    }
    uint8_t *p = (uint8_t *)blk_config.data.vaddr;
    const size_t magic_len = sizeof(FS_RESTART_MAGIC) - 1;
    memset(p, 0, BLK_TRANSFER_SIZE);
    memcpy(p, FS_RESTART_MAGIC, magic_len);
    memcpy(p + magic_len, &count, 8);
    memcpy(p + magic_len + 8, &reason, 8);
    memcpy(p + magic_len + 16, &detail, 8);
    if (blk_do(BLK_REQ_WRITE, FS_RESTART_BLOCK, 1) != 0) {
        return -1;
    }
    /* Before reset, flush it out of the VMM's write cache */
    return blk_do(BLK_REQ_FLUSH, 0, 0);
}

/* ---- Paths and nodes ---- */

bool fat_is_path(const char *path)
{
    return strncmp(path, FAT_PREFIX, FAT_PREFIX_LEN) == 0 && (path[FAT_PREFIX_LEN] == '\0' || path[FAT_PREFIX_LEN] == '/');
}

bool fat_is_node(uint64_t node)
{
    return node >= FAT_NODE_BASE && node < FAT_NODE_BASE + FAT_MAX_NODES;
}

/* Convert an fs PD path ("rails/storage/x") to a FatFs path ("/x") */
static int64_t fat_path(const char *path, char *out)
{
    const char *rest = path + FAT_PREFIX_LEN; /* "" or "/x" */
    size_t n = strlen(rest);
    if (n + 2 > FS_PATH_MAX) {
        return -E_NAMETOOLONG;
    }
    if (n == 0) {
        out[0] = '/';
        out[1] = '\0';
    } else {
        memcpy(out, rest, n + 1);
    }
    return 0;
}

static bool is_root(const char *fpath)
{
    return fpath[0] == '/' && fpath[1] == '\0';
}

static struct fat_node *find_node(const char *fpath)
{
    for (int i = 0; i < FAT_MAX_NODES; i++) {
        if (fnodes[i].used && strcmp(fnodes[i].path, fpath) == 0) {
            return &fnodes[i];
        }
    }
    return 0;
}

static struct fat_node *alloc_node(const char *fpath, bool dir)
{
    struct fat_node *n = find_node(fpath);
    if (n) {
        return n;
    }
    for (int i = 0; i < FAT_MAX_NODES; i++) {
        if (!fnodes[i].used) {
            /* Entries of closed directories can be reused */
            n = &fnodes[i];
            break;
        }
    }
    if (!n) {
        /* If none is free, free the entries of directories and closed files */
        for (int i = 0; i < FAT_MAX_NODES; i++) {
            if (!fnodes[i].fil_open) {
                n = &fnodes[i];
                break;
            }
        }
        if (!n) {
            return 0;
        }
    }
    memset(n, 0, sizeof(*n));
    n->used = true;
    n->dir = dir;
    memcpy(n->path, fpath, strlen(fpath) + 1);
    return n;
}

static void close_node(struct fat_node *n)
{
    if (n && n->fil_open) {
        f_close(&n->fil);
        n->fil_open = false;
    }
}

static void drop_node(struct fat_node *n)
{
    if (n) {
        close_node(n);
        n->used = false;
    }
}

static uint64_t node_id(struct fat_node *n)
{
    return FAT_NODE_BASE + (uint64_t)(n - fnodes);
}

static struct fat_node *node_of(uint64_t id)
{
    if (!fat_is_node(id) || !fnodes[id - FAT_NODE_BASE].used) {
        return 0;
    }
    return &fnodes[id - FAT_NODE_BASE];
}

static int64_t ensure_open(struct fat_node *n)
{
    if (n->dir) {
        return -E_ISDIR;
    }
    if (n->fil_open) {
        return 0;
    }
    FRESULT r = f_open(&n->fil, n->path, FA_READ | FA_WRITE | FA_OPEN_EXISTING);
    if (r != FR_OK) {
        return fr_errno(r);
    }
    n->fil_open = true;
    return 0;
}

static void fill_root_stat(struct fs_stat *st)
{
    memset(st, 0, sizeof(*st));
    st->node = FAT_NODE_BASE + FAT_MAX_NODES; /* the root is not put in the node table */
    st->type = FS_TYPE_DIR;
    st->perm = 0755;
    st->size = 4096;
}

static void fill_info_stat(const FILINFO *fi, uint64_t node, struct fs_stat *st)
{
    memset(st, 0, sizeof(*st));
    st->node = node;
    st->type = (fi->fattrib & AM_DIR) ? FS_TYPE_DIR : FS_TYPE_REG;
    st->perm = (fi->fattrib & AM_DIR) ? 0755 : 0644;
    st->size = (fi->fattrib & AM_DIR) ? 4096 : fi->fsize;
    st->mtime_sec = from_fat_time(fi->fdate, fi->ftime);
}

/* stat of a path. The node number is the open node's number if open, otherwise a provisional number derived from the
 * name */
static int64_t stat_path(const char *fpath, struct fs_stat *st)
{
    if (is_root(fpath)) {
        fill_root_stat(st);
        return 0;
    }
    FILINFO fi;
    FRESULT r = f_stat(fpath, &fi);
    if (r != FR_OK) {
        return fr_errno(r);
    }
    struct fat_node *n = find_node(fpath);
    uint64_t node = n ? node_id(n) : FAT_NODE_BASE + FAT_MAX_NODES + 1;
    fill_info_stat(&fi, node, st);
    if (n && n->fil_open) {
        st->size = f_size(&n->fil);
    }
    return 0;
}

/* ---- Request handling ---- */

static int64_t op_open(struct fs_shared *s, const char *fpath)
{
    struct fs_stat st;
    int64_t r = stat_path(fpath, &st);
    if (r == 0) {
        if ((s->flags & FS_O_CREAT) && (s->flags & FS_O_EXCL)) {
            return -E_EXIST;
        }
        if (st.type == FS_TYPE_DIR) {
            /* Directories (including the root) are also put in the node table so READDIR works */
            struct fat_node *n = alloc_node(fpath, true);
            if (!n) {
                return -E_MFILE;
            }
            s->st = st;
            s->st.node = node_id(n);
            return (int64_t)node_id(n);
        }
        if (s->flags & FS_O_DIRECTORY) {
            return -E_NOTDIR;
        }
        struct fat_node *n = alloc_node(fpath, false);
        if (!n) {
            return -E_MFILE;
        }
        r = ensure_open(n);
        if (r < 0) {
            drop_node(n);
            return r;
        }
        if (s->flags & FS_O_TRUNC) {
            f_lseek(&n->fil, 0);
            f_truncate(&n->fil);
            f_sync(&n->fil);
        }
        s->st = st;
        s->st.node = node_id(n);
        s->st.size = f_size(&n->fil);
        return (int64_t)node_id(n);
    }
    if (r != -E_NOENT || !(s->flags & FS_O_CREAT)) {
        return r;
    }
    struct fat_node *n = alloc_node(fpath, false);
    if (!n) {
        return -E_MFILE;
    }
    FRESULT fr = f_open(&n->fil, fpath, FA_READ | FA_WRITE | FA_CREATE_NEW);
    if (fr != FR_OK) {
        drop_node(n);
        return fr_errno(fr);
    }
    n->fil_open = true;
    f_sync(&n->fil);
    memset(&s->st, 0, sizeof(s->st));
    s->st.node = node_id(n);
    s->st.type = FS_TYPE_REG;
    s->st.perm = 0644;
    s->st.mtime_sec = now_sec;
    return (int64_t)node_id(n);
}

static int64_t op_read(struct fs_shared *s)
{
    struct fat_node *n = node_of(s->node);
    if (!n) {
        return -E_INVAL;
    }
    int64_t r = ensure_open(n);
    if (r < 0) {
        return r;
    }
    if (s->offset >= f_size(&n->fil)) {
        return 0;
    }
    UINT len = (UINT)(s->length < FS_DATA_MAX ? s->length : FS_DATA_MAX);
    UINT got = 0;
    FRESULT fr = f_lseek(&n->fil, (FSIZE_t)s->offset);
    if (fr == FR_OK) {
        fr = f_read(&n->fil, s->data, len, &got);
    }
    return fr == FR_OK ? (int64_t)got : fr_errno(fr);
}

/* Fill from the end of the file up to at with zeros (FatFs extends with undefined contents when lseek goes past the
 * end) */
static FRESULT zero_fill(FIL *fp, FSIZE_t at)
{
    static const BYTE zeros[512];
    FSIZE_t size = f_size(fp);
    FRESULT fr = f_lseek(fp, size);
    while (fr == FR_OK && size < at) {
        UINT n = (UINT)((at - size) < sizeof(zeros) ? (at - size) : sizeof(zeros));
        UINT done = 0;
        fr = f_write(fp, zeros, n, &done);
        if (done != n) {
            return fr == FR_OK ? FR_DENIED : fr;
        }
        size += n;
    }
    return fr;
}

static int64_t op_write(struct fs_shared *s)
{
    struct fat_node *n = node_of(s->node);
    if (!n || s->length > FS_DATA_MAX) {
        return -E_INVAL;
    }
    int64_t r = ensure_open(n);
    if (r < 0) {
        return r;
    }
    FRESULT fr = FR_OK;
    if (s->offset > f_size(&n->fil)) {
        fr = zero_fill(&n->fil, (FSIZE_t)s->offset);
    }
    UINT done = 0;
    if (fr == FR_OK) {
        fr = f_lseek(&n->fil, (FSIZE_t)s->offset);
    }
    if (fr == FR_OK) {
        fr = f_write(&n->fil, s->data, (UINT)s->length, &done);
    }
    if (fr == FR_OK) {
        fr = f_sync(&n->fil);
    }
    if (fr != FR_OK) {
        return fr_errno(fr);
    }
    return done < s->length ? (done ? (int64_t)done : -E_NOSPC) : (int64_t)done;
}

static int64_t op_truncate(struct fs_shared *s)
{
    struct fat_node *n = node_of(s->node);
    if (!n) {
        return -E_INVAL;
    }
    int64_t r = ensure_open(n);
    if (r < 0) {
        return r;
    }
    FRESULT fr;
    if (s->length < f_size(&n->fil)) {
        fr = f_lseek(&n->fil, (FSIZE_t)s->length);
        if (fr == FR_OK) {
            fr = f_truncate(&n->fil);
        }
    } else {
        fr = zero_fill(&n->fil, (FSIZE_t)s->length);
    }
    if (fr == FR_OK) {
        fr = f_sync(&n->fil);
    }
    return fr_errno(fr);
}

static int64_t op_stat(struct fs_shared *s, const char *fpath)
{
    if (s->node != FS_NODE_NONE) {
        struct fat_node *n = node_of(s->node);
        if (!n) {
            return -E_INVAL;
        }
        int64_t r = stat_path(n->path, &s->st);
        if (r == 0) {
            s->st.node = s->node;
        }
        return r;
    }
    return stat_path(fpath, &s->st);
}

static int64_t op_mkdir(const char *fpath)
{
    if (is_root(fpath)) {
        return -E_EXIST;
    }
    return fr_errno(f_mkdir(fpath));
}

static int64_t op_remove(const char *fpath, bool dir)
{
    struct fs_stat st;
    int64_t r = stat_path(fpath, &st);
    if (r < 0) {
        return r;
    }
    if (is_root(fpath)) {
        return -E_INVAL;
    }
    if (dir && st.type != FS_TYPE_DIR) {
        return -E_NOTDIR;
    }
    if (!dir && st.type == FS_TYPE_DIR) {
        return -E_ISDIR;
    }
    drop_node(find_node(fpath)); /* close the open FIL before deleting */
    FRESULT fr = f_unlink(fpath);
    if (fr == FR_DENIED && dir) {
        return -E_NOTEMPTY;
    }
    return fr_errno(fr);
}

static int64_t op_rename(const char *from, const char *to)
{
    struct fs_stat st;
    int64_t r = stat_path(from, &st);
    if (r < 0) {
        return r;
    }
    struct fs_stat tst;
    if (stat_path(to, &tst) == 0) {
        /* Overwrite (as on Linux, a file replaces a file, and an empty directory replaces a directory) */
        if (tst.type == FS_TYPE_DIR && st.type != FS_TYPE_DIR) {
            return -E_ISDIR;
        }
        if (tst.type != FS_TYPE_DIR && st.type == FS_TYPE_DIR) {
            return -E_NOTDIR;
        }
        drop_node(find_node(to));
        FRESULT fr = f_unlink(to);
        if (fr != FR_OK) {
            return fr == FR_DENIED ? -E_NOTEMPTY : fr_errno(fr);
        }
    }
    /* The FIL remembers the position of its directory entry, so close it before renaming (it is reopened on next
     * use) */
    struct fat_node *n = find_node(from);
    close_node(n);
    FRESULT fr = f_rename(from, to);
    if (fr == FR_OK && n) {
        memcpy(n->path, to, strlen(to) + 1);
    }
    return fr_errno(fr);
}

static int64_t op_readdir(struct fs_shared *s)
{
    struct fat_node *n = node_of(s->node);
    if (!n || !n->dir) {
        return -E_NOTDIR;
    }
    /* offset is a 1-based position. Skip that number minus 1 entries */
    uint64_t skip = s->offset ? s->offset - 1 : 0;
    DIR dir;
    FRESULT fr = f_opendir(&dir, n->path);
    if (fr != FR_OK) {
        return fr_errno(fr);
    }
    FILINFO fi;
    uint64_t i = 0;
    for (;;) {
        fr = f_readdir(&dir, &fi);
        if (fr != FR_OK || fi.fname[0] == '\0') {
            f_closedir(&dir);
            s->offset = 0;
            return fr == FR_OK ? 0 : fr_errno(fr);
        }
        if (i++ >= skip) {
            break;
        }
    }
    f_closedir(&dir);
    size_t len = strlen(fi.fname);
    memcpy(s->path, fi.fname, len + 1);
    fill_info_stat(&fi, FAT_NODE_BASE + FAT_MAX_NODES + 2 + i, &s->st);
    s->offset = skip + 2;
    return 1;
}

static int64_t op_utimes(struct fs_shared *s, const char *fpath)
{
    if (s->node != FS_NODE_NONE) {
        struct fat_node *n = node_of(s->node);
        if (!n) {
            return -E_INVAL;
        }
        fpath = n->path;
    }
    if (is_root(fpath)) {
        return 0;
    }
    FILINFO fi;
    memset(&fi, 0, sizeof(fi));
    to_fat_time(now_sec, &fi.fdate, &fi.ftime);
    return fr_errno(f_utime(fpath, &fi));
}

int64_t fat_handle(struct fs_shared *s)
{
    if (!fat_ready()) {
        return -E_IO;
    }
    now_sec = s->now_sec;
    char fpath[FS_PATH_MAX];
    char fpath2[FS_PATH_MAX];
    fpath[0] = '\0';
    if (fat_is_path(s->path)) {
        int64_t r = fat_path(s->path, fpath);
        if (r < 0) {
            return r;
        }
    }
    switch (s->op) {
    case FS_OP_OPEN:
        return op_open(s, fpath);
    case FS_OP_READ:
        return op_read(s);
    case FS_OP_WRITE:
        return op_write(s);
    case FS_OP_STAT:
        return op_stat(s, fpath);
    case FS_OP_MKDIR:
        return op_mkdir(fpath);
    case FS_OP_RMDIR:
        return op_remove(fpath, true);
    case FS_OP_UNLINK:
        return op_remove(fpath, false);
    case FS_OP_RENAME: {
        int64_t r = fat_path(s->path2, fpath2);
        if (r < 0) {
            return r;
        }
        return op_rename(fpath, fpath2);
    }
    case FS_OP_TRUNCATE:
        return op_truncate(s);
    case FS_OP_READDIR:
        return op_readdir(s);
    case FS_OP_UTIMES:
        return op_utimes(s, fpath);
    default:
        return -E_INVAL;
    }
}
