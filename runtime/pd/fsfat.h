/*
 * The persistence part of the fs PD (fsfat.c). fsserver.c forwards requests under /rails/storage here
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include "fs_protocol.h"

/* Make the blk queues usable (called from init; the volume is mounted on first use) */
void fat_init(void);
/* Whether the path belongs to the fs PD ("rails/storage" and below) */
bool fat_is_path(const char *path);
/* Whether the node number is a FAT file or directory */
bool fat_is_node(uint64_t node);
/* Handle a request (returns the result, like handle in fsserver.c) */
int64_t fat_handle(struct fs_shared *s);
/* Read the disk's configuration area into s->data (FS_OP_CONFIG). Returns the number of bytes */
int64_t fat_read_config(struct fs_shared *s);
/* Read the restart state (FS_RESTART_BLOCK in fs_protocol.h). Set it to 0 if not written. Returns 0 on success */
int fat_restart_get(uint64_t *count, uint64_t *reason, uint64_t *detail);
/* Write the restart state and flush it to disk (FLUSH). Returns 0 on success */
int fat_restart_set(uint64_t count, uint64_t reason, uint64_t detail);
