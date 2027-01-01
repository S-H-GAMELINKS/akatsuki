/*
 * Replacement for _dl_find_object (a glibc 2.35 function). cruby/Makefile copies it into src/ldso of the seL4 musl and
 * builds it there
 *
 * Exception unwinding (gcc's libgcc_eh) calls this function to find the unwind table for a machine-code address. Users are
 * C++ gem extension exceptions (libc++abi; 2026-12-28) and CRuby's YJIT (Rust). The host gcc's libgcc_eh targets glibc; when
 * this function fails, it treats the address as having no table (it does not search any other way).
 *
 * Akatsuki's ruby PD is a single static ELF with no dynamic linking. We get the location of the .eh_frame_hdr made by the
 * linker (--eh-frame-hdr; an index of .eh_frame) from symbols in the linker script (runtime/ruby/ruby.ld), and return it if
 * the address is inside .text.
 * Until 2026-12-28 this always returned "not found" (unwinding failed and exceptions ended in std::terminate)
 */
#include <stddef.h>

/* Same layout as glibc's <dlfcn.h> (x86_64 has no dlfo_eh_dbase or dlfo_eh_count) */
struct dl_find_object {
    unsigned long long dlfo_flags;
    void *dlfo_map_start;
    void *dlfo_map_end;
    void *dlfo_link_map;
    void *dlfo_eh_frame;
    unsigned long long __dlfo_reserved[7];
};

/* Defined by ruby.ld. Other programs that use musl do not have them, so use weak references */
extern char _text[] __attribute__((weak));
extern char _text_end[] __attribute__((weak));
extern char __akatsuki_eh_frame_hdr[] __attribute__((weak));
extern char __akatsuki_eh_frame_hdr_end[] __attribute__((weak));

int _dl_find_object(void *pc, struct dl_find_object *result)
{
    char *p = pc;
    if (!_text || !_text_end || !__akatsuki_eh_frame_hdr || __akatsuki_eh_frame_hdr == __akatsuki_eh_frame_hdr_end) {
        return -1;
    }
    if (p < _text || p >= _text_end) {
        return -1;
    }
    result->dlfo_flags = 0;
    result->dlfo_map_start = _text;
    result->dlfo_map_end = _text_end;
    result->dlfo_link_map = NULL;
    result->dlfo_eh_frame = __akatsuki_eh_frame_hdr;
    return 0;
}
