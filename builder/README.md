# Akatsuki builder image

With only Docker on the host, build an Akatsuki boot image from a Rails app and boot it on QEMU to check it
(docs/spec.md §10.2, N-5). No separate seL4 build environment is needed.

## Building the image

```sh
make -C builder image   # akatsuki/builder:<version>. The first build compiles musl, external C libraries and CRuby, so it takes a while
```

If the upstream sources (`../vendor`) are missing, `../tools/vendor.rb` (same as `rake vendor`) first fetches them from
`../vendor/sources.yml` and verifies their SHA-256. The Microkit SDK and Cloud Hypervisor are likewise fetched by the
`Makefile` if missing and verified by SHA-256 (to use a local SDK: `make image MICROKIT_SDK_TARBALL=/path/to/sdk.tar.gz`).

The image contains: gcc, clang, GNU binutils, llvm-dwarfdump, python3, QEMU, Microkit SDK 2.4.0, `../vendor` (upstream
sources), prebuilt musl, CRuby and external C libraries (`../cruby`), a CRuby for the host, `../runtime`, `../tools`,
`../lib`, `../exe` (excluding secret keys).

## Usage

The `akatsuki` command on the host (`../exe/akatsuki`, `../lib/akatsuki/launcher.rb`) exposes the current directory at
the same path inside the container and runs the akatsuki command in the image. Files are created with the host user's
uid.

```sh
cd integration/apps/hello-rails
akatsuki build app -o build-docker
akatsuki run app -o build-docker -e RAILS_MASTER_KEY=$(cat app/config/master.key)
curl http://localhost:8080/                          # from another terminal
akatsuki run app -o build-docker -- KVM=1 BLK_DRIVER=virtio   # if /dev/kvm is available
```

