/*
 * futex constants used by libc++'s src/atomic.cpp (std::atomic wait and notify) (cruby/native.mk passes them to the libc++ build).
 * The seL4 musl has no kernel headers, so only what is used is provided here. Values are the same as Linux's uapi/linux/futex.h.
 * The futex system call is handled by the Akatsuki runtime (runtime/ruby/vsyscall.c)
 */
#ifndef AKATSUKI_LINUX_FUTEX_H
#define AKATSUKI_LINUX_FUTEX_H

#define FUTEX_WAIT 0
#define FUTEX_WAKE 1
#define FUTEX_PRIVATE_FLAG 128
#define FUTEX_WAIT_PRIVATE (FUTEX_WAIT | FUTEX_PRIVATE_FLAG)
#define FUTEX_WAKE_PRIVATE (FUTEX_WAKE | FUTEX_PRIVATE_FLAG)

#endif
