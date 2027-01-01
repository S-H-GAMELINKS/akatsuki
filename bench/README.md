# Benchmarks

Tools for checking Akatsuki's speed and memory against Docker during development. All of them run on the host (Docker
and KVM are required). Before measuring, always pass all tests (`rake integration` or `make -C builder test-all`).
Akatsuki runs with the release kernel.

## Conditions for fairness

| Item | Condition |
|---|---|
| VM | Run Akatsuki and Docker on the same VMM (the builder image's QEMU) with KVM, in VMs with 1 vCPU. On the Docker side, Docker runs inside a Linux (Ubuntu 24.04) VM (the same shape as using Docker on a VPS; `linux_vm.rb`) |
| Network | Both use QEMU user-mode networking. Databases etc. are reached over the same path |
| Time of day | Measure back to back in the same time window (host jitter changes results by 10-20% from day to day). Look at ratios |
| Repetitions | Run Akatsuki 3 times in a row (the heap grows as it serves requests, so one run is not enough) |

## Microbenchmarks (bench/micro)

Measure pure Ruby processing, threads, sockets, and TCP to outside the VM (`bin/micro`). The same script runs on
Akatsuki and Docker.

```sh
rake bench:micro LABEL=name        # same as ruby bench/run.rb micro name
```

Runs Akatsuki without and with YJIT, runs the same on the Docker VM, and prints a table (`compare.rb`). The first time,
it downloads the disk of the Docker-side VM (the Ubuntu cloud image). Results go to `micro/work/results/`.

## Rails apps (bench/rails)

`rails/bench.rb` loads the URLs listed in a YAML file with oha (in Docker) and measures requests per second and latency
(the format is described at the top of `rails/bench.rb`). `run.rb rails` boots the app on Akatsuki and runs it 3 times,
runs it on the Docker VM too, and prints the ratio:

```sh
ruby bench/run.rb rails LABEL --app DIR --bench FILE [--config akatsuki.yaml] [--env-file secrets.env] [--repeat N]
```

On the Docker side, the environment variables of `linux_vm.rb` (`BENCH_WORK`, `BENCH_IMAGE`, `BENCH_COMMAND`,
`BENCH_HEALTH`) determine the app's Docker image and command. Put the secret settings (`secrets.env`) in `BENCH_WORK`.

## Mastodon (bench/mastodon)

Compares Mastodon's Web (Puma). Streaming (Node.js) and Sidekiq are not compared.

```sh
ruby bench/mastodon/prepare.rb /path/to/mastodon   # copy into work/app and apply the benchmark changes (below)
(cd bench/mastodon/work/app && docker build -t akatsuki-bench/mastodon:dev .)   # the Docker-side image
ruby bench/mastodon/assets.rb                      # extract the assets built on the Docker side into work/app
ruby bench/mastodon/services.rb up                 # PostgreSQL and Redis, secret settings in work/secrets.env
ruby bench/mastodon/services.rb setup              # db:setup and benchmark data (seed.rb)
ruby bench/linux_vm.rb prepare                     # the Docker-side VM (BENCH_WORK defaults to bench/mastodon/work)
rake bench:mastodon LABEL=name                     # run Akatsuki 3 times and Docker once and print the ratio
```

- The load settings are in `mastodon/bench.yml`, and the configuration of Akatsuki's boot image is in
  `mastodon/akatsuki.yaml`
- Secrets (`work/secrets.env`) go into neither the boot image nor the Docker image (Akatsuki uses the configuration area
  of the disk, Docker uses `--env-file`). `work/` is not committed to git
- The benchmark changes (`prepare.rb`; the same changes are applied to both sides) are only initializer files that
  disable rate limiting (`BENCH_DISABLE_RATE_LIMIT`) and allow disabling YJIT (`BENCH_DISABLE_YJIT`). Gems that cannot
  run on Akatsuki yet (charlock_holmes, nsfw-rb, sassc) and the libvips initializer are excluded with `gems.without` and
  `exclude` in `akatsuki.yaml` without modifying Mastodon (the Docker side is left as is)
- To see the memory breakdown: `mastodon/memstat.rb` (amounts as seen from Ruby; prints `MEMSTAT {...}` at exit) and
  Akatsuki's `AKATSUKI_MEMSTAT=1` (amounts per heap user; `run.rb rails` boots with it set)
