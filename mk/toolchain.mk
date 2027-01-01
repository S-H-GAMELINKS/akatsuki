# C toolchain for the Akatsuki runtime
#
# The compiler is clang (same as sDDF's own procedure; docs/spec.md Q-22).
#   - sDDF components and preemptor:  --target=x86_64-none-elf (same as sDDF's clang.mk)
#   - ruby PD files:                  --target=x86_64-linux-musl (compiled with musl headers)
# The linker, ar and objcopy are GNU binutils (the build container has no ld.lld).
# musl and CRuby are built in ../cruby with gcc (musl-gcc), because musl-gcc relies on gcc-specific mechanisms.
#
# If clang is not found, emit a warning and fall back to gcc.

CLANG ?= $(firstword $(foreach n,clang clang-20 clang-19 clang-18,$(shell command -v $(n) 2> /dev/null)))

ifneq ($(shell command -v x86_64-linux-gnu-ld 2> /dev/null),)
    BINUTILS_PREFIX ?= x86_64-linux-gnu-
endif
LD := $(BINUTILS_PREFIX)ld
AR := $(BINUTILS_PREFIX)ar
OBJCOPY := $(BINUTILS_PREFIX)objcopy

ifneq ($(strip $(CLANG)),)
    CC := $(CLANG)
    TARGET_SDDF := --target=x86_64-none-elf
    TARGET_RUBY := --target=x86_64-linux-musl
    CC_KIND := clang
else
    $(warning clang not found, using gcc)
    CC := $(BINUTILS_PREFIX)gcc
    TARGET_SDDF :=
    TARGET_RUBY :=
    CC_KIND := gcc
endif
LIBGCC := $(shell $(BINUTILS_PREFIX)gcc -print-libgcc-file-name 2> /dev/null)
# Exception unwinding (_Unwind_*). Used by C++ gem extensions (libc++abi) and CRuby's YJIT (Rust std). Added only to the
# ruby PD link (runtime.mk). It is gcc's glibc-targeted version, so it finds unwind tables with _dl_find_object (we added
# one that returns the ruby PD's .eh_frame_hdr to the seL4 musl; cruby/musl-extra)
LIBGCC_EH := $(shell $(BINUTILS_PREFIX)gcc -print-file-name=libgcc_eh.a 2> /dev/null)
