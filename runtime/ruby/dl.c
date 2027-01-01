/*
 * dlopen and dlsym (Ruby PD; docs/spec.md §10.6)
 *
 * Akatsuki has no dynamic linking (the Ruby PD is a single static ELF). dlopen in musl's static libc always fails.
 * The ffi gem opens libraries with dlopen and looks up functions with dlsym (ffi_lib, attach_function). So
 * libraries that gems build for themselves for ffi (ffi-compiler Rakefiles, e.g. llhttp-ext in llhttp-ffi) are
 * statically linked by akatsuki gemext, which also generates a table of function names and addresses
 * (akatsuki_ffi_libraries in gemext_init.c). This file looks up that table:
 *
 *   dlopen(path)     the table named by the last component of path without lib and .so onward (libllhttp-ext.so ->
 *                    llhttp-ext). Fails if there is none (the same LoadError as when the library is not installed in
 *                    Docker). NULL (the current process; FFI::CURRENT_PROCESS in ffi) means all tables
 *   dlsym(h, name)   name in that table. RTLD_DEFAULT (NULL) means all tables
 *
 * External libraries that gems open with ffi (libvips for ruby-vips, etc.) cannot be opened here.
 * ffi-compiler's Loader.find searches for the library file, so tools/bundle_install.rb places a marker file
 * with the same name (its contents are unused) in the gem's extension directory.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

/* Same shape as what write_init in lib/akatsuki/gemext.rb generates */
struct akatsuki_ffi_symbol {
    const char *name;
    void *address;
};

struct akatsuki_ffi_library {
    const char *name; /* ffi-compiler library name (llhttp-ext) */
    const struct akatsuki_ffi_symbol *symbols;
    unsigned long count;
};

/* Terminated by an entry whose name is 0. May be absent in configurations that specify gem C extensions by hand
 * (GEMEXT_MODE=manual) */
extern const struct akatsuki_ffi_library akatsuki_ffi_libraries[] __attribute__((weak));

static char error_text[256];
static int error_set;

static void set_error(const char *what, const char *name)
{
    snprintf(error_text, sizeof(error_text), "%s: %s (Akatsuki links libraries statically; only the libraries "
             "that gems build for ffi are available)", name ? name : "(null)", what);
    error_set = 1;
}

/* All tables (dlopen(NULL) and RTLD_DEFAULT) */
static const char global_handle;
#define GLOBAL ((void *)&global_handle)

void *dlopen(const char *file, int mode)
{
    (void)mode;
    if (!file) {
        return GLOBAL;
    }
    const char *base = strrchr(file, '/');
    base = base ? base + 1 : file;
    if (strncmp(base, "lib", 3) == 0) {
        base += 3;
    }
    size_t len = strlen(base);
    const char *so = strstr(base, ".so");
    if (so) {
        len = (size_t)(so - base);
    }
    if (akatsuki_ffi_libraries) {
        for (const struct akatsuki_ffi_library *l = akatsuki_ffi_libraries; l->name; l++) {
            if (strlen(l->name) == len && strncmp(l->name, base, len) == 0) {
                return (void *)l;
            }
        }
    }
    set_error("cannot open shared object file", file);
    return NULL;
}

static void *find(const struct akatsuki_ffi_library *l, const char *name)
{
    for (unsigned long i = 0; i < l->count; i++) {
        if (strcmp(l->symbols[i].name, name) == 0) {
            return l->symbols[i].address;
        }
    }
    return NULL;
}

void *dlsym(void *restrict handle, const char *restrict name)
{
    void *p = NULL;
    if (handle == GLOBAL || handle == RTLD_DEFAULT || handle == RTLD_NEXT) {
        if (akatsuki_ffi_libraries) {
            for (const struct akatsuki_ffi_library *l = akatsuki_ffi_libraries; l->name && !p; l++) {
                p = find(l, name);
            }
        }
    } else if (handle) {
        p = find((const struct akatsuki_ffi_library *)handle, name);
    }
    if (!p) {
        set_error("undefined symbol", name);
    }
    return p;
}

int dlclose(void *handle)
{
    (void)handle;
    return 0;
}

char *dlerror(void)
{
    if (!error_set) {
        return NULL;
    }
    error_set = 0;
    return error_text;
}
