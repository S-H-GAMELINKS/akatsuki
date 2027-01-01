/*
 * x86_64 context and stack handling
 */
#pragma once

#include <stdint.h>
#include <sel4/sel4.h>

/* The FXSAVE area (x87, SSE, MXCSR). Of the kernel's XSAVE area (576 bytes), likewise only the x87 and SSE part */
struct fpu_state {
    uint8_t area[512];
} __attribute__((aligned(16)));

/*
 * x86_64 functions assume that (rsp + 8) is a multiple of 16 at entry.
 * They are entered by a jump, so leave 8 bytes for the return address. Also called from the preemptor.
 */
static inline void arch_redirect(seL4_UserContext *c, uintptr_t pc, uintptr_t stack_top)
{
    c->rip = pc;
    c->rsp = (stack_top & ~0xfULL) - 8;
}

/* Called inside the ruby PD. Puts 0 in the return address slot so that returning from entry faults */
static inline void arch_init_thread(seL4_UserContext *c, uintptr_t entry, uintptr_t stack_top, uint64_t arg)
{
    arch_redirect(c, entry, stack_top);
    *(volatile uint64_t *)c->rsp = 0;
    c->rdi = arg;
}
