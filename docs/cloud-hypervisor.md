# Installing and booting Cloud Hypervisor (docs/spec.md §12.11)

Used to check Akatsuki's boot disk on a VMM other than QEMU. Cloud Hypervisor is a VMM (Rust) on top of KVM, and the range
of devices it emulates differs from QEMU's (no legacy chipset, ACPI in "hardware-reduced" form, etc.).

> **Current status (2026-12-22):** the Rails app in integration/apps/blog runs and is reachable from the host at
> http://localhost:8080/ (docs/spec.md §12; seL4 kernel patch `tools/sel4_patch.rb`, ticker PD for VMs
> without an HPET, generic virtio PCI support).
> It also responds to the power button (ACPI GED): Ctrl-A P / `make stop-ch` stops Puma through the normal procedure and
> then powers off. CMOS is cleared on reset, so the count of consecutive restarts is kept in the configuration area of the
> data disk (`test-restart` also passes).
> The serial file is emptied on every reset. The same test scripts as for QEMU pass (except `test-libvirt` and
> `test-boot`).

## Tests

Run from the repository root (see also `builder/README.md`):

```sh
make -C builder test-ch                 # run the same test scripts as QEMU on Cloud Hypervisor (CH_TESTS)
make -C builder test-blog VMM=ch        # just one (VMM=ch adds VMM=ch KVM=1 to MAKE_ARGS)
```

Cloud Hypervisor (v55.0) and its firmware are included in the builder image (`builder/Makefile` verifies the checksums
and installs them). No host installation is needed (the installation below is for `run-ch` and running by hand). The
test scripts run the VM through `integration/lib/vm.sh`, and `VMM` switches between QEMU and Cloud Hypervisor. CI
(`.github/workflows/ci.yml`) does not boot VMs, so these tests are not run there.

## Booting

```sh
make -C builder run-ch          # build integration/apps/blog and run it on Cloud Hypervisor; the serial output goes to
                                # this terminal (Ctrl-A P for the ACPI power button, Ctrl-A X to stop)
make -C builder stop-ch         # press the ACPI power button from another terminal
```

For your own app, run the akatsuki command in the app directory:

```sh
akatsuki run -e RAILS_MASTER_KEY=... -- VMM=ch KVM=1
```

- `make run-ch` is the same as `akatsuki run integration/apps/blog --env-file ... -- VMM=ch KVM=1`. As in the tests, it uses the builder image's Cloud Hypervisor, and
  `tools/cloud-hypervisor/ch-net.sh` sets up in the container a tap, DHCP (dnsmasq; the VM gets 192.168.249.10), NAT to
  the outside, and forwarding from port 8080 (`CH_PORT`) to the VM's port 3000 (no host installation or sudo needed).
  `tools/cloud-hypervisor/serial_relay.rb` connects the serial port to the terminal
- The data disk is `integration/apps/blog/.akatsuki/build/disk.img` (same as `akatsuki run`; `make test` recreates it).
  Secrets (`integration/apps/blog/.akatsuki/secrets.env`) are rewritten into the configuration area every time
- Tunables: `CH_APP` (the app), `CH_SECRETS`, `CH_ENV` (a list of `-e K=V`), `CH_PORT`, `MAKE_ARGS` (passed to runtime.mk)
- Cloud Hypervisor v55.0 requires `image_type=raw` in `--disk` (otherwise "Image type required for disk")

The following is the procedure for running directly on the host without a container.

## Installation (host; requires x86_64 Linux and KVM)

Versions checked against the GitHub releases on 2026-12-22 (Cloud Hypervisor v55.0, firmware ch-97eeb7b09).

```sh
mkdir -p ~/opt/cloud-hypervisor && cd ~/opt/cloud-hypervisor

# The VMM itself (statically linked) and the control tool (power button, etc.)
curl -fLO https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0/cloud-hypervisor-static
curl -fLO https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0/ch-remote-static
chmod +x cloud-hypervisor-static ch-remote-static

# UEFI firmware (OVMF for Cloud Hypervisor). Akatsuki's boot.img boots with the UEFI build of GRUB
curl -fLO https://github.com/cloud-hypervisor/edk2/releases/download/ch-97eeb7b09/CLOUDHV.fd

# Check that KVM is usable (you must be in the kvm group)
ls -l /dev/kvm && ./cloud-hypervisor-static --version
```

Creating the network (tap) requires CAP_NET_ADMIN. Run as root, or grant the capability to the binary:

```sh
sudo setcap cap_net_admin+ep ~/opt/cloud-hypervisor/cloud-hypervisor-static
```

Akatsuki obtains its address via DHCP, so run a DHCP server on the tap side (e.g. dnsmasq):

```sh
sudo apt install dnsmasq-base
```

## Booting (boot.img and the data disk)

```sh
# From the repository root (or use your own app directory and its .akatsuki)
B=integration/apps/blog/.akatsuki
akatsuki build integration/apps/blog --output $B/dist -- BLK_DRIVER=virtio
akatsuki disk create $B/ch-data.img --size 1024 --env-file $B/secrets.env

CH=~/opt/cloud-hypervisor
$CH/cloud-hypervisor-static \
  --firmware $CH/CLOUDHV.fd \
  --cpus boot=1 --memory size=2048M \
  --disk path=$B/ch-data.img,image_type=raw path=$B/dist/boot.img,readonly=on,image_type=raw \
  --net tap=akatsuki0,ip=192.168.249.1,mask=255.255.255.0 \
  --serial tty --console off \
  --api-socket /tmp/akatsuki-ch.sock

# In another terminal: DHCP server on the tap (the VM gets 192.168.249.10 and up)
sudo dnsmasq --no-daemon --interface=akatsuki0 --bind-interfaces --dhcp-range=192.168.249.10,192.168.249.50,12h

# Power button (ACPI; checks how Akatsuki shuts down)
~/opt/cloud-hypervisor/ch-remote-static --api-socket /tmp/akatsuki-ch.sock power-button
```

The output of GRUB, seL4 and Akatsuki appears on the serial port (`--serial tty`). To stop, use
`ch-remote-static ... power-button` or `ch-remote-static ... shutdown-vmm`.

References: [Cloud Hypervisor README](https://github.com/cloud-hypervisor/cloud-hypervisor),
[releases](https://github.com/cloud-hypervisor/cloud-hypervisor/releases),
[firmware (edk2) releases](https://github.com/cloud-hypervisor/edk2/releases)
