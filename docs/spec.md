# Akatsuki (暁) design specification

Akatsuki is a runtime for Rails applications built on the seL4 microkernel and the seL4 Microkit framework, and a
build tool that produces it from an ordinary Rails application. This document describes the design as it currently
exists. Where it says "not yet" or "remaining", the feature does not exist in the code.

Requirement IDs (F-n, N-n) and design decision IDs (Q-n) are stable and are referenced from code comments. Section
numbers may change.

---

## 1. Overview

### 1.1 Purpose

Akatsuki is a replacement for Docker as the way to run a Rails application. Instead of Linux and a container layer, it
runs CRuby, Puma and Rails directly on seL4, the formally verified microkernel. The application, the kernel and the
drivers are packed into one boot image that is deployed immutably (rebuild and replace).

The developer workflow matches Docker's: the application keeps its `Dockerfile`, `Gemfile.lock` and `.dockerignore`,
and `akatsuki build` turns them into a bootable disk. Akatsuki covers building and running the seL4/Microkit runtime for
Ruby and Rails. Deploying to a cloud (registering images, creating VMs) is left to CI/CD systems such as GitHub Actions
(section 11.9).

### 1.2 Goals

- **Smaller attack surface:** no Linux kernel, no shell, no unneeded daemons.
- **Component isolation:** drivers and services run in separate seL4 protection domains (PDs), so a fault or compromise
  in one of them does not reach the application's memory.
- **Easy deployment:** build with the same inputs as Docker; booting one image is all it takes to run.

### 1.3 Principles

- **Rails and Puma run unmodified.** Differences are absorbed by the seL4 side and the glue layer.
- **CRuby is used essentially unmodified.** Only build configuration changes, plus three memory-sizing constants
  (section 7.3).
- **Reuse the seL4 ecosystem** (Microkit, sDDF, acacia, lwIP) for the low layers. Akatsuki's own code is limited to the
  glue layer, a few PDs, and the build tool.
- **Behave like Docker where possible.** Environment variables, restart policies, stop timeouts, one-off tasks and
  volumes have Docker equivalents and use Docker's names and semantics.

### 1.4 Terminology

| Term | Meaning |
|---|---|
| Microkit | The seL4 Microkit framework: PDs, memory regions and channels defined statically in a system description |
| Microkit build tool (`microkit`) | The tool from the Microkit SDK that turns the system description and PD ELFs into the boot image |
| Boot image (`loader.img`) | The image the Microkit build tool produces: the capDL initialiser, the capDL description of all PDs and the prefill data of memory regions. It is loaded as a multiboot module next to the kernel |
| Kernel (`sel4_32.elf`) | The seL4 kernel from the Microkit SDK (with a small binary patch, section 12.10) |
| Boot disk (`boot.img`) | A GRUB disk image that boots the kernel and the boot image (section 11.8) |
| Data disk | A separate disk holding the configuration area (environment variables, secrets) and the persistent FAT volume (section 11.1) |
| capDL initialiser | The root task in the boot image that creates all PDs from the capDL description, then suspends itself |
| Prefill data | Initial contents of memory regions stored (compressed) in the boot image; used for the application archive |
| PD | Protection domain (one Microkit component: an address space plus one thread) |
| PPC | Protected procedure call (synchronous call into a higher-priority PD) |
| sDDF | The seL4 Device Driver Framework (drivers and virtualisers with shared-memory queues) |
| acacia | sDDF's Python library for generating system descriptions; `runtime/meta.py` is Akatsuki's acacia metaprogram |
| Ruby PD | The PD that runs CRuby, the application and lwIP |
| Builder image | The Docker image that contains every tool and prebuilt component needed for a build (section 10.2) |

---

## 2. Requirements

### 2.1 Functional requirements

| ID | Requirement |
|---|---|
| F-1 | An unmodified Rails application starts on an unmodified Puma |
| F-2 | Ruby `Thread` works; Puma's thread pool handles requests concurrently |
| F-3 | Even when one thread keeps the CPU busy, other threads and network processing run within bounded time (time-based preemption) |
| F-4 | HTTP requests are accepted over TCP/IP, and the application can connect to external databases and services |
| F-5 | The application's sources and gems are read from a file system inside the boot image |
| F-6 | Logs are observable from outside (serial console) |
| F-7 | One command builds a bootable image from the Dockerfile and the configuration files |
| F-8 | The image boots locally on QEMU, Cloud Hypervisor and libvirt, and is produced as a GRUB boot disk that cloud VMs can boot. Deployment itself is not part of Akatsuki |

### 2.2 Non-functional requirements

| ID | Requirement |
|---|---|
| N-1 | No Linux kernel and no Linux userland |
| N-2 | Device drivers run in PDs separate from the Ruby PD |
| N-3 | The same inputs (sources, `Gemfile.lock`, builder image digest) produce the same boot image (goal; inputs are pinned by SHA-256, bit-for-bit reproducibility is not verified) |
| N-4 | Secrets (database credentials, `secret_key_base`, `RAILS_MASTER_KEY`) are never baked into the boot image |
| N-5 | The host needs only Docker (and Ruby for the `akatsuki` entry point); no cross compiler or seL4 SDK on the host |

---

## 3. Assumptions and constraints

| Item | Constraint | Consequence |
|---|---|---|
| Static Microkit configuration | PDs, memory regions and channels are fixed at build time | Changing the application means rebuilding and rebooting. Heap size, thread and socket limits are set at build time (`akatsuki.yaml`) |
| One thread per PD | A PD has exactly one kernel thread (TCB) | Ruby threads are user-space threads inside the Ruby PD (N:1) |
| One CPU | The kernel is configured for one core; all PDs run on core 0 | One Ruby PD uses one core. This suits CRuby's GVL |
| No processes | No `fork`, `execve`, `wait4` | Puma runs in single mode (`workers 0`). Nothing that spawns another program works |
| No dynamic linking | One static ELF per PD | Gem C/C++ extensions are linked statically into the Ruby PD (section 10.6) |
| Physical memory assigned up front | Microkit regions are backed by physical memory from boot; the parent cannot populate a child's address space lazily | Large speculative reservations cost real memory (Q-19). Memory sizes are configured explicitly |
| x86_64 only | Microkit board `x86_64_generic` | ARM64 is not supported (Q-5, Q-6) |

---

## 4. Architecture

### 4.1 Components

| Role | Component | Notes |
|---|---|---|
| Microkernel | seL4 (from Microkit SDK 2.4.0) | Threads, IPC, address-space isolation. MCS scheduler |
| System framework | seL4 Microkit 2.4.0 | Static PDs, shared memory and channels; capDL initialiser |
| System description generator | acacia (Python) | `runtime/meta.py` generates the system description and each PD's configuration structures |
| Device drivers | sDDF, plus Akatsuki's own | sDDF: serial (pc99 UART), network (virtio-net), block (NVMe, virtio-blk), block and network virtualisers. Akatsuki: timer driver (derived from sDDF `tsc_hpet`), ticker PD, rng PD (virtio-rng), pci PD, power PD, generic virtio PCI transport |
| TCP/IP | lwIP 2.2.1 | Runs inside the Ruby PD as an sDDF network client. DHCP, DNS, SNTP, TCP, UDP |
| Language runtime | CRuby 4.0.10 with YJIT | Static build with musl; extensions linked statically (section 7) |
| C library | musl 1.2.5 (seL4 fork) | Unmodified pthreads (futex-based); all system calls go through `__sysinfo` (section 6) |
| C++ runtime | LLVM libc++ / libc++abi 19 | Linked only when a gem has a C++ extension |
| Allocator | jemalloc 5.3.0 | Default `malloc` of the Ruby PD (section 14.2) |
| Application server | Puma | Unmodified, single mode |
| Web framework | Ruby on Rails | Unmodified; gems from `Gemfile.lock` via Bundler |
| User-space threads | Akatsuki scheduler | Designed for forced preemption (Q-1, section 5) |
| File systems | Embedded archive, fs PD, FatFs R0.16 | Read-only cpio archive (app, gems, standard library) and writable locations served by the fs PD; the persistent location is a FAT volume |
| Build tool | `akatsuki` command (Ruby gem) | Runs inside the builder image (section 10) |
| Boot loader | GNU GRUB (BIOS and UEFI) | Only in `boot.img` |

### 4.2 PD layout

```
[timer driver] ──notify──┬──> [preemptor (parent)] ── TCB control (suspend / write registers / resume) ──┐
[ticker] ──notify──────> │                                                                              v
[serial driver] ─ [serial virt tx / rx] ── shared queues + notifications ───────────────────────> [Ruby PD (child)]
[eth driver (virtio-net)] ─ [net virt tx / rx] ─ [net copy] ────────────────────────────────────> CRuby + Puma + Rails
                                                                                                  + lwIP + glue + scheduler
                                                        [fs PD] <── PPC ──┤
       [blk driver (NVMe or virtio-blk)] ─ [blk virt] ─┘                  ├── PPC ──> [rtc PD]  (CMOS RTC)
                                                                          ├── PPC ──> [rng PD]  (virtio-rng)
                                                                          └── PPC / notify ──> [power PD] ── PPC ──> [fs PD]
[pci PD] <── PPC (PCI configuration space) ── eth driver, blk driver, rng PD
```

- The Ruby PD is a **child PD** of the preemptor. The parent holds the child's TCB capability and uses it for forced
  thread switches (section 5) and for fault reports.
- lwIP lives inside the Ruby PD; a compromise of lwIP affects the Ruby PD's memory (section 9.1).
- Only driver PDs, the rtc PD (CMOS I/O ports), the pci PD (PCI configuration I/O ports), the rng PD and the power PD
  (ACPI registers) touch hardware. The Ruby PD never touches a device.
- The **pci PD** enumerates PCI devices at boot, places their BARs in fixed windows, configures MSI-X (or INTx), selects
  the data disk, and redirects each driver's configuration-space accesses to the device it found (section 12.6).
  Microkit cannot give the same I/O port to two PDs, so the configuration-space ports are held only by the pci PD and
  drivers reach them through PPC (`pd/pci_redirect.h`).
- The **fs PD** serves the writable locations (section 11.1). In-memory locations live in its tmpfs region; the
  persistent location is a FAT volume on the data disk through the sDDF block virtualiser.
- The **rng PD** reads virtio-rng only when the Ruby PD asks (polling, no interrupt).
- The **power PD** handles the ACPI power button, power-off, restart policy and the stop timeout (sections 11.4, 11.5).
- The **ticker PD** provides timer deadlines on VMs without an HPET (section 12.5).
- The system description is generated by `runtime/meta.py` from the build configuration.

