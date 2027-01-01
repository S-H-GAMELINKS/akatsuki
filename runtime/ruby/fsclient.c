/*
 * Calls to the fs PD (used by bin/rails server)
 *
 * fs.c writes a request to shared memory (struct fs_shared), and the PPC is done here. PPC uses the Microkit
 * headers, so this file is kept separate and compiled with the same flags as services.c.
 *
 * Callers do everything from writing the request to reading the result inside a no-switch section
 * (the shared memory and the seL4 IPC buffer are shared by all threads of the ruby PD).
 */
#include <stdint.h>
#include <microkit.h>
#include "fs_protocol.h"
#include "sys.h"

/* Must match meta.py */
#define FS_CH 11

uintptr_t fs_shared_vaddr;

struct fs_shared *fsc_shared(void)
{
    return (struct fs_shared *)fs_shared_vaddr;
}

int64_t fsc_call(uint32_t op)
{
    struct fs_shared *s = fsc_shared();
    int64_t ns = akatsuki_realtime_ns();
    s->op = op;
    s->now_sec = ns / 1000000000LL;
    s->now_nsec = ns % 1000000000LL;
    microkit_ppcall(FS_CH, microkit_msginfo_new(0, 0));
    return s->result;
}
