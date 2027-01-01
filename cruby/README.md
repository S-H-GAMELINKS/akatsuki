# musl, external C libraries and CRuby

Builds the C runtime of the Ruby PD (docs/spec.md §7): the seL4 musl, the external C libraries used by CRuby and gem
extensions, CRuby 4.0.10 with its statically linked extensions, and a host Ruby for cross building. It is built once,
when the builder image is made (`builder/Dockerfile` runs `make -C cruby OUT=/opt/akatsuki/cruby/build`); outside the
image, the first `make` of `runtime/runtime.mk` builds it if it is missing.

```sh
make        # builds into build/ (or OUT=...)
make clean
```

| File | Contents |
|---|---|
| `Makefile` | musl, host libyaml and host Ruby, CRuby, Puma and nio4r C extensions, embedded archive |
| `native.mk` | External C libraries (included by `Makefile`) |
| `cruby.mk` | Output locations and link lists, included by `runtime/runtime.mk` |
| `mkarchive.rb` | Packs a directory into a CPIO (newc) archive; also used by `runtime.mk` for the app's archive |
| `musl-extra/` | Files added to musl: `_dl_find_object.c` (unwind table lookup for C++ exceptions and YJIT), `atomic_arch.h` (single-core atomics) |
| `libcxx-include/` | Linux headers needed to build libc++ against the seL4 musl headers |

## Outputs (`build/`)

| Output | Contents |
|---|---|
| `musl/stage` | seL4 musl (headers, `libc.a`, `libc-up.a` (single-core), `musl-gcc`) |
| `musl/src` | musl sources patched for seL4 (`runtime/ruby/thread.c` uses the internal headers) |
| `native/stage` | External C libraries (`native.mk`) |
| `ruby`, `ruby-src` | CRuby build (`libruby-static.a`, extensions, encodings) and its patched sources |
| `gems/libgemext.a` | Puma's `puma_http11` (without SSL; HTTPS terminates at the load balancer, docs/spec.md Q-9) and nio4r with libev (poll and select only) |
| `archive-root` | Base of the embedded archive (CRuby standard library, Ruby code of extensions, Puma, nio4r and Rack, `rbconfig.rb`, `/etc/hosts`). `runtime.mk` copies it into the app's archive |
| `host-ruby` | Host CRuby of the same version (cross build `baseruby`, the `akatsuki` command and `extconf.rb`). Built only if `ruby` is not in `PATH` |

## Sources (`../vendor`, fetched by `rake vendor`)

Locations are in `vendor/sources.yml` and SHA-256 sums in `vendor/SHA256SUMS`; the Makefiles verify each archive.

- `musllibc/`: seL4 musl (https://github.com/seL4/musllibc, commit `b0005f86`)
- `ruby-4.0.10.tar.gz`: CRuby
- `gems/`: Puma 8.2.0, nio4r 2.7.5, Rack 3.2.9
- `gems/rails/`: gems of a default Rails app (for `akatsuki build --offline`); `native.mk` takes the libxml2 and libxslt
  sources bundled in the nokogiri gem
- `native/`: the external C libraries (the table at the top of `native.mk`)

## musl

Same patches as seL4's own musl build: `__set_thread_area.s` is removed, and `syscall_arch.h` is replaced so every
system call goes through `__sysinfo`, where the Ruby PD's glue layer receives it. malloc is oldmalloc, with
`MAP_UNINITIALIZED` on its mmap calls and `calloc` always clearing memory itself. A single-core `libc-up.a` with
lock-free atomics is built separately and used when `CPUS=1` (the default).

## External C libraries (`native.mk`)

zlib, libyaml, OpenSSL, libxml2 and libxslt (which unmodified Rails loads at boot), libpq, MariaDB Connector/C, libidn,
ICU, libvips with its dependencies, LLVM libc++ / libc++abi and jemalloc (the Ruby PD's malloc). All are static
libraries built with `musl-gcc` (libc++ with clang), cross-configured with `--host=x86_64-linux-musl`, because programs
linked with the seL4 musl do not run on the host. Build requirements are listed at the top of `native.mk`.

## CRuby

Options (details in the comments of `Makefile`; docs/spec.md §7.3, §7.4):

- `--host=x86_64-linux-musl`, compiled with `musl-gcc`, `--disable-shared`, `--with-static-linked-ext` (`CRUBY_EXTS`),
  external C libraries through `--with-opt-dir`, no debug information
- `fork`, `vfork`, `popen` and similar disabled with `ac_cv_*` settings
- Built with epoll, as on Linux (the Ruby PD implements epoll). M:N threads are compiled in but used only with
  `RUBY_MN_THREADS=1`, which is not supported (docs/spec.md Q-17)
- `-march=x86-64 -mtune=generic` (docs/spec.md Q-20)
- `--enable-yjit`, with the Rust compiler targeting musl

The sources are edited at extraction time to shrink areas CRuby reserves large but uses little of, because the
Ruby PD's heap is backed by physical memory from the start: the shape table limit (2^19 to 2^16 shapes), the initial
fiber pool size (32 to 8), and GC heap pages allocated with `posix_memalign` instead of over-sized `mmap`. Each edit
stops the build if its target is not found exactly once.

Gem C extensions of the app are not built here; `akatsuki gemext` builds them per app at `akatsuki build` time
(docs/spec.md §10.6).
