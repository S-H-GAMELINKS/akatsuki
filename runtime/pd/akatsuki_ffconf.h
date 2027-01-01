/*
 * FatFs R0.16 configuration (the fs PD puts /rails/storage on a FAT volume)
 *
 * FatFs's ff.h does not read ffconf.h from its own directory if FFCONF_DEF is already defined. At compile time this
 * file is read first with -include akatsuki_ffconf.h, so the distribution (../vendor/fatfs/source) is used unchanged.
 * The items are the same as in the distribution's ffconf.h. Only changed items are commented.
 */
#define FFCONF_DEF 80386 /* revision of the distribution's ffconf.h */

#define FF_FS_READONLY 0
#define FF_FS_MINIMIZE 0
#define FF_USE_FIND 0
#define FF_USE_MKFS 1    /* on first boot, the fs PD formats an empty partition */
#define FF_USE_FASTSEEK 0
#define FF_USE_EXPAND 0
#define FF_USE_CHMOD 1   /* use f_utime (setting the modification time) */
#define FF_USE_LABEL 0
#define FF_USE_FORWARD 0
#define FF_USE_STRFUNC 0
#define FF_PRINT_LLI 0
#define FF_PRINT_FLOAT 0
#define FF_STRF_ENCODE 0

#define FF_CODE_PAGE 437 /* US English; Japanese file names are not used */

#define FF_USE_LFN 1     /* long file names (e.g. production.sqlite3-journal); the work area is static */
#define FF_MAX_LFN 255
#define FF_LFN_UNICODE 2 /* file names are passed as UTF-8 */
#define FF_LFN_BUF 255
#define FF_SFN_BUF 12
#define FF_FS_RPATH 0    /* the fs PD always passes absolute paths */
#define FF_PATH_DEPTH 10

#define FF_VOLUMES 1
#define FF_STR_VOLUME_ID 0
#define FF_VOLUME_STRS "RAM", "NAND", "CF", "SD", "SD2", "USB", "USB2", "USB3"
#define FF_MULTI_PARTITION 0 /* partitions are handled by the sDDF blk virtualiser; the fs PD sees a single partition */
#define FF_MIN_SS 4096       /* sector size is 4096 bytes, the same as the sDDF blk transfer unit (BLK_TRANSFER_SIZE) */
#define FF_MAX_SS 4096
#define FF_LBA64 0
#define FF_MIN_GPT 0x10000000
#define FF_USE_TRIM 0

#define FF_FS_TINY 0
#define FF_FS_EXFAT 0
#define FF_FS_NORTC 0 /* time is supplied by get_fattime() (the time the ruby PD passes with each request) */
#define FF_NORTC_MON 1
#define FF_NORTC_MDAY 1
#define FF_NORTC_YEAR 2025
#define FF_FS_CRTIME 0
#define FF_FS_NOFSINFO 0
#define FF_FS_LOCK 0      /* the same file shares one FIL inside the fs PD, so FatFs's duplicate check is not used */
#define FF_FS_REENTRANT 0 /* the fs PD handles requests one at a time */
#define FF_FS_TIMEOUT 1000