### 4.3 Priorities and budgets

Higher numbers are higher priorities. A PPC can only call a PD of higher priority, which fixes most of the ordering.

| PD | Priority | Reason |
|---|---|---|
| timer driver | 254 (passive) | sDDF default |
| ticker | 254 (MCS period 1 ms, budget 100 µs) | Wakes every period; sleeps immediately |
| pci | 220 | Initialises before the drivers; called by drivers through PPC |
| serial driver / virtualisers | 200 / 199 | sDDF default |
| blk driver / blk virt | 190 / 185 | The block virtualiser must be above its client (fs PD) |
| eth driver / net virt tx / net virt rx / net copy | 180 / 179 / 178 / 170 | sDDF defaults. The eth driver budget is 900 µs per 1 ms period (section 14.5) |
| preemptor | 150 | Above the Ruby PD so it can always interrupt it |
| rng | 125 | Called by the Ruby PD; calls the pci PD |
| rtc | 120 | Called by the Ruby PD (wall-clock time) |
| fs | 119 | Called by the Ruby PD and by the power PD (restart record) |
| power | 118 | Called by the Ruby PD; calls the fs PD |
| Ruby PD | 100 | |

### 4.4 Memory layout

| Region | Size | Notes |
|---|---|---|
| Ruby heap | `memory.heap`, default 512 MiB | Static region at virtual 0x4000_0000. Backs `mmap` for jemalloc and CRuby's GC (section 6.2). Exhaustion triggers a restart (section 11.5) |
| YJIT code region | `memory.jit`, default 48 MiB | Executable (rwx) region at 0x60_0000_0000; YJIT's `--yjit-exec-mem-size` is set to match (`include/jit.h`) |
| tmpfs | `memory.tmpfs`, default 64 MiB | fs PD's in-memory writable area |
| Archive | Size of the app | cpio archive mapped read-only into the Ruby PD at 0x80_0000_0000 from a prefill region with 2 MiB pages (`include/archive.h`) |
| Ruby PD stack | 2 MiB | Stack of CRuby's main thread |
| DMA regions | Fixed physical addresses from 0x2F00_0000 | virtio-net rings, virtio-blk, NVMe queues, virtio-rng, the pci PD's probe buffer (`include/dma_layout.h`). Microkit 2.4.0 on x86-64 cannot pass a region's chosen physical address to a PD, so these are fixed and placed low |

- `memory` and `limits` in `akatsuki.yaml` become C constants (`build/config/akatsuki_config.h`) and region sizes in the
  system description (`meta.py --heap-mib --tmpfs-mib`). Changing them rebuilds only the glue code and PDs that use
  them.
- seL4 copies the boot image right after the kernel. `tools/check_boot_layout.rb` checks at build time that the boot
  image does not reach the fixed DMA regions.
- The memory a VM needs is computed from the build result by `tools/vm_memory.rb` (regions + boot image + `.bss` +
  kernel + 64 MiB headroom, at least 800 MiB) and recorded in `manifest.json` as `memory_mib_min`.
- The archive exists twice in memory: decompressed in its region and compressed as prefill data in the boot image,
  which the capDL initialiser does not release. Reducing this is remaining work (section 17).

---

## 5. Threads and preemption

### 5.1 Approach

CRuby is built with pthreads, and the glue layer implements the kernel side of pthreads. Each Ruby thread is a
user-space thread inside the Ruby PD. **Time-based preemption is driven from the parent PD.**

A purely cooperative design (switch only when a thread yields) is rejected:

- CRuby's timer thread is itself a user-space thread, so a Ruby thread that never blocks would starve it and CRuby's
  time slicing would never happen.
- Puma's accept and reactor threads would starve, so new requests would not be accepted.

With forced switching, CRuby's timer thread runs periodically and CRuby's standard GVL time slicing works unmodified.

### 5.2 Forced switch

1. The timer driver notifies the preemptor every quantum (10 ms).
2. The preemptor stops the Ruby PD with `seL4_TCB_Suspend`.
3. It reads the registers with `seL4_TCB_ReadRegisters` and writes the interrupted context to a page shared with the
   Ruby PD.
4. It sets the Ruby PD's PC to a trampoline inside the Ruby PD (`seL4_TCB_WriteRegisters`) and resumes it.
5. The trampoline saves the interrupted context (general registers from the shared page, FPU state by itself) into the
   current thread and asks the scheduler for the next thread.
6. The trampoline restores the next thread's FPU state, writes its general-register context to the shared page and
   notifies the preemptor.
7. The preemptor stops the Ruby PD again and writes the whole context (including `fs_base`, i.e. the thread pointer
   used for TLS) with `seL4_TCB_WriteRegisters`, then resumes it.

The final restore is done by the preemptor because user space cannot restore every general register and still jump to
an arbitrary PC (no register would be left to hold the target). The idea is the same as user-space thread libraries
that switch from POSIX signal handlers.

### 5.3 Cooperative switch inside the Ruby PD

Switches caused by blocking, `futex` waits or `sched_yield` do not go through the preemptor when the next thread also
stopped voluntarily: `coop_save` saves callee-saved registers, `rsp`, `fs_base` and the return address, and `coop_load`
resumes the other thread entirely inside the Ruby PD. Only a switch to a thread that was preempted (whose full context
the preemptor saved) goes through the preemptor and the trampoline. This keeps thread hand-offs (Puma, `Queue`, `Mutex`)
cheap (section 14.4).

### 5.4 No-switch sections

Because a forced switch can land anywhere, the glue layer protects its own state:

- The Ruby PD has a "switching disabled" flag shared with the preemptor.
- The scheduler, synchronisation primitives, lwIP calls, the file-descriptor table, `mmap` bookkeeping, PPCs to other
  PDs and the console run with the flag set.
- If the flag is set when a tick arrives, the preemptor does not touch the TCB; a pending switch is recorded and taken
  when the section ends.
- musl's internal locks are enabled as soon as a second thread exists (`libc.need_locks`), so malloc and stdio state are
  safe under preemption.
- PPCs must be inside a no-switch section because the Ruby PD has a single IPC buffer shared by all its threads.

### 5.5 Scheduler

- Round robin over runnable threads.
- On every switch: poll the PD's notifications (`seL4_Poll`) and process sDDF receive and transmit-complete events, run
  lwIP timers, and wake timed waits whose deadline has passed. Network processing therefore continues even while a
  thread is CPU-bound.
- When no thread is runnable, an idle thread asks the timer driver for the earliest deadline and waits on the PD's
  notification.
- Wait kinds: futex (wait, wake, requeue), I/O (poll, epoll, select, stdin, eventfd, pipes, sockets) and sleep.
- `tkill` interrupts a blocked wait with `-EINTR` (CRuby uses it to wake threads; also used for signal delivery).

### 5.6 Quantum

The quantum is 10 ms (`TICK_NS` in `pd/preemptor.c`). CRuby's own time slice is 100 ms; the quantum only bounds how long
a CPU-bound thread can delay the timer thread, the network and other threads. It is not configurable.

### 5.7 Stacks and thread limits

- New threads get stack, TLS and `struct pthread` in one allocation from the heap, in musl's layout (`ruby/thread.c`).
  There is no guard page (`mprotect` cannot protect pages in the Ruby PD).
- TLS for each thread is set up by musl's `__copy_tls`; switching `fs_base` switches TLS (Q-15).
- The main thread uses the PD stack (2 MiB); its range is recorded so CRuby's GC scans it.
- The number of threads is limited by `limits.threads` (default 32): Puma threads plus CRuby's timer thread, Solid Queue,
  Action Cable and any other application threads.

---

## 6. POSIX glue layer

### 6.1 Approach

- **musl is used unmodified** for libc: pthreads (futex-based), stdio, time, the DNS resolver, locale (Q-21).
- **The glue layer is a Linux system call layer.** The seL4 fork of musl issues every system call through the function
  pointer `__sysinfo`; the Ruby PD points it at its own dispatcher (`ruby/vsyscall.c`). To CRuby and musl the Ruby PD
  looks like a Linux process.
- **Unimplemented system calls** print their number once and return `-ENOSYS`.
- Non-blocking calls run inside a no-switch section; calls that can block run outside it and wait through the scheduler.

### 6.2 System call coverage

| File | Responsibility | Main system calls | Implementation |
|---|---|---|---|
| `crt.c`, `ruby_main.c` | Startup | — | sDDF clients, stack range, `__sysinfo`, musl `__init_libc` (environment and auxiliary vector), constructors, scheduler, network, then CRuby (section 7.5) |
| `vsyscall.c` | Dispatch | all | Routes by number; misc calls (`uname`, `getpid`, `getuid`, `prlimit64`, `sched_getaffinity`, ...) return fixed values |
| `sched.c`, `thread.c` | Threads | `clone` (from `pthread_create`), `exit`, `futex`, `sched_yield`, `set_tid_address`, `tkill` | Scheduler (section 5) |
| `services.c` | Time, console, waits | `clock_gettime`, `nanosleep`, `clock_nanosleep`, `gettimeofday` | Monotonic time from the TSC; wall clock from the rtc PD and NTP (section 11.3); console on sDDF serial |
| `fs.c`, `fsclient.c` | Files | `open(at)`, `read`, `pread64`, `write`, `pwrite64`, `lseek`, `(new)fstatat`, `fstat`, `access`, `getdents64`, `mkdir(at)`, `unlink(at)`, `rename(at)`, `(f)truncate`, `utimensat`, `chdir`, `getcwd` | Read-only archive (cpio with hash lookup) and writable locations through the fs PD; generated `/etc/resolv.conf` |
| `fdev.c` | Descriptors, multiplexing | `close`, `dup`, `dup2`, `dup3`, `pipe2`, `eventfd2`, `epoll_*`, `poll`, `ppoll`, `select`, `pselect6`, `fcntl`, `ioctl` | Descriptor table; pipes, eventfd and epoll implemented in the PD; file locks always succeed (single process) |
| `net.c` | Sockets | `socket`, `bind`, `listen`, `accept4`, `connect`, `recvfrom`, `sendto`, `recvmsg`, `sendmsg`, `shutdown`, `getsockname`, `getpeername`, `setsockopt`, `getsockopt` | TCP and UDP on lwIP's raw API; minimal netlink for `getifaddrs` (section 11.2) |
| `mem.c` | Memory | `mmap`, `munmap`, `mprotect`, `madvise`, `brk` (fails), `mremap` | Page allocator over the heap region with partial unmap; executable mappings from the JIT region; requests over 128 MiB are refused (Q-19) |
| `tty.c` | Terminal | `ioctl` (TCGETS, TCSETS*, TIOCGWINSZ) | Small line discipline for one-off tasks (section 11.6) |
| `random.c`, `rngclient.c` | Randomness | `getrandom` | ChaCha20 CSPRNG (section 9.3) |
| `dl.c` | Dynamic loading | `dlopen`, `dlsym` (libc functions) | Lookup in a table of statically linked ffi libraries (section 10.6) |
| `exts.c` | Extension registration | — | Registers statically linked extensions with `ruby_init_ext` |
| `fastmem.c`, `fastsort.c` | libc replacements | — | Faster `memcpy`/`memmove`/`memset` and a merge-sort `qsort_r` (section 14.6) |

