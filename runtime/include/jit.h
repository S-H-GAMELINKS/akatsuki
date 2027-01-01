/*
 * Region for YJIT machine code (keep in sync with JIT_VADDR and JIT_SIZE in meta.py)
 *
 * The Ruby PD heap is mapped non-executable, so a dedicated executable (rwx) region is mapped. At startup YJIT
 * reserves an address range for machine code with mmap(PROT_NONE) (rb_jit_reserve_addr_space in jit.c) and switches
 * between writable and executable with mprotect. mem.c hands out PROT_NONE reservations from this region. Akatsuki's
 * mprotect does nothing. The region uses physical memory from the start, so its size is set by memory.jit in
 * akatsuki.yaml (default 48MiB), and YJIT's reservation size is matched to it (ruby_main.c passes the equivalent of
 * --yjit-exec-mem-size). The default is well above what Mastodon uses (about 13MiB)
 */
#pragma once

#include "akatsuki_config.h" /* AKATSUKI_JIT_SIZE (JIT_MIB in runtime.mk; memory.jit in akatsuki.yaml) */

#define AKATSUKI_JIT_VADDR 0x6000000000ul
