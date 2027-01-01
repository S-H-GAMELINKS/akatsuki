/*
 * Location of the archive (cpio of the app, gems and the CRuby standard library; ruby_archive.cpio in runtime.mk)
 *
 * Keep in sync with ARCHIVE_VADDR in meta.py. A memory region filled from a file by Microkit (prefill_path, 2MiB pages)
 * is mapped read-only into the ruby PD (embedding it in the ELF, at hundreds of MiB, exhausts the capDL initialiser's space).
 * The size is not passed, so read up to the cpio end marker (TRAILER!!!)
 */
#pragma once

#define AKATSUKI_ARCHIVE_VADDR 0x8000000000ul
/* Upper bound of the range to read (a guard so a broken cpio is not read beyond the mapping; region size rounds up to 2MiB) */
#define AKATSUKI_ARCHIVE_MAX (64ul << 30)