To stop, press `Ctrl-A` `C` in the QEMU terminal to enter the monitor and type `system_powerdown` (the ACPI power
button; the same as "shut down" on a cloud VM). The Ruby PD turns this into SIGTERM, Puma finishes in-flight requests and
stops, and when Ruby exits the power is cut and QEMU exits. If it has not stopped after 10 seconds
(`-e AKATSUKI_STOP_TIMEOUT=SECONDS`), the power is cut (equivalent to `docker stop`'s SIGKILL). To stop immediately,
use `Ctrl-A` `X` (the same as pulling the plug).

Without `-o`, the work directory is `app/.akatsuki`. `make test` uses `build-docker` as well.

## Tests

```sh
cd builder
make test                                   # build hello-rails and check it with test.sh
make test MAKE_ARGS='KVM=1 BLK_DRIVER=virtio'
make test-blog MAKE_ARGS='KVM=1'            # forms in integration/apps/blog (CSRF, session, POST)
make test-blog-features MAKE_ARGS='KVM=1'   # Solid Queue, Action Cable, Active Storage
make test-shutdown MAKE_ARGS='KVM=1'        # power button -> SIGTERM -> Puma stops -> power off
make test-shutdown-timeout MAKE_ARGS='KVM=1'
make test-outbound MAKE_ARGS='KVM=1'        # DNS resolution (musl, Resolv) and HTTPS (FETCH_URL; needs outbound access)
make test-restart MAKE_ARGS='KVM=1'         # failure (FAULTS: segv abort hang panic exit oom) -> restart -> Rails responds
make test-config MAKE_ARGS='KVM=1'          # run blog with an akatsuki.yaml (../integration/akatsuki-large.yaml; 2GiB heap, etc.)
make test-task MAKE_ARGS='KVM=1'            # one-off tasks (db:prepare, runner, exit status, rails console from a pipe and a terminal)
make test-db MAKE_ARGS='KVM=1'              # PostgreSQL and MySQL (pg, trilogy, mysql2; servers run in the host's Docker)
make test-libvirt                           # GRUB boot disk and libvirt (libvirt runs in a --privileged container)
make test-disk-mark MAKE_ARGS='KVM=1'       # do not use an unlabeled data disk (no format; power off without restarting)
make test-boot MAKE_ARGS='KVM=1'            # boot from the boot disk (GRUB) (UEFI CD-ROM and disk, BIOS disk)
make test-disk-choose MAKE_ARGS='KVM=1'     # attach unlabeled disks of the same kind too (NVMe, virtio-blk) and pick the data disk
make test-pci-bridge MAKE_ARGS='KVM=1'      # put devices behind a PCIe root port or a PCI bridge (q35)
make test-blog MAKE_ARGS='KVM=1 QEMU_MACHINE=q35,hpet=off'   # VM without an HPET (the timer driver uses the ticker PD)
```

Cloud Hypervisor (a VMM other than QEMU; ../docs/cloud-hypervisor.md). Tests run the same scripts with `VMM=ch`.
Cloud Hypervisor and its firmware are in the image, so the host only needs Docker and `/dev/kvm`:

```sh
make test-ch                                # CH_TESTS (blog, blog-features, shutdown, shutdown-timeout, outbound, restart,
                                            # disk-mark, config, task) plus shutdown with the data disk listed first, on Cloud Hypervisor
make test-shutdown VMM=ch                   # just one (VMM=ch adds VMM=ch KVM=1 to MAKE_ARGS; the disk is virtio-blk)
make run-ch                                 # run integration/apps/blog on Cloud Hypervisor (akatsuki run -- VMM=ch; Ctrl-A P for the power button)
make stop-ch                                # power button from another terminal
```

With `VMM=ch`, the `akatsuki` command starts the container with `--cap-add NET_ADMIN --device /dev/net/tun`, and the entry
point (`../tools/cloud-hypervisor/ch-net.sh`) sets up the tap, DHCP and NAT as root, then switches back to the host
user's uid. Tests connect directly to the VM's port 3000 (192.168.249.10). `make test-task VMM=ch` and
`make test-db VMM=ch` can also be run (`akatsuki run APP COMMAND... -- VMM=ch`; the serial port is a Unix socket, and
`../tools/cloud-hypervisor/serial_relay.rb` connects it to the terminal. Ctrl-A X stops, Ctrl-A P presses the power
button). Not run on Cloud Hypervisor: `test-libvirt`, `test-boot` (QEMU boot disk tests; Cloud Hypervisor always boots
from the boot disk with UEFI).

## Distribution (CI/CD; docs/spec.md §11.9)

```sh
make image REVISION=$(git rev-parse HEAD)                                   # put the version (../lib/akatsuki/version.rb) and commit in the labels
make push PUSH_IMAGE=ghcr.io/OWNER/akatsuki-builder REVISION=...            # push and print the digest
```

If the Microkit SDK tarball (`MICROKIT_SDK_TARBALL`, default `../../sdk.tar.gz`) is missing, it is fetched from the
seL4/microkit GitHub releases and verified with the same checksum. CI: `../.github/workflows/ci.yml`.

## Limitations

- Gems found in `vendor/gems/rails` inside the image are copied; others are fetched from the remote in Gemfile.lock
  (rubygems.org) (the container needs network access). Local `.gem` files go via `--gems DIR` (placed under the current
  directory)
- `akatsuki run` listens on host port 8080 (changeable with `AKATSUKI_PORT`). One-off tasks
  (`akatsuki run APP COMMAND...`) do not listen. They use the same disk as the server, so stop the server first
  (if a running QEMU is using the disk, it refuses before writing the configuration area)
- In a one-off task's terminal (`rails console`), QEMU's serial multiplexer uses Ctrl-A. Ctrl-A X quits QEMU.
  Send Reline's move-to-line-start (Ctrl-A) as Ctrl-A Ctrl-A (or use the Home key)
- When input is passed through a pipe (`printf ... | akatsuki run APP bin/rails console`), the first few characters
  arriving during boot may be lost while the serial driver initializes. Run scripts with `bin/rails runner`
