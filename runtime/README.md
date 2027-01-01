# Akatsuki runtime (the app-independent part)

The PD sources and build rules shared by every app. `akatsuki build` (`lib/akatsuki/build.rb`) creates a work directory
for the app (default `<app>/.akatsuki`) with `environment`, `entry.rb` and a `Makefile` that sets the app's variables and
includes `runtime.mk` from here. The design is described in `docs/spec.md`.

## Layout

| Path | Contents |
|---|---|
| `runtime.mk` | Build rules (sDDF components, Akatsuki PDs, Ruby PD, gem C extensions, embedded archive, system description, boot image (loader.img), data disk, boot disk, QEMU / Cloud Hypervisor / libvirt). The top of the file lists its variables |
| `gemext-rules.mk` | Rules that build gem C extensions from a hand-written table (`GEMEXT_MODE=manual`). The default (`auto`) is the automatic build by `akatsuki gemext` |
| `meta.py` | System description (acacia metaprogram): PDs, memory regions, channels, device resources |
| `ruby/` | Ruby PD: POSIX glue layer (docs/spec.md §6), scheduler, memory, file system and network clients, lwIP configuration, `ruby_main.c` (CRuby initialisation and app startup) |
| `pd/` | Akatsuki PDs: preemptor (forced switching), fs (file system; FAT in `fsfat.c`), rtc (wall clock), pci (PCI enumeration; `pci_redirect.h` is a header the drivers read first), rng (virtio-rng), power, ticker, plus additions to the sDDF drivers (`virtio_pci.c`, `timer.c`, `tsc_freq.c`, `dbg_line.c`) |
| `include/` | Headers shared between PDs (`fs_protocol.h`, `preempt.h`, `restart.h`, `ticker.h`, `dma_layout.h`, etc.) |
| `rootfs/` | Default files overlaid on the archive (`/usr/share/zoneinfo`) |
| `boot/grub.cfg` | GRUB configuration of the boot disk (boot.img; `make boot-image`) |

musl, the external C libraries and CRuby are built in `../cruby`, upstream sources are in `../vendor` (fetched by
`rake vendor`), and the build helpers are in `../tools` (Ruby).

## Make targets

| Target | Does |
|---|---|
| `all` (default) | Build the boot image `build/loader.img` |
| `run`, `test`, `task` | Boot it on QEMU (or Cloud Hypervisor with `VMM=ch`): the server, the test script (`TEST_SCRIPT`), or a one-off command (docs/spec.md §11.6) |
| `disk-config`, `disk-reset` | Rewrite the data disk's configuration area (data is kept), or recreate the disk |
| `boot-image`, `run-boot`, `libvirt` | Build the GRUB boot disk (boot.img), boot it on QEMU with BIOS or UEFI, or write a libvirt domain XML (docs/spec.md §11.8) |
| `print-config`, `clean` | Print the boot image configuration, remove `build/` |

`akatsuki run` calls `disk-config run` (or `task` when a command is given) and `akatsuki test` calls `test`; variables
after `--` on their command line are passed to make.

## Contract with the app

| Variable (work directory file) | In the archive | Docker equivalent |
|---|---|---|
| `APP_SRC` | `/$(APP_ROOT)` (`/rails` for Rails; copied following `.dockerignore` by `akatsuki copy-app`) | `WORKDIR`, `COPY . .` |
| `APP_ENTRY` (`entry.rb`) | `/akatsuki/entry.rb` | `ENTRYPOINT` and `CMD` |
| `APP_ENVIRONMENT` (`environment`) | `/akatsuki/environment` | `ENV` |
| `APP_ROOTFS` (`runtime/rootfs`) | `/` (overlaid) | Base image (tzdata etc.) |
| `GEMS` (`gems/`) | `/usr/local/bundle` | `bundle install` |
| `DISK_CONFIG` | Data disk configuration area | `docker run -e`, `--env-file` |

At boot the Ruby PD reads `/akatsuki/environment` and the configuration area into environment variables (`crt.c`),
initialises CRuby as the `ruby` command would, waits for DHCP and NTP, and loads `/akatsuki/entry.rb` (`ruby_main.c`;
docs/spec.md §7.5). As in a container, the app may assume a working network and a correct clock from the start.

Outbound networking looks the same as in a container (docs/spec.md §11.2): `/etc/resolv.conf` is generated from the DNS
servers received by DHCP (`ruby/fs.c`, `ruby/net.c`), and the CA certificate bundle (`CA_BUNDLE`) is placed at
`/etc/ssl/cert.pem` and `/etc/ssl/certs/ca-certificates.crt`. IPv6 is not supported.

## Runtime environment variables

Set in the configuration area or `environment`. The defaults of the first three can also be set with `restart`,
`stop_timeout` and `watchdog_timeout` in `akatsuki.yaml` (docs/spec.md §11.4, §11.5).

| Environment variable | Default | Docker equivalent |
|---|---|---|
| `AKATSUKI_STOP_TIMEOUT` | 10 (seconds) | `docker stop -t` |
| `AKATSUKI_RESTART` | `on-failure` | `docker run --restart` (`no`, `on-failure[:N]`, `always`, `unless-stopped`) |
| `AKATSUKI_WATCHDOG_TIMEOUT` | 60 (seconds; 0 disables) | (restarts when Ruby threads can no longer run) |
| `AKATSUKI_RESTART_COUNT` | (set by the Ruby PD) | RestartCount in `docker inspect` |
| `AKATSUKI_NETWORK_WAIT` | 120 (seconds) | (maximum wait for DHCP) |
| `AKATSUKI_CLOCK_WAIT` | 30 (seconds) | (maximum wait for NTP; afterwards the RTC time is used) |
| `AKATSUKI_COMMAND` | (written by `akatsuki run`) | The command of `docker compose run`. No restart, no watchdog, powers off when done |
| `AKATSUKI_TTY` | (written by `akatsuki run`) | `docker run -t` (`ROWSxCOLS`; the console becomes a terminal; `ruby/tty.c`) |

## Boot image configuration (akatsuki.yaml; docs/spec.md §10.4)

`akatsuki build` sets these variables from the app's `akatsuki.yaml`. C constants are generated into
`build/config/akatsuki_config.h` (rewritten only when values change), and the region sizes are passed to
`meta.py --heap-mib --tmpfs-mib --jit-mib`.

| Variable | akatsuki.yaml | Default |
|---|---|---|
| `HEAP_MIB` | `memory.heap` | 512 |
| `TMPFS_MIB` | `memory.tmpfs` | 64 |
| `JIT_MIB` | `memory.jit` | 48 |
| `MAX_THREADS` | `limits.threads` | 32 |
| `MAX_SOCKETS` | `limits.sockets` | 32 |
| `RUBY_MALLOC` | `malloc.allocator` | `jemalloc` |

`QEMU_MEMORY_MIB`, the memory given to the VM, is computed from the build result by `../tools/vm_memory.rb` (memory
regions + boot image + `.bss` + kernel and kernel objects + 64 MiB headroom, rounded up to 16 MiB, at least 800 MiB).
Before the first build it is estimated as heap + tmpfs + 768 (also at least 800).

## Fixed in the runtime

- Writable locations (`<APP_ROOT>/tmp`, `<APP_ROOT>/log`, `<APP_ROOT>/storage`, `/tmp`, `/home`) and the persistent
  location (`<APP_ROOT>/storage`) (`ruby/fs.c`, `pd/fsfat.c`)
- PD layout and devices (`meta.py`), PCI device table (`pd/pcipd.c`). All PDs run on core 0 (`CPUS` in `runtime.mk`)