Signals: the only external signals are SIGTERM (ACPI power button, section 11.4) and SIGINT (Ctrl-C on a one-off task
terminal). `kill` to self is also delivered. Handlers registered with `rt_sigaction` run when a Ruby thread returns from
a system call, outside any no-switch section, as on Linux.

### 6.3 Blocking calls

CRuby releases the GVL before I/O so other Ruby threads can run. A glue function that has to wait **always registers the
wait and returns to the scheduler**; it never blocks the whole PD.

- Calls that can block (`read`, `write`, `accept`, `poll`, `epoll_wait`, `futex`, `nanosleep`, ...) run outside no-switch
  sections and park only the calling thread.
- Calls that touch shared state but do not block run inside a no-switch section.
- PPCs to the fs, rtc, rng and power PDs are short and run inside a no-switch section (one IPC buffer per PD).

### 6.4 Not supported

- `fork`, `execve`, `wait4`, `posix_spawn`: there is one process. CRuby is configured without `fork`.
- Opening arbitrary shared libraries: `dlopen` only finds ffi libraries that were linked in at build time.
- IPv6 sockets: `socket(AF_INET6)` returns `EAFNOSUPPORT`; Ruby falls back to IPv4.
- `/dev/urandom` and `/dev/random` as files (only `getrandom`).
- `SIGWINCH`, job control, `docker exec`-style entry into a running server.

---

## 7. CRuby build

The C runtime (musl, external C libraries, CRuby) is built once, inside the builder image (`cruby/`). Gem extensions are
built per application at `akatsuki build` time (section 10.6).

### 7.1 musl

The seL4 fork of musl is built with the same patches as seL4's own build: `__set_thread_area.s` is removed, and
`syscall_arch.h` is replaced so every system call goes through `__sysinfo`. With one CPU, a single-core variant of
`libc.a` (lock-free atomics) is used.

### 7.2 External C libraries

Built as static libraries with musl (`cruby/native.mk`), cross-configured with `--host=x86_64-linux-musl`:

| Library | Used by |
|---|---|
| zlib, LibYAML, OpenSSL 3.5 | CRuby's zlib, psych, openssl (required by unmodified Rails at boot) |
| libxml2, libxslt (from the nokogiri gem) | nokogiri |
| libpq (PostgreSQL 19.0) | pg |
| MariaDB Connector/C 3.4.12 | mysql2 |
| GNU Libidn 1.44 | idn-ruby |
| ICU 77.1 | charlock_holmes |
| libvips 8.19 with GLib, libexif, libjpeg-turbo, libpng, libwebp, Expat, PCRE2, libffi | ruby-vips (JPEG, PNG, WebP, GIF) |
| LLVM libc++ / libc++abi 19 | C++ gem extensions |
| jemalloc 5.3.0 | Ruby PD `malloc` |

OpenSSL is built without dynamic loading, engines, async, terminal input and the secure heap. Sources and their SHA-256
are listed in `vendor/sources.yml` and `vendor/SHA256SUMS`.

### 7.3 CRuby configure and source adjustments

