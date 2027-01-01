/*
 * Saving and restoring the FPU/SSE registers (x86_64)
 * struct fpu_state is the 512-byte FXSAVE area (16-byte aligned)
 */
    .text

    .globl fpu_save
    .type fpu_save, @function
/* rdi: struct fpu_state * */
fpu_save:
    fxsave64 (%rdi)
    ret
    .size fpu_save, . - fpu_save

    .globl fpu_restore
    .type fpu_restore, @function
/* rdi: const struct fpu_state * */
fpu_restore:
    fxrstor64 (%rdi)
    ret
    .size fpu_restore, . - fpu_restore

/*
 * Saving and restoring only the control values (2026-12-24; voluntary-yield switches, switch_locked in sched.c).
 * A voluntary-yield switch happens at a function call boundary (musl's system calls are function calls through __sysinfo).
 * In the SysV ABI the callee may clobber the XMM registers and the x87 stack (the x87 stack is empty at call boundaries),
 * and the callee preserves only the MXCSR control bits and the x87 control word. They are stored at the same offsets
 * as in the FXSAVE area (x87 control word at 0, MXCSR at 24). Restoring empties the x87 stack with emms (a previously
 * running thread may have been preempted with values left on the x87 stack)
 */
    .globl fpu_save_ctrl
    .type fpu_save_ctrl, @function
/* rdi: struct fpu_state * */
fpu_save_ctrl:
    fnstcw (%rdi)
    stmxcsr 24(%rdi)
    ret
    .size fpu_save_ctrl, . - fpu_save_ctrl

    .globl fpu_restore_ctrl
    .type fpu_restore_ctrl, @function
/* rdi: const struct fpu_state * */
fpu_restore_ctrl:
    emms
    fldcw (%rdi)
    ldmxcsr 24(%rdi)
    ret
    .size fpu_restore_ctrl, . - fpu_restore_ctrl

    .section .note.GNU-stack, "", @progbits
