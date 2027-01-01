# Akatsuki (暁)

Akatsuki is a runtime and build tool for running Rails apps on seL4 Microkit instead of Docker.
It builds a boot image from the app's existing `Dockerfile`, `Gemfile.lock` and `.dockerignore`, and runs it on QEMU,
Cloud Hypervisor or libvirt. Rails and Puma are not modified. Linux is not used.
The design is described in [docs/spec.md](docs/spec.md).

## Requirements

- Docker (all builds run inside the Akatsuki builder image)
- Ruby 3.4 or later (runs the host entry point `akatsuki`)
- KVM (`/dev/kvm`; works without it, but slowly)

## Usage

For now, build the builder image locally and use the gem via `path:` (distribution via RubyGems and of the image is
in preparation).

```sh
make -C /path/to/akatsuki/builder image      # build the builder image akatsuki/builder:<version>
```

```ruby
# The app's Gemfile (the Rails Dockerfile sets BUNDLE_WITHOUT=development, so this is not included in the boot image)
gem "akatsuki", path: "/path/to/akatsuki", group: :development
```

```sh
bundle exec akatsuki init                                   # akatsuki.yaml template (optional)
bundle exec akatsuki build                                  # build .akatsuki/build/loader.img
bundle exec akatsuki run -e RAILS_MASTER_KEY=... -- KVM=1   # Rails is reachable at http://localhost:8080
bundle exec akatsuki run . bin/rails db:migrate -- KVM=1    # one-off task (stop the server first)
bundle exec akatsuki build --output dist                    # artifacts for CI/CD (boot.img, manifest.json, etc.)
```

Pass secrets (`RAILS_MASTER_KEY` etc.) with `-e` or `--env-file`. They go into the configuration area of the data disk,
not into the boot image. `akatsuki --help` lists all commands.

## Configuration (akatsuki.yaml)

Only write what cannot be expressed in a Dockerfile (what Docker would decide via `docker run` or `docker compose`).
`akatsuki init` writes out every item with an explanation. Main items:

| Item | Meaning |
|---|---|
| `memory` (`heap`, `tmpfs`, `jit`) | Ruby memory, writable in-memory storage, YJIT region |
| `limits` (`threads`, `sockets`) | Limits on threads and sockets |
| `restart`, `stop_timeout`, `watchdog_timeout` | Restart policy etc. |
| `command`, `skip_build_steps`, `prebuilt` | Replacement for CMD, RUN steps not executed in the builder |
| `exclude`, `assets` | What to leave out of the archive, referencing assets from a CDN |
| `malloc` (`allocator`, `conf`) | malloc type and jemalloc settings |
| `env` | Default environment variables of the boot image (GC tuning etc.; secrets cannot be written here) |
| `gems.without` | Exclude gems that cannot run on Akatsuki (the app's files are not modified) |

## Limitations

- Only Ruby can run. Anything that starts another program (`system`, gems that invoke ffmpeg or ImageMagick commands)
  does not work (there is no fork or exec)
- C and C++ extensions of gems are built from source and linked statically (C++ uses LLVM libc++; exceptions and threads
  work too). Libraries that a gem builds itself and opens with ffi (libsass for sassc, llhttp-ffi, etc.) are also linked
  statically. Of external C libraries, only those built by Akatsuki can be used (OpenSSL, libpq, ICU, libvips (loading
  JPEG, PNG, WebP, GIF), etc.; see `NOTICE`). Gems that open other libraries with ffi (onnxruntime for nsfw-rb, etc.)
  do not work yet (exclude them with `gems.without`)
- There is one CPU

## License and user obligations

Akatsuki is licensed under the BSD 2-Clause License (`LICENSE`). The boot image contains components under other
licenses (`NOTICE`; the `components` and `gems` of `manifest.json` from `akatsuki build --output` list what went into
that boot image).

- **If you only run it as a service, there is no obligation to disclose source.** No component of the boot image is
  AGPL, and GPL and LGPL obligations arise only when you give the program to others. Letting people use it over the Web
  does not count as giving it to them
- **When you give the boot image to others** (delivery to a customer, distribution on a marketplace, etc.), you must
  provide the source of the GPL components (the seL4 kernel, GRUB in `boot.img`) or state how to obtain it. If you use
  mysql2 (MariaDB Connector/C), idn-ruby (Libidn) or ruby-vips (libvips, GLib, libexif), LGPL libraries are linked
  statically, so you also need the materials that allow relinking
- The seL4 kernel and the app are separate programs and are not linked. The app's code never becomes GPL
- The licenses of the app and its gems (Mastodon's AGPL, etc.) must be complied with separately from Akatsuki

For a final decision, consult a professional as needed.

## Development

```sh
rake vendor               # fetch upstream sources into vendor/ (vendor/sources.yml; verified by SHA-256; also runs make -C builder image)
rake test                 # Ruby tests (including CLI input/output; uses neither the builder image nor KVM)
rake integration          # build the builder image and run all tests that boot a VM (release kernel; narrow with TESTS=PATTERN)
sh integration/build-check.sh  # build the test apps (blog, cxx-app) in the builder image and check the artifacts and that no secrets leak (no KVM needed)
rake bench:micro          # microbenchmarks (Akatsuki vs. Docker; bench/README.md)
rake bench:mastodon       # Mastodon web (see bench/README.md for setup)
```

GitHub Actions (`.github/workflows/ci.yml`) runs `rake test` on every push and PR (Ruby 3.4 and the version in
`.ruby-version`, which is the same version as the CRuby in the builder image), and builds the builder image and runs
`integration/build-check.sh`. The integration tests that boot a VM need KVM, so CI does not run them yet.

| Directory | Contents |
|---|---|
| `exe/`, `lib/` | The `akatsuki` command (the only part included in the gem) |
| `runtime/` | Code of the Ruby PD and each PD, build rules (`runtime.mk`), system description (`meta.py`) |
| `cruby/`, `mk/` | Builds of musl, CRuby and C libraries (done once, inside the builder image) |
| `tools/` | Tools used by the build rules (gem placement, disk images, patching copies of sDDF, etc.) |
| `builder/` | The builder image (`Dockerfile`, `Makefile`) and targets for tests that boot a VM |
| `integration/` | Tests that boot a VM (`test_all.rb`, test scripts, test apps) |
| `test/` | Ruby tests |
| `bench/` | Benchmarks |
| `docs/` | Design specification (`spec.md`) and the Cloud Hypervisor guide (`cloud-hypervisor.md`) |
| `vendor/` | Upstream sources (components around seL4, CRuby, C libraries, gems). The repository only holds where to fetch them (`sources.yml`) and a table of SHA-256 hashes (`SHA256SUMS`); `rake vendor` fetches the contents |