- `--host=x86_64-linux-musl`, `--disable-shared`, `--with-static-linked-ext`, `fork` and similar disabled through
  `ac_cv_*` settings, compiled with `musl-gcc`, no debug information (acacia reads the Ruby PD ELF's debug information).
- `-march=x86-64 -mtune=generic` (Q-20).
- Built **with epoll**, as on Linux; the Ruby PD implements epoll. M:N threads are compiled in but used only with
  `RUBY_MN_THREADS=1`, which is not supported (Q-17).
- `--enable-yjit` (explicit, because configure does not enable YJIT for cross builds). The Rust compiler targets musl.
- A GNU-style `qsort_r` is present, so CRuby uses the Ruby PD's merge sort (section 14.6).
- Three constants are changed at extraction time, because the heap is backed by physical memory from the start; each
  edit checks that its target appears exactly once:
  - shape table limit 2^19 → 2^16 entries (20 MiB → about 2.5 MiB; beyond it CRuby falls back to hash-backed objects);
  - fiber pool initial size 32 → 8;
  - GC heap pages are allocated with `posix_memalign` (jemalloc) instead of over-sized `mmap` + partial `munmap`, which
    fragmented the heap. This path also disables GC compaction, which depends on `mprotect` traps.

A host CRuby of the same version is built for cross compilation and for build-time Rails tasks (Q-14).

### 7.4 Statically linked extensions

CRuby's own extensions are linked statically: `io/console`, `io/wait`, `io/nonblock`, `json`, `socket`, `stringio`, `etc`,
`date`, `strscan`, `monitor`, `fcntl`, `digest`, `psych`, `zlib`, `openssl`, `cgi/escape`. Their Ruby-side libraries go
into the archive. When a gem in `Gemfile.lock` provides an extension of the same name (json, date, erb, io-console,
prism), the gem's version is registered instead and the built-in one is not, so Ruby code and C code versions match
(`ruby/exts.c`).

### 7.5 Embedded initialisation

CRuby is initialised without the `ruby` command, so the Ruby PD supplies what the command's startup normally sets up
(Q-23): `$0` (`ruby_script`), `RUBY_DESCRIPTION` and `Ruby::DESCRIPTION`, the standard library in `/lib` on
`$LOAD_PATH`, loading RubyGems, the default gems' gemspecs (generated at build time, as `make install` would), YJIT's
built-in C method table, and YJIT initialisation (`RUBY_YJIT_ENABLE=1` enables it at boot; otherwise the application can
enable it later, for example with Rails' `config.yjit`).

Startup order (`crt.c`, `ruby_main.c`): environment from `/akatsuki/environment` and the data disk's configuration area,
random seed, wall clock from the rtc PD, scheduler, network, CRuby initialisation; then wait for DHCP (at most
`AKATSUKI_NETWORK_WAIT` seconds, default 120) and for NTP (at most `AKATSUKI_CLOCK_WAIT` seconds, default 30), and load
`/akatsuki/entry.rb`. As in a container, the application can assume a working network and a correct clock from the
start.

---

## 8. Rails and Puma configuration

- **Puma:** single mode (`workers 0`). `threads` must fit within `limits.threads` together with the application's other
  threads. Started as the Dockerfile's `CMD` says (`./bin/rails server`, or `bundle exec puma ...`).
- **Rails:** production settings as generated by `rails new` work as is: `eager_load = true`, no code reloading,
  precompiled assets (built in the build stage, section 10.5). API-only and full-stack applications are both supported.
- **Solid Queue** runs inside Puma (`SOLID_QUEUE_IN_PUMA=true`). Its default fork mode cannot run, so the application must
  allow selecting async mode (for example `solid_queue_mode ENV.fetch("SOLID_QUEUE_MODE", "fork")` in `config/puma.rb`)
  and Akatsuki is started with `SOLID_QUEUE_MODE=async`.
- **Action Cable / Solid Cable** work (WebSocket through Puma's hijack and nio4r).
- **Active Storage** works on the persistent volume; image processing works through ruby-vips with the statically linked
  libvips.
- **Databases:** SQLite on the persistent volume, or external PostgreSQL and MySQL/MariaDB (section 11.7). Connection
  settings and passwords are environment variables in the data disk's configuration area.
- **HTTPS** terminates at a load balancer or reverse proxy; Puma is built without SSL (Q-9). Outbound TLS works.
- **Health checks:** Rails' `/up` is the external liveness endpoint (section 11.5).
- **`docker-entrypoint`:** Rails' generated entrypoint (which runs `db:prepare` before the server) is recognised and its
  behaviour reproduced inside the same Ruby PD.
- **Thruster** (`bin/thrust`, a Go program) is removed from the command; Puma listens directly.

---

## 9. Security

### 9.1 Trust boundary

Linux is gone, but these components remain trusted. "Smaller attack surface" means "no Linux kernel and no Linux
userland", not "no trusted code".

| Component | Notes |
|---|---|
| CRuby, Rails, gems, the application | Most web attacks target this layer; unchanged from Docker |
| lwIP | In the Ruby PD; a compromise directly affects the Ruby PD's memory |
| Glue layer | Akatsuki's C code, in particular the scheduler and the socket layer |
| Statically linked C libraries | OpenSSL, libpq, libvips, ... in the Ruby PD |
| sDDF drivers, Akatsuki PDs | Separate PDs; effects stop at the PD boundary (shared queues and PPC interfaces) |
| seL4 kernel | Formally verified for its configurations; Akatsuki applies a small binary patch (section 12.10) |
| Builder image | Everything in the boot image comes from it. Pin it by digest |

### 9.2 Secrets

- Secrets are never baked into the boot image (images are uploaded to clouds and shared) and must not be written as
  `ENV` or `ARG` in the Dockerfile (they would remain in the build history).
- **Injection (Q-7):** secrets are environment variables written into the **configuration area of the data disk**, the
  equivalent of `docker run -e` / `--env-file`. `akatsuki run -e`, `akatsuki libvirt -e` and `akatsuki disk create|config`
  write them. The fs PD reads the area and the Ruby PD adds the variables at boot; on a name clash with the boot image's
  `/akatsuki/environment`, the configuration area wins.
- Secret key files are excluded from the boot image: `.dockerignore` is honoured (Rails excludes `config/master.key`,
  `config/credentials/*.key`, `.env*`), and `akatsuki.yaml`'s `env` rejects names that look like secrets (`SECRET`,
  `PASSWORD`, `TOKEN`, `KEY`, ...).
- At boot only the names of variables from the configuration area are printed, never values.
- Secrets pass through temporary files with mode 0600 inside the builder.
- **Not covered:** the data disk is not encrypted; anyone who can read the disk can read the secrets. A disk image with
  secrets written to it must be treated as a secret. How a cloud deployment writes the configuration area (or uses VM
  metadata instead) is decided by the deployment side.

### 9.3 Random numbers

The quality of `SecureRandom`, session keys and TLS depends on the entropy source (Q-8).

- A ChaCha20 CSPRNG inside the Ruby PD (`ruby/random.c`).
- The seed is the XOR of a CPU instruction (RDSEED, or RDRAND if RDSEED is absent) and virtio-rng (rng PD, host entropy).
  If either source is good, the seed is unpredictable.
- Fast key erasure: every call replaces the key with the first half of the first keystream block. With RDRAND, 64 bits
  are mixed into the key on every call; with virtio-rng, 256 bits every 60 seconds.
- Consumers: `getrandom`, lwIP's `LWIP_RAND` (DNS IDs, source ports, TCP initial sequence numbers), `AT_RANDOM`.
- At boot the ChaCha20 block function is checked against the RFC 8439 test vector.
- Without any entropy source the Ruby PD refuses to boot. `AKATSUKI_INSECURE_RANDOM=1` allows a TSC seed, for testing
  only.
- The rng PD returns 0 bytes when there is no virtio-rng device; the CPU instruction is then the only source.

### 9.4 Operational attack surface

- No shell, no remote login, no way to execute another program.
- The only management interfaces are the serial console and the ACPI power button.
- Outbound connections are unrestricted (as in a default Docker container).

### 9.5 Supply chain

- Upstream sources are not stored in the repository; `rake vendor` fetches them from `vendor/sources.yml` and verifies
  them against `vendor/SHA256SUMS`. The Microkit SDK and Cloud Hypervisor are likewise verified by SHA-256.
- Gems are verified against `Gemfile.lock`'s `CHECKSUMS` when present, otherwise against the checksum reported by the
  rubygems.org API.
- GitHub Actions are pinned by commit.

---

## 10. Build tool

### 10.1 Command line

The `akatsuki` gem provides the command. On the host, `exe/akatsuki` re-runs itself inside the builder image
(`lib/akatsuki/launcher.rb`): the current directory is mounted at the same path, files are created with the host user's
uid, `/dev/kvm` is passed through when present. `--version`, `--help` and `init` run on the host only.

| Command | Purpose |
|---|---|
| `akatsuki init [APP]` | Write a commented `akatsuki.yaml` template |
| `akatsuki build [APP]` | Build `APP/.akatsuki/build/loader.img` (and everything needed to boot it) |
| `akatsuki build [APP] --output DIR` | Also write the deployment artifacts (section 10.7) |
| `akatsuki run [APP] [-e K=V] [--env-file F]` | Boot as a server on QEMU (Rails on `http://localhost:8080`), or on Cloud Hypervisor with `-- VMM=ch` |
| `akatsuki run APP COMMAND...` | One-off task with the same image and disk, then power off (section 11.6) |
| `akatsuki test [APP] --script S` | Boot and run a test script |
| `akatsuki libvirt [APP] [--name N]` | Boot disk, data disk and libvirt domain XML (section 11.8) |
| `akatsuki disk create PATH [--size MIB]` / `disk config PATH (-e ... \| --clear)` | Create a data disk or rewrite its configuration area, keeping the data |
| `akatsuki gemext`, `akatsuki copy-app` | Internal; called by `runtime.mk` |

Common options: `-o DIR` (work directory, default `APP/.akatsuki`), `-f` (Dockerfile), `-c` (configuration file),
`--gems DIR` (local `.gem` files), `--offline`. Arguments after `--` go to `make` (`runtime.mk` variables such as `KVM=1`,
`BLK_DRIVER=virtio`, `VMM=ch`, `KERNEL_CONFIG=release`).

The gem is added to the application's Gemfile in the `development` group; Rails' Dockerfile sets
`BUNDLE_WITHOUT=development`, so the gem itself never enters the boot image.

### 10.2 Builder image

Everything needed for a build is in one Docker image, so the host needs only Docker (N-5). Built with
`make -C builder image` (tag `akatsuki/builder:<version>`; version and commit in OCI labels; `make push PUSH_IMAGE=...`
pushes it and prints the digest).

Contents: Debian trixie with gcc, clang, GNU binutils, llvm-dwarfdump, python3, Rust (YJIT), QEMU, OVMF, GRUB (BIOS and
EFI), xorriso, mtools, Cloud Hypervisor and its firmware, dnsmasq and iptables (Cloud Hypervisor networking), the
Microkit SDK 2.4.0, the upstream sources (`vendor/`), prebuilt musl, external C libraries and CRuby, a host CRuby of the
same version, development headers for host-side gem builds (`libpq-dev`, `libmariadb-dev`), and the Akatsuki runtime,
tools and gem. Secret keys are excluded. Applications should pin the image by digest (N-3).

### 10.3 Files the application provides

Akatsuki reads the application's existing Docker build inputs; there is no Akatsuki-specific Dockerfile. The last stage
of the Dockerfile is interpreted (`lib/akatsuki/dockerfile.rb`); nothing in it is executed as a shell command.

| Docker element | Akatsuki |
|---|---|
| `FROM` (official ruby image) | The base image's environment (`LANG`, `PATH`, ...) and `/usr/share/zoneinfo` (`runtime/rootfs`) |
| `ARG`, `ENV` | Expanded; `ENV` becomes `/akatsuki/environment` in the archive. `LD_PRELOAD` and `MALLOC_CONF` are dropped (meaningless or harmful for Akatsuki's built-in jemalloc) |
| `USER` and `RUN useradd --create-home` | `HOME` (for Rails, `/home/rails`) |
| `WORKDIR`, `COPY . .`, `.dockerignore` | The app is copied to `WORKDIR` in the archive, honouring `.dockerignore` (`akatsuki copy-app`) |
| `RUN bundle install` | Gems from `Gemfile.lock` are fetched and installed; C/C++ extensions are built for static linking |
| Other `RUN`s in the build stage | Only Ruby commands are run, inside the builder (section 10.5) |
| `ENTRYPOINT ["/rails/bin/docker-entrypoint"]` | Recognised: `db:prepare` runs before `rails server` in the same Ruby PD. A leading `tini` or `dumb-init` is removed. Other shell scripts are an error |
| `CMD` | A Ruby script in the app (`./bin/rails server`) or `bundle exec <gem command>`, loaded into the Ruby PD. `bin/thrust` is removed |
| `EXPOSE` | Parsed (Rails listens on 3000) |
| `docker run -e`, `--env-file` | The data disk's configuration area (section 9.2) |

`Gemfile.lock` is used as is, except that a copy in the work directory is re-resolved for the `ruby` platform
(`bundle lock --add-platform ruby --remove-platform ...`), because Rails' lock files usually list only prebuilt
per-platform gems and extensions must be built from source for musl. The archive's `Gemfile.lock` is replaced with the
re-resolved copy.

### 10.4 Boot image configuration (akatsuki.yaml)

Optional, in the application directory. It holds only what a Dockerfile cannot express, i.e. what Docker decides with
`docker run` or `docker compose`. Unknown keys, sizes without units and out-of-range values are errors.

| Key | Default | Meaning |
|---|---|---|
| `memory.heap` | 512MiB | Ruby PD memory (`docker run --memory`); range 128 MiB–64 GiB |
| `memory.tmpfs` | 64MiB | In-memory writable storage (`--tmpfs`) |
| `memory.jit` | 48MiB | YJIT code region (`--yjit-exec-mem-size`) |
| `limits.threads` | 32 | Maximum Ruby PD threads |
| `limits.sockets` | 32 | Maximum sockets (TCP and UDP); the descriptor limit is this plus 32 |
| `restart` | `on-failure` | `no`, `on-failure[:N]`, `always`, `unless-stopped` (`docker run --restart`) |
| `stop_timeout` | `10s` | Deadline after the power button (`docker stop -t`) |
| `watchdog_timeout` | `60s` | Restart when Ruby threads cannot run this long; `0` disables |
| `command` | Dockerfile `CMD` | Replacement command (compose's `command`), for apps without a usable `CMD` |
| `skip_build_steps` | none | Ruby `RUN` steps not to run in the builder (e.g. steps that need Node.js) |
| `prebuilt` | none | Paths taken from the app directory as the results of skipped steps (included even if `.dockerignore` excludes them) |
| `exclude` | none | Extra `.dockerignore`-style patterns to leave out of the archive (saves memory) |
| `assets.include`, `cdn_host`, `paths`, `host_env` | include | Leave precompiled assets out of the image and serve them from a CDN (`asset_host`); manifests stay in the image |
| `malloc.allocator` | `jemalloc` | `jemalloc` or `musl` (comparison only) |
| `malloc.conf` | none | jemalloc options added to Akatsuki's defaults (`MALLOC_CONF` syntax) |
| `env` | none | Default environment variables of the boot image, applied after the Dockerfile's `ENV` (no secrets) |
| `gems.without` | none | Gems removed from the work copies of `Gemfile` and `Gemfile.lock` (with dependencies used only by them); the app's files are not changed |

`memory`, `limits` and `malloc.allocator` require a rebuild. `restart`, `stop_timeout`, `watchdog_timeout`, `malloc.conf`
and `env` become defaults in the boot image's environment; `-e` in the configuration area overrides them without a
rebuild.

### 10.5 Build flow

1. **Read inputs:** Dockerfile (last stage), `.dockerignore`, `akatsuki.yaml`, `Gemfile`/`Gemfile.lock` (minus
   `BUNDLE_WITHOUT` groups, optional groups and `gems.without`; `lib/akatsuki/bundle.rb` interprets the Gemfile without
   Bundler).
2. **Fetch gems:** from local stores (`--gems`, the builder's cache) or the lock file's remote, verified by SHA-256
   (`gems.rb`). Git sources are supported for gems without C extensions.
3. **Build stage:** the app is copied according to `.dockerignore` into a staging directory, `bundle install` runs with
   the host CRuby, and the Ruby commands from the build stage's `RUN`s (for example
   `SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile`) run with the `ENV` in effect at that point (`stage.rb`, Q-14).
   apt-get, shell commands and bootsnap precompilation are skipped. Leftovers in `tmp/` are removed. The staged tree
   becomes `WORKDIR` in the archive. It is not rebuilt if the app's files are unchanged.
4. **Gem extensions:** built for static linking (section 10.6).
5. **Install gems:** a Bundler-compatible installation (`gems/`, `specifications/`, `extensions/.../gem.build_complete`)
   is laid out under `BUNDLE_PATH`, without documentation files.
6. **Archive:** the app, gems, CRuby's standard library, generated default gemspecs, `/akatsuki/entry.rb`,
   `/akatsuki/environment`, the root file system overlay (zoneinfo, `/etc/hosts`) and the CA bundle are packed into a
   cpio archive, minus `exclude` and excluded assets.
7. **Link:** CRuby, the glue layer, the gem extension library, libc++ (if needed), jemalloc and musl become the Ruby PD
   ELF. Akatsuki's PDs and the patched sDDF components are built with clang (Q-22).
8. **System description and boot image:** `meta.py` generates the system description; the Microkit build tool
   produces `loader.img`; the kernel is patched (section 12.10). `boot.img` is built on demand.

All of this is driven by `runtime/runtime.mk` from a generated Makefile in the work directory, so only what changed is
rebuilt.

### 10.6 Gem C and C++ extensions and ffi libraries

Linux `.so` files cannot be used, so extensions are compiled from source at the versions in `Gemfile.lock` (Q-12):

1. Run the gem's `extconf.rb` with the host Ruby loading CRuby's cross-build configuration
   (`x86_64-linux-musl-fake.rb`). This is how CRuby cross-compiles its own extensions: mkmf takes headers from the CRuby
   build tree and uses `musl-gcc` (C) or clang++ with libc++ (C++). `have_func` and similar checks link against the
   target musl.
2. Build only the objects with the generated Makefile, including static libraries listed in `LOCAL_LIBS`.
3. Combine each extension's objects with `ld -r`, rename the init function to a unique name and make every other
   symbol local (weak symbols, such as C++ inline functions and templates, stay global so the linker can merge them).
   Versions of the same extension inside CRuby and other gems cannot clash.
4. Generate `gemext_init.c`, which registers each extension under the name the gem's Ruby code requires
   (`puma/puma_http11.so`, `json/ext/parser.so`, ...).

Gems the generic procedure cannot handle have recipes (`lib/akatsuki/recipes.rb`): sqlite3 and nokogiri (bundled
libraries normally built with mini_portile; sources and macros given directly; SQLite without WAL, mmap and extension
loading), pg, mysql2, trilogy (paths to libpq, MariaDB Connector/C, OpenSSL), hiredis-client, idn-ruby,
charlock_holmes (ICU), ruby-vips (libvips as a single static library), puma (`PUMA_DISABLE_SSL`). External static
libraries are put into the extension object, with only the members used.

**ffi:** the ffi gem is built with its bundled libffi. Libraries that gems build for themselves to open with ffi
(ffi-compiler, e.g. llhttp-ffi; libsass for sassc) are linked statically, and `gemext` generates a table of their
function names and addresses that `dlopen`/`dlsym` in `ruby/dl.c` look up. `ffi_lib` for any other library raises
`LoadError` ("cannot open"), the same as when the library is not installed in Docker. ruby-vips is handled by its recipe.

### 10.7 Outputs and manifest.json

`akatsuki build --output DIR` writes:

| File | Contents |
|---|---|
| `boot.img` | GRUB boot disk (BIOS and UEFI; boots as a disk or as a CD-ROM) |
| `loader.img` | The boot image (QEMU `-initrd`) |
| `sel4_32.elf` | The kernel (QEMU `-kernel`, multiboot) |
| `manifest.json` | Akatsuki version and revision, application name and revision (`GITHUB_SHA` or git), build time, configuration (`BLK_DRIVER`, `HEAP_MIB`, `TMPFS_MIB`, `MAX_THREADS`, `MAX_SOCKETS`, memory, `NTP_SERVER`, ...), VM requirements (x86_64, BIOS or UEFI with secure boot off, boot disk on a bus Akatsuki does not drive, data disk type, virtio-net with DHCP, RNG, `memory_mib_min`, COM1 at 115200 baud, ACPI power button), size and SHA-256 of each file, assets, the components and licences in the image, and the gems with their licences |
| `assets/` | Assets left out of the image when `assets.include` is false, for upload to a CDN |

Secrets (`disk-config.env`) and data disks are never written out. A warning is printed if `DIR` is inside the app and
not excluded by `.dockerignore` (the next build would copy the artifacts into the image).

Licensing: Akatsuki is BSD-2-Clause. The boot image contains components under other licences (`NOTICE`,
`lib/akatsuki/components.rb`): the seL4 kernel and GRUB are GPL, and some optional libraries are LGPL and linked
statically (MariaDB Connector/C, Libidn, libvips and GLib). There are no AGPL components. Obligations arise when the boot
image is given to others, not when it is run as a service.

### 10.8 Unsupported gems

- Gems that `fork` or start subprocesses (`system`, backticks, gems that run ffmpeg or ImageMagick commands): they fail
  at run time.
- Gems that open external shared libraries with ffi, other than those Akatsuki links (for example onnxruntime): exclude
  them with `gems.without`.
- C extensions that need system libraries Akatsuki does not build (Q-13).
- Extensions built with a Rakefile or `Cargo.toml` instead of `extconf.rb`; git-sourced gems with C extensions. These
  are rejected at build time.
- Anything that is not Ruby (Node.js processes, Go binaries).

---

## 11. Runtime features

### 11.1 Storage and file system

- **Read-only archive:** the app, gems and standard library, mapped from the prefill region; lookups use a hash table.
- **Writable locations** (fs PD; Q-24): `<WORKDIR>/tmp`, `<WORKDIR>/log`, `<WORKDIR>/storage`, `/tmp` and `/home`. At
  boot the archive's contents of those locations are copied in (like a Docker volume's initial contents). Modification
  times come from the Ruby PD's wall clock with each request.
- **Persistence:** only `<WORKDIR>/storage` persists (SQLite databases, Active Storage files). It is a FAT volume on the
  data disk (FatFs), formatted by the fs PD on first use. Everything else is in tmpfs and is lost on reboot.
- The fs PD shares one FatFs file object among all descriptors for the same file (SQLite opens a file per connection),
  and flushes every write with `f_sync` (write-through). FAT has no journal; crash consistency relies on SQLite's journal.
- The interface is a synchronous PPC (requests in shared memory), chosen for simplicity over asynchronous queues.
- **Data disk layout:** MBR with one partition. The first 256 KiB of the partition (64 blocks of 4 KiB) is the
  configuration area: it starts with the mark `AKATSUKI-CONFIG 1`, followed by `NAME=VALUE` lines (at most 64 KiB); its
  last block holds the restart record (section 11.5). The FAT volume follows.
- **Disk mark:** the fs PD never formats or writes a disk without the mark. If no marked disk exists the Ruby PD stops
  with `FAIL_NO_DISK` and the machine powers off without restarting (a configuration error). `akatsuki disk config DISK
  --clear` adds the mark to an old disk.
- If the block virtualiser does not become ready within 30 seconds (for example an unusable partition table), the fs PD
  gives up the same way.
- A server and a one-off task cannot use the same disk at the same time. The tool that writes the configuration area
  refuses while QEMU holds its lock on the image.

### 11.2 Network

- Inbound: TCP through lwIP; Rails listens on port 3000. `akatsuki run` forwards host port 8080 (`AKATSUKI_PORT`) on QEMU
  user networking.
- IPv4 with DHCP. The Ruby PD waits for DHCP before starting the app (section 7.5).
- **Outbound** (Docker-like view): UDP sockets on lwIP's raw API (up to 16 queued datagrams per socket); musl's resolver
  and Ruby's `Resolv` work unmodified.
- `/etc/resolv.conf` is generated on every open from the DNS servers received by DHCP.
- netlink: only `RTM_GETLINK` and `RTM_GETADDR` are answered (lo and eth0), enough for `getifaddrs` and
  `Socket.ip_address_list`.
- CA certificates: the builder's ca-certificates bundle (`CA_BUNDLE`) is placed at `/etc/ssl/cert.pem` and
  `/etc/ssl/certs/ca-certificates.crt`.
- Not supported: IPv6, DNS caching (musl queries every time), egress filtering.

### 11.3 Clock and NTP

- Monotonic time comes from the TSC (frequency from CPUID, section 12.5).
- At boot the wall clock is set from the rtc PD, which reads the CMOS RTC (I/O ports 0x70–0x71, held only by that PD;
  Q-25).
- After DHCP, lwIP's SNTP queries `NTP_SERVER` (default `pool.ntp.org`) and resets the clock base (nanosecond
  resolution); it then re-synchronises every hour. The app starts only after the first answer, or after
  `AKATSUKI_CLOCK_WAIT` seconds.
- Limitations: no round-trip compensation, steps instead of slewing, no NTS.

### 11.4 Shutdown

Like `docker stop`, a VM shutdown becomes SIGTERM, and the machine powers off when Ruby exits.

1. The power PD polls the ACPI power button every 200 ms through the timer (no SCI, no switch to ACPI mode): the PM1
   status register on QEMU (q35 and i440FX; the pci PD moves PMBASE to 0x600), or the GED on Cloud Hypervisor
   (section 12.9).
2. When pressed, it notifies the Ruby PD, which marks SIGTERM pending and interrupts the main thread's wait.
3. CRuby's handler runs on the next system call return; Puma's trap performs a graceful stop (in-flight requests
   finish; Solid Queue stops with it). Puma re-raises SIGTERM after stopping; `entry.rb` treats that as a normal exit.
4. The Ruby PD reports the exit status to the power PD, which powers off (ACPI S5). `AKATSUKI_EXIT_ACTION=halt` keeps
   the machine on.
5. **Stop timeout:** if Ruby has not finished `AKATSUKI_STOP_TIMEOUT` seconds after the button press (default 10; 0
   disables), the power PD powers off anyway (the equivalent of SIGKILL).

A stop requested through the power button never triggers a restart.

### 11.5 Fault recovery and restart

The equivalent of Docker's restart policy. The **whole machine** is reset, not just the Ruby PD: Microkit cannot reset
a PD's memory, and lwIP, the fs PD and driver state must start consistent. As on a rebooted cloud VM, the persistent
volume survives.

| Failure | Detected by | How |
|---|---|---|
| CPU exception (bad memory access, `abort`'s `hlt`) | preemptor (parent) | Microkit `fault()` |
| Ruby threads cannot run (C loop holding the GVL, loop in a no-switch section, scheduler deadlock) | preemptor | Watchdog: the Ruby thread `akatsuki-watchdog` takes the GVL and increments a shared heartbeat every second; the preemptor checks it every tick. No change for `AKATSUKI_WATCHDOG_TIMEOUT` seconds (default 60; 0 disables) stops the PD and prints the instruction address |
| Non-zero exit (Rails failed to boot, `exit!`) | Ruby PD | Exit status (or 1 for an exception) is sent to the power PD |
| Fatal glue error (failed lwIP assertion, ...) | Ruby PD | `akatsuki_panic` |
| Heap exhausted | Ruby PD (`mem.c`) | Restart when pages cannot be allocated (like the OOM killer at a container's memory limit). If at least 1/8 of the heap is free and a single request is larger than the free space, only that request fails (`NoMemoryError`), so one oversized request does not take the server down |
| No data disk | Ruby PD | Power off without restart |

Restart (power PD, `include/restart.h`):

- Policy `AKATSUKI_RESTART`: `no`, `on-failure[:N]` (default), `always` (= `unless-stopped`).
- Back-off: 1, 2, 4, ... seconds up to 60 per consecutive restart. After 60 seconds of uptime the count returns to 0.
  Beyond N restarts with `on-failure:N`, the machine powers off.
- The count and reason are stored by the power PD (through the fs PD) in the last block of the configuration area
  (mark `AKRSTRT1`), because Cloud Hypervisor recreates the VM on reset and CMOS does not survive. Rewriting the
  configuration area resets it. The booted Ruby PD prints the previous reason and sets `AKATSUKI_RESTART_COUNT`
  (`docker inspect`'s RestartCount).
- Reset is done through the keyboard controller (0xFE to port 0x64), with the ACPI reset register as fallback on Cloud
  Hypervisor.
- **External liveness:** Rails' `/up` is watched by the load balancer or cloud monitoring. Restarting a VM whose Puma
  stopped answering is the job of that external system (in Docker, too, acting on HEALTHCHECK is done by an orchestrator).
  The internal watchdog only checks that Ruby threads can run.

### 11.6 One-off tasks

`akatsuki run APP COMMAND...` is the equivalent of `docker compose run`: `bin/rails console`, `bin/rails db:migrate`,
`bin/rails runner '...'`. It uses the same boot image and data disk as the server, runs the command once, powers off,
and exits with the command's status (128 + signal number if interrupted).

- The command follows the same rules as `CMD` (a Ruby script in the app or `bundle exec`) and is validated before boot.
- `akatsuki run` writes `AKATSUKI_COMMAND` (arguments quoted with `String#dump`), the task's `-e` variables, `TERM` and,
  when run from a terminal, `AKATSUKI_TTY=ROWSxCOLS` into the configuration area, boots, and restores the server's
  configuration afterwards. A server boot always re-syncs the configuration area first, so a killed task never leaves
  the disk in task mode.
- With `AKATSUKI_COMMAND`, the Ruby PD disables the restart policy and the watchdog, and `entry.rb` loads the command
  instead of `CMD` (no `db:prepare`).
- The exit status is read from the line `akatsuki: ruby finished, status=N` in the serial log.
- **Terminal** (`ruby/tty.c`): with `AKATSUKI_TTY`, `isatty` is true and a small line discipline provides termios,
  window size, canonical line editing (echo, Backspace, Ctrl-U, Ctrl-W, Ctrl-D), raw mode (Reline) and Ctrl-C as SIGINT.
  Input is processed when it arrives, so Ctrl-C works during long computations.
- On Cloud Hypervisor the serial port is a Unix socket connected by `tools/cloud-hypervisor/serial_relay.rb`, which
  provides raw mode, Ctrl-A X (stop) and Ctrl-A P (power button), and holds piped input until the command starts.
- Limitations: no way to enter a running server; the window size is fixed at boot; QEMU's serial multiplexer uses Ctrl-A,
  so Ctrl-A must be typed twice; the first characters of input piped during boot can be lost on QEMU (use
  `bin/rails runner` for scripts). Running a task while the server keeps running requires an external database and a
  separate data disk.

### 11.7 PostgreSQL and MySQL

The application's Gemfile and `database.yml` are used as is (`rails new -d postgresql`, `-d mysql`, `-d trilogy`).
Hosts and passwords are environment variables in the configuration area.

| Gem | Client | Provided by Akatsuki |
|---|---|---|
| pg | libpq | libpq from PostgreSQL 19.0 (TLS via OpenSSL; no readline, ICU, compression, GSSAPI, OAuth) |
| mysql2 | MariaDB Connector/C 3.4.12 (instead of libmysqlclient) | Static library with authentication plugins built in (`caching_sha2_password`, `sha256_password`, ed25519, parsec, `mysql_clear_password`) |
| trilogy | Bundled C source | Nothing beyond OpenSSL |

- Static libraries carry no dependency information, so `-lssl -lcrypto` and similar are added to `extconf.rb`'s link
  checks (`mkmf_target.rb`).
- The build stage's host-side `bundle install` needs host versions of these extensions, so the builder image has
  `libpq-dev` and `libmariadb-dev` (as Rails' generated Dockerfile installs in its build stage).
- trilogy `dup`s Ruby's socket, so `dup`, `dup2`, `dup3` and `F_DUPFD` are implemented (sockets are reference counted).
- MariaDB Connector/C verifies the server certificate (CA and host name) by default; self-signed server certificates are
  rejected unless configured.
- Tested against PostgreSQL 18 and MySQL 8.4 with all three adapters, including Rails' four production databases
  (primary, cache, queue, cable) on the server and MySQL over TLS. PostgreSQL TLS with `verify-full`, GSSAPI, OAuth and
  other databases are not verified.

### 11.8 Boot disk and libvirt

libvirt and clouds have no equivalent of QEMU's `-kernel`/`-initrd`, so Akatsuki boots from a disk.

- **Boot disk (`boot.img`):** made with `grub-mkrescue`: GPT with a protective MBR, an EFI system partition and El
  Torito, so it boots under BIOS and UEFI, as a disk or as a CD-ROM. It contains GRUB, `sel4_32.elf` and `loader.img`.
  Under BIOS GRUB loads the kernel with multiboot, under UEFI with multiboot2 (`runtime/boot/grub.cfg`). The kernel
  arguments `console_port=0x3f8 debug_port=0x3f8` are needed because under UEFI the BIOS data area is empty;
  `insmod all_video` is needed because seL4's multiboot2 header requests a video mode. GRUB uses the serial console. The
  boot disk holds no secrets and no data (the equivalent of a container image).
- **Data disk:** separate, so the boot disk can be replaced while data is kept (the equivalent of a volume plus
  `docker run -e`).
- **`akatsuki libvirt APP [-e K=V] [--name NAME]`** writes `build/boot.img`, `build/libvirt/data.img` and
  `build/libvirt/domain.xml` (`tools/libvirt_xml.rb`): q35, the computed memory, one CPU (host CPU with invtsc on KVM),
  the boot disk as a SATA CD-ROM (a bus Akatsuki does not drive), the data disk as virtio-blk, virtio-net on libvirt's
  default NAT network, virtio-rng, serial console as a pty; no USB, balloon or display. Then on the host:
  `virsh define`, `virsh start --console`, `virsh shutdown` (ACPI power button). UEFI firmware is available with
  `FIRMWARE=uefi` (secure boot off); UEFI under libvirt is not verified.

### 11.9 CI/CD use

Akatsuki builds images; deployment belongs to CI/CD.

- A CI job runs the builder image (pinned by digest) on the application repository:
  `akatsuki build . --output <dir>`, and keeps `boot.img`, `loader.img`, `sel4_32.elf` and `manifest.json` as
  artifacts.
- The deployment side converts `boot.img` to the cloud's image format, creates the data disk with
  `akatsuki disk create PATH --size MIB --env-file secrets.env` (or rewrites it with `akatsuki disk config`), and creates
  the VM according to `manifest.json`'s `vm` section.
- `akatsuki --version` prints the version and revision; the builder image carries them as OCI labels.
- VM boot tests need KVM (`/dev/kvm`) on the runner.

### 11.10 Console output

- All output (Ruby's stdout/stderr, PD diagnostics) goes to the serial port COM1 (115200 baud). Logs are collected from
  the serial console (Q-11).
- PD debug output is buffered per line (`pd/dbg_line.c`) so lines from different PDs do not interleave; the Ruby PD
  notifies the serial virtualiser once per write. With `KERNEL_CONFIG=release` the kernel prints nothing and PD output
  goes through sDDF serial.
- Driver diagnostics that would exceed a driver's small MCS budget are printed by the pci PD instead
  (`AKATSUKI_VIRTIO_VERBOSE` enables the drivers' own output).

---

## 12. Platform and VMM support

Akatsuki runs on QEMU (q35 and i440FX, TCG or KVM), Cloud Hypervisor and libvirt. This chapter describes what was
generalised beyond a single QEMU machine model.

### 12.1 Summary

| Area | Design | Remaining |
|---|---|---|
| PCI interrupts | MSI-X by default (`IRQ_MODE=msix`); INTx on known chipsets (`IRQ_MODE=intx`) | ACPI `_PRT` for INTx on unknown chipsets |
| PCI enumeration | All buses behind PCI-PCI bridges | — |
| Device placement | BARs placed in fixed per-device windows | Windows and DMA regions are fixed physical addresses |
| Timers | HPET, or the ticker PD; TSC frequency from CPUID 0x15/0x16 or 0x40000010 | Measuring the TSC when CPUID gives nothing |
| Power | ACPI PM1 (ICH9, PIIX4) or GED (hardware-reduced ACPI) | Reading PM1 location, `_S5` and the reset register from ACPI tables |
| Reset | Keyboard controller; ACPI reset register on Cloud Hypervisor | ACPI `RESET_REG` in general |
| Boot | BIOS and UEFI (GRUB, multiboot and multiboot2) | — |

### 12.2 Chipsets and INTx

The pci PD identifies the chipset by the LPC/ISA bridge ID and routes INTx through its PIRQ registers:

- ICH9 (QEMU q35): slot s pin p → PIRQ[(s + p) % 4 + 4]; PMBASE in 00:1f.0.
- PIIX3/PIIX4 (QEMU pc, i440FX): PIRQ[(s + p − 1) % 4]; PMBA in the PIIX4 ACPI function 00:01.3.

In both cases the ACPI PM I/O block is moved to 0x600. Devices behind bridges are MSI-X only.

### 12.3 MSI-X

Drivers receive interrupts as MSI (acacia `IrqMsi`, Microkit `<irq pcidev=... vector=...>`), with the same channel
numbers as before, so sDDF drivers are unchanged. The pci PD finds the MSI-X table from the capability, maps the BAR
that holds it, programs entry 0 with the destination (0xFEE00000, CPU 0) and the data (seL4 vector + `IRQ_OFFSET`),
enables MSI-X and disables INTx. The virtio transport sets each queue's MSI-X vector to 0 and does not read the ISR.
NVMe queues already use vector 0.

### 12.4 Boot

See section 11.8. `runtime.mk` supports `FIRMWARE=bios|uefi` and `BOOT_MEDIA=cdrom|disk`, and `TEST_BOOT=1` boots
tests from `boot.img` instead of `-kernel`/`-initrd`.

### 12.5 Timers

- **TSC frequency** (`pd/tsc_freq.c`): sDDF's method (Intel, invariant TSC, CPUID 0x15/0x16) first, then the hypervisor
  leaf CPUID 0x40000010 (kHz), which KVM-based VMMs provide on Intel and AMD hosts.
- **Timer driver** (`pd/timer.c`, sDDF timer protocol): probes the HPET at boot; with an HPET, comparator 0 interrupts
  deliver deadlines. Without one, deadlines come from the ticker PD. Without an HPET and without a TSC frequency,
  timeouts cannot fire and an error is printed.
- **Ticker PD** (`pd/ticker.c`): on VMs without a timer interrupt available to user space (the local APIC timer belongs
  to the kernel), the MCS scheduler is the clock: the ticker has a 1 ms period and a 100 µs budget, wakes from
  `seL4_Yield` every period, and notifies the timer driver when the earliest deadline (TSC value in a shared page) has
  passed. Deadline resolution is 1 ms. With an HPET it stays asleep.

### 12.6 PCI enumeration and device windows

The system description is static, so device addresses are fixed at build time and the pci PD makes the hardware match:

1. Scan bus 0 and, through PCI-PCI bridges, their secondary buses (depth 4, up to 16 bridges), using the bus numbers
   the firmware assigned.
2. Find devices by vendor and device ID (virtio, transitional and modern IDs) or class (NVMe).
3. Size the BARs the drivers need (virtio capability BARs, the MSI-X table BAR, NVMe BAR0) and place them, largest
   first, in the device's windows: one 1 MiB window for 32-bit BARs (0xD000_0000 for the disk, 0xD010_0000 for
   virtio-net, 0xD020_0000 for virtio-rng) and one for 64-bit BARs above RAM (from 64 GiB), then read back to verify.
   Two windows are needed because Cloud Hypervisor can only move a BAR within its own type's range.
4. Program every bridge above the device to forward the windows in use (memory window below 4 GiB, prefetchable window
   above), enable memory decoding and bus mastering, and close them again when a BAR is restored.
5. Redirect each driver's configuration-space accesses from the slot it assumes to the device found.

Cloud Hypervisor applies BAR writes only when memory decoding is re-enabled; the pci PD re-enables it after restoring a
BAR and verifies placement after enabling.

### 12.7 Generic virtio PCI transport and sDDF driver fixes

- `pd/virtio_pci.c` replaces sDDF's QEMU-specific transport: it reads the common, notify, ISR and device structures
  from the virtio 1.x capabilities (QEMU places them in BAR4, Cloud Hypervisor in BAR0), writes status bits
  cumulatively (Cloud Hypervisor starts a device only when status is exactly 0x0f), and remembers the driver features it
  wrote (Cloud Hypervisor reads them back as 0).
- sDDF drivers are copied into the build directory and patched by scripts that check each original string occurs
  exactly once (the sDDF tree itself is not modified):
  - `tools/sddf_virtio_net.rb`: feature numbers converted to bit masks (accept `VIRTIO_F_VERSION_1` and MAC, not
    checksum offload), the 12-byte VERSION_1 header, a header table sized for all descriptors, fixed DMA addresses;
  - `tools/sddf_virtio_blk.rb`: accept `VIRTIO_F_VERSION_1` when offered;
  - `tools/sddf_nvme.rb`: fixed DMA addresses.

### 12.8 Choosing the data disk

When the boot disk is also virtio-blk or NVMe (Cloud Hypervisor, clouds), PCI information cannot tell which disk holds
data. Before the drivers start, the pci PD reads each candidate with a minimal polled driver (virtio-blk: one queue;
NVMe: admin queue, Identify, one I/O queue pair), looks for the mark at the start of MBR partition 0, picks the marked
disk, resets the probed devices and restores unpicked BARs. Without a marked disk the first candidate is attached and
the fs PD refuses it (section 11.1).

### 12.9 Power on Cloud Hypervisor

Cloud Hypervisor uses hardware-reduced ACPI: no PM1 registers. The power PD probes PM1 by writing `PWRBTN_EN` and
reading it back; if it does not stick, it uses the GED. The GED register's address is 2^b − 0x13000, where b is the
number of physical address bits (CPUID 0x80000008, capped at 46); the system description maps the candidate pages for
b = 39–46 and the power PD picks one at boot. Reading the register returns and clears pending events; bit 3 is the
power button. Power-off writes 0x34 (SLP_TYP 5, SLP_EN) to the sleep control register at 0x600; reset falls back to
writing 1 to the same register. Memory hot-plug shifts the GED page and is not supported.

### 12.10 seL4 kernel patch

The Microkit SDK kernel stops on Cloud Hypervisor, so `tools/sel4_patch.rb` patches the machine code of `sel4_32.elf`
after the Microkit build tool copies it (the SDK is not modified):

1. MADT CPU entries are accepted when the Enabled bit is set (`flags & 1`) instead of only when `flags == 1` (Cloud
   Hypervisor also sets Online Capable).
2. `tsc_init` returns the frequency from CPUID 0x40000010 when available instead of calibrating with the PIT (Cloud
   Hypervisor has no PIT).

The script checks that each original byte sequence occurs exactly once and stops otherwise. This is a stopgap until the
fix is upstream or the kernel is built from source.

### 12.11 Cloud Hypervisor

- `VMM=ch` selects Cloud Hypervisor (v55.0, bundled in the builder image with its UEFI firmware). It always boots
  `boot.img` with UEFI; the data disk is virtio-blk (it has no NVMe).
- Networking: with `VMM=ch` the launcher starts the container with `NET_ADMIN` and `/dev/net/tun`; the entry point
  `tools/cloud-hypervisor/ch-net.sh` creates a tap, DHCP and DNS (dnsmasq), NAT and port forwarding as root, then drops
  to the host user's uid. The VM gets 192.168.249.10.
- The serial port is a Unix socket bridged to the terminal (section 11.6).
- Cloud Hypervisor empties the serial file on reset; tests append through a separate file.

---

## 13. Cloud support status

Akatsuki's responsibility ends at the boot image running on a VM; image registration and VM creation are deployment
concerns. Requirements for clouds favour current device designs (virtio 1.x, NVMe, each provider's current NIC) and do
not distort the design for legacy devices.

| | AWS (Nitro, x86_64, Intel and AMD) | Google Cloud (third generation and later: C3, C4, N4, ...) |
|---|---|---|
| Network | ENA — **driver needed** | gVNIC (DQO) — **driver needed** |
| Disk | NVMe (boot and data) — supported, data disk chosen by mark | NVMe — supported |
| Firmware | BIOS or UEFI — supported | UEFI — supported |
| TSC frequency | CPUID 0x40000010 expected | Unverified; may need measurement |
| Power | ACPI; PM1 location unknown — needs ACPI table parsing | Unverified |
| 1 GiB pages | Present on Intel and AMD | Expected |
| Serial | COM1 | COM1 |

Work needed before these clouds:

1. Measure the TSC frequency (HPET or PIT) when CPUID provides nothing, and share it with timer clients.
2. Read power information from ACPI tables (PM1 location from the FADT, reset register, `_S5` from the DSDT).
3. ENA driver for sDDF, based on the BSD-licensed common layer of AWS's drivers (`ena_com`, with an sDDF `ena_plat.h`),
   single queue, with LLQ (required for performance on newer Nitro generations).
4. gVNIC driver for sDDF, porting the DQO part of Google's BSD-licensed FreeBSD driver.

Neither NIC has a public specification; the vendors' BSD drivers serve as the specification, and GPL drivers are used
only as behavioural references. Both drivers can only be verified on real instances. No target cloud requires
rebuilding seL4.

Already sufficient: NVMe with disk selection, MSI-X, PCI bridges, VMs without an HPET, BIOS and UEFI boot disks, COM1,
RDRAND/RDSEED.

Not targeted: Google Cloud first and second generation (legacy-only virtio-net and virtio-scsi would require a legacy
virtio transport and a virtio-scsi driver), and providers whose VMs expose only legacy virtio or CPUs without 1 GiB pages.

Alternative: running Akatsuki VMs under KVM on a Linux host (QEMU or Cloud Hypervisor, both tested) needs no new drivers,
but requires bare metal or nested virtualisation.

---

## 14. Performance design

### 14.1 YJIT

CRuby is built with YJIT. YJIT needs executable memory, so the Ruby PD has a dedicated rwx region (`memory.jit`, default
48 MiB; 13 MiB was observed for Mastodon). `mem.c` serves YJIT's `PROT_NONE` reservation from it; `mprotect` is a no-op.
YJIT is enabled by `RUBY_YJIT_ENABLE=1` or by the application (Rails' `config.yjit`).

### 14.2 jemalloc

jemalloc is the Ruby PD's `malloc` (musl's oldmalloc remains selectable for comparison). It is configured for a heap
that is never returned to an OS: one arena, no background thread, no decay, `retain:false`, 4 KiB pages and 2 MiB huge
pages. `MALLOC_CONF` from the Dockerfile is ignored because Linux-oriented settings (several arenas, background threads,
decay) do not fit; `malloc.conf` or `-e MALLOC_CONF` can still add options.

### 14.3 Heap allocator

`mem.c` keeps a per-page bitmap (64 pages per word, full words skipped) and a "ever handed out" mark, so pages never
used are not zeroed again (Microkit already zero-filled them). Large aligned requests are aligned to 64 KiB or 2 MiB;
file mappings come from the top of the heap so they do not fragment the GC and jemalloc regions.

### 14.4 In-PD thread switching

Voluntary switches stay inside the Ruby PD (section 5.3). Going through the preemptor for every switch cost tens of
microseconds per hand-off. A sequence number prevents lost I/O wake-ups.

### 14.5 Driver budgets and kernel configuration

- The eth driver's MCS budget is 900 µs per 1 ms period (instead of sDDF's 100 µs per 400 µs), because VM exits on KVM
  made the driver exhaust its budget and add latency to every external round trip.
- `KERNEL_CONFIG=release` uses the SDK's release kernel. The debug kernel writes DR7 on every return to a PD, causing a
  VM exit on KVM each time. Benchmarks use the release kernel.

### 14.6 libc replacements

- `memcpy`/`memmove`/`memset` (`fastmem.c`): musl's x86_64 `memcpy` uses `rep movsq` with byte loops at both ends, which
  is slow for the short copies typical of Ruby strings and JSON. The replacement uses overlapping word copies up to
  256 bytes and `rep movsq` beyond (not `rep movsb`, which is very slow under QEMU TCG).
- `qsort_r` (`fastsort.c`): musl's smoothsort and CRuby's own qsort made `Array#sort` several times slower than glibc;
  a stable merge sort like glibc's is used, with a heapsort fallback if the work area cannot be allocated.

### 14.7 Memory footprint

Akatsuki backs every region with physical memory at boot, so footprint is managed explicitly: the three CRuby constants
(section 7.3), refusing very large `mmap` reservations (Q-19), `exclude` and CDN-served assets to shrink the archive,
no gem documentation in the archive, and VM memory computed from the build. In the project's benchmarks (`bench/`),
Mastodon's web process runs in a 912 MiB VM with a 560 MiB heap, at speed equal to or better than Docker with YJIT on
the same VMM.

---

## 15. Testing

- `rake test`: Ruby unit tests and CLI tests (no builder image, no KVM).
- `integration/build-check.sh`: builds the test applications in the builder image and checks the artifacts, including
  that no secret reaches the boot image (no KVM needed).
- `rake integration` (`integration/test_all.rb`): every test that boots a VM, with the release kernel; needs KVM.
  Scripts use `integration/lib/vm.sh`, so the same tests run on QEMU and Cloud Hypervisor (`VMM=ch`). Coverage includes
  forms and sessions, Solid Queue / Action Cable / Active Storage, shutdown and stop timeout, outbound HTTPS and DNS,
  every restart fault type, `akatsuki.yaml`, one-off tasks and terminals, PostgreSQL and MySQL, libvirt, boot disks
  (BIOS/UEFI, disk/CD-ROM), the disk mark and disk selection, PCI bridges, VMs without an HPET, C++ extensions, CDN
  assets, and repeated boots for network readiness.
- GitHub Actions runs `rake test` and the builder image build with `build-check.sh` on every push and pull request. VM
  tests are not run in CI yet (they need KVM).
- `bench/`: microbenchmarks and Rails/Mastodon comparisons against Docker in a Linux VM on the same VMM, 1 vCPU.

---

## 16. Out of scope

- Deploying to clouds (`akatsuki deploy`); this is CI/CD's job.
- Adding or removing applications at run time (static Microkit configuration).
- Features that need `fork` or `exec` (Puma cluster mode, subprocesses, Solid Queue fork mode).
- Running non-Ruby programs (Node.js, Go) or existing Docker images with Linux binaries.
- More than one core for one Ruby PD.
- ARM64 (Q-6).
- CRuby's M:N threads.

---

## 17. Remaining work

| Area | Item |
|---|---|
| Clouds | ENA and gVNIC drivers, TSC measurement, ACPI table parsing (PM1, `_S5`, reset register), INTx via `_PRT` (section 13) |
| Memory | Avoid keeping the archive twice (embedding with 4 KiB pages within the capDL initialiser's slot limit, or reading the archive from disk on demand); drop the fixed DMA addresses once Microkit can pass chosen physical addresses on x86 |
| Scaling | Several Ruby PDs (for example web and job workers) and multi-core configurations |
| Performance | Fewer `seL4_Poll` calls and FPU saves per switch; cost of forced switches on real hardware (Q-4) |
| Network | IPv6, DNS cache, egress restrictions |
| Storage | Faster writes than FAT write-through; no journal |
| Security | Data disk encryption; cloud-specific secret delivery (Q-7) |
| Time | NTP round-trip compensation, slewing, NTS |
| Observability | Logs and metrics beyond the serial console (Q-11) |
| Gems | ffi access to external libraries, Rakefile/Cargo extensions, git gems with C extensions |
| Distribution | Publishing the gem and the builder image; multi-architecture builder image; VM tests in CI with KVM |
| Verification | Real hardware and cloud instances; UEFI under libvirt; PostgreSQL TLS `verify-full` |
| Tasks | `docker exec`-style access to a running server; `SIGWINCH` |

---

## 18. Design decisions

Numbers are stable. Gaps are decisions that no longer apply.

| ID | Question | Resolution |
|---|---|---|
| Q-1 | Can an existing coroutine library (libmicrokitco) tolerate forced preemption? | No; Akatsuki has its own scheduler designed for forced preemption (section 5) |
| Q-4 | Can the preemptor interrupt the Ruby PD promptly on the same core, and at what cost? | Yes on one core (QEMU and KVM). Voluntary switches avoid the preemptor (section 5.3). Cost on real hardware and with several cores is unmeasured |
| Q-5 | Target architecture | x86_64 (Microkit board `x86_64_generic`) |
| Q-6 | ARM64 servers (e.g. Graviton) | Not supported: Microkit SDK 2.4.0 has no suitable board, and AWS would also need ENA. Out of scope |
| Q-7 | How are secrets injected? | Environment variables in the data disk's configuration area (section 9.2). Disk encryption and cloud-specific delivery are open |
| Q-8 | Entropy source | ChaCha20 seeded from RDSEED/RDRAND and virtio-rng, with continuous reseeding (section 9.3) |
| Q-9 | Terminate HTTPS in the application or at a load balancer? | At a load balancer or reverse proxy. Puma is built without SSL (`PUMA_DISABLE_SSL`, no `mini_ssl.c`); outbound TLS is supported |
| Q-10 | Default heap size, thread limit and memory layout | Heap 512 MiB, tmpfs 64 MiB, JIT 48 MiB, 32 threads, 32 sockets, all configurable in `akatsuki.yaml`; VM memory computed from the build (section 4.4) |
| Q-11 | How are logs and metrics exported? | Serial console only. Other transports are open |
| Q-12 | How are gem C extensions statically linked? | `akatsuki gemext` runs each gem's `extconf.rb` with CRuby's cross-build configuration, builds the objects, localises symbols and generates the registration table; recipes cover gems with bundled libraries (section 10.6) |
| Q-13 | Which system libraries does Akatsuki provide? | zlib, LibYAML, OpenSSL, libxml2, libxslt, libpq, MariaDB Connector/C, Libidn, ICU, libvips and its dependencies, libc++, jemalloc (section 7.2) |
| Q-14 | Which Ruby runs build-time Rails tasks such as `assets:precompile`? | The builder's host CRuby of the same version, after a host `bundle install` with the app's `Gemfile.lock`; only Ruby commands from the build stage's `RUN`s are executed (section 10.5) |
| Q-15 | Per-thread TLS | musl's `__copy_tls` creates TLS and `struct pthread`; switching `fs_base` (in the preemptor's register write or in `coop_load`) switches TLS |
| Q-17 | How does CRuby 4.0's timer thread wait (epoll/eventfd)? | CRuby is built with epoll as on Linux, and the Ruby PD implements epoll, eventfd, pipes and poll. M:N threads (`RUBY_MN_THREADS=1`) are not supported. Building without epoll made every thread hand-off go through a pipe and the timer thread |
| Q-19 | CRuby's large speculative reservations | `mmap` requests over 128 MiB are refused (CRuby runs without its 384 MiB shape cache); three CRuby constants are reduced (section 7.3) |
| Q-20 | CPU instruction set baseline | `-march=x86-64 -mtune=generic`, so it runs on QEMU's default CPU. RDRAND/RDSEED are used when present. KVM runs use the host CPU with invariant TSC |
| Q-21 | Should the glue layer implement pthreads? | No. musl's own pthreads are used; the glue layer is a Linux system call layer that implements the kernel side (futex, thread start and exit, wait interruption) (section 6) |
| Q-22 | Toolchain | clang for Akatsuki's PDs and sDDF (as sDDF's own build does), GNU ld for linking; musl, CRuby and C gem extensions with `musl-gcc`; C++ extensions with clang++ and libc++ |
| Q-23 | What does embedded CRuby initialisation lack compared with the `ruby` command? | `$0`, `RUBY_DESCRIPTION`/`Ruby::DESCRIPTION`, `$LOAD_PATH`, RubyGems, default gemspecs and YJIT setup are supplied by the Ruby PD (section 7.5) |
| Q-24 | Where can the application write? | fs PD: `<WORKDIR>/tmp`, `log`, `storage`, `/tmp`, `/home`; only `storage` persists. A fully writable overlay is not provided (section 11.1) |
| Q-25 | Wall-clock time | rtc PD (CMOS RTC) at boot, NTP after DHCP and hourly; the app starts after the first NTP answer or a timeout (section 11.3) |
| Q-26 | Language of the build tooling | Ruby for the build tool and helper scripts. The acacia metaprogram `runtime/meta.py` stays in Python because acacia is Python |
| Q-27 | PCI resources hard-coded in sDDF drivers | The pci PD enumerates devices (including behind bridges), places BARs in fixed windows, configures MSI-X or chipset INTx routing, and redirects configuration-space accesses (section 12.6). ACPI `_PRT` is not read |

Dropped: Q-2 and Q-3 (system calls needed by CRuby's timer thread and by `TCPSocket.new`; all implemented), Q-16
(pthread type compatibility; obsolete with Q-21), Q-18 (replacing components of an earlier CAmkES-based port; obsolete).

---

## 19. Rejected alternatives

| Alternative | Reason |
|---|---|
| Run Linux in a VM | Linux would remain in the trusted computing base, defeating the purpose |
| CRuby without threads | Puma does not run; contradicts running Rails and Puma unmodified |
| Cooperative N:1 threads only | No time-based preemption (section 5.1) |
| Patching CRuby's interrupt checks (`RUBY_VM_CHECK_INTS`) | Contradicts using CRuby unmodified |
| Plain seL4 without Microkit, with 1:1 threads | Gives up Microkit's static configuration and sDDF. Kept as the fallback if forced switching fails |
| Restarting only the Ruby PD on failure | Microkit cannot reset a PD's memory, and lwIP, fs PD and driver state would be inconsistent (section 11.5) |
| Building CRuby without epoll | Every thread hand-off then woke the timer thread through a pipe, which was slow (Q-17) |
| Asynchronous fs PD queues (as in LionsOS) | A synchronous PPC is simpler; the Ruby PD issues file calls inside no-switch sections anyway |
| Embedding the archive in the Ruby PD's ELF | Hundreds of MiB in the ELF exhaust the capDL initialiser's capacity; a prefill region with 2 MiB pages is used |
| Embedding the archive with 4 KiB pages unconditionally | Exceeds the capDL initialiser's slot limit for large applications |
| Reclaiming the capDL initialiser's memory | Requires changing the kernel or Microkit |
| Rebuilding the kernel for CPUs without 1 GiB pages | Not needed for the target clouds; such platforms are not targeted (section 13) |
| Akatsuki-specific Dockerfile with special build commands | The existing Rails Dockerfile is read instead, so applications need no Akatsuki-specific build file |
| A built-in deploy command | Deployment differs per cloud and belongs to CI/CD |
| Storing the restart count in CMOS | CMOS does not survive a reset on Cloud Hypervisor; the count is on the data disk (section 11.5) |
