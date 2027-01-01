# frozen_string_literal: true

# Run the Docker side inside a KVM VM under the same conditions as Akatsuki ("Conditions for fairness" in bench/README.md)
#
#   ruby bench/linux_vm.rb prepare   # prepare the Ubuntu disk, cloud-init and the app's Docker image (docker save)
#   ruby bench/linux_vm.rb start     # boot the VM and run the app's Web with Docker (host port 18081)
#   ruby bench/linux_vm.rb boot      # boot only the VM (microbenchmarks; BENCH_IMAGE=none is fine)
#   ruby bench/linux_vm.rb web YJIT  # recreate the Web (YJIT: 1 or 0)
#   ruby bench/linux_vm.rb ssh CMD   # run a command inside the VM
#   ruby bench/linux_vm.rb stop
#
# Environment variables (per-app settings; defaults are for the Mastodon benchmark):
#   BENCH_WORK      work directory (holds vm/ and the secret settings secrets.env; default bench/mastodon/work)
#   BENCH_IMAGE     the app's Docker image (default akatsuki-bench/mastodon:dev; none means not loaded into the VM)
#   BENCH_COMMAND   the Web command (default bundle exec puma -C config/puma.rb)
#   BENCH_HEALTH    path used to confirm startup (default /health; the Rails 8 default is /up)
#   AKATSUKI_IMAGE  the builder image (uses its QEMU and xorriso; default akatsuki/builder:<version>)
#
# The VMM is the same as Akatsuki's (the builder image's QEMU, run inside the container), with the same options:
#   -machine q35 -accel kvm -cpu host,+invtsc, 1 vCPU, 3GiB memory, virtio-net on user-mode networking
#   (slirp; same as Akatsuki's make run). PostgreSQL and Redis are reached over the same path (from slirp to the host's Docker bridge)
# The guest is the Ubuntu 24.04 cloud image (verified with SHA256SUMS). Docker is Ubuntu's docker.io.
# The app image and secrets (BENCH_WORK/secrets.env) are passed via a 9p share (BENCH_WORK/vm/share) (not put in the disk image)
require "fileutils"
require "open3"

require_relative "../lib/akatsuki/version"

WORK = File.expand_path(ENV.fetch("BENCH_WORK", File.join(__dir__, "mastodon", "work")))
DIR = File.join(WORK, "vm")
SHARE = File.join(DIR, "share")
BASE = File.join(DIR, "ubuntu-24.04-server-cloudimg-amd64.img")
BASE_URL = "https://cloud-images.ubuntu.com/releases/noble/release/ubuntu-24.04-server-cloudimg-amd64.img"
BASE_SHA256 = "ce8aacfc51dca2628edf87901336f21d0443bb9961d8523e727f33d76c2c77e2"
DISK = File.join(DIR, "disk.qcow2")
SEED = File.join(DIR, "seed.iso")
KEY = File.join(DIR, "id_ed25519")
IMAGE = ENV.fetch("BENCH_IMAGE", "akatsuki-bench/mastodon:dev")
COMMAND = ENV.fetch("BENCH_COMMAND", "bundle exec puma -C config/puma.rb")
HEALTH = ENV.fetch("BENCH_HEALTH", "/health")
BUILDER = ENV.fetch("AKATSUKI_IMAGE", "akatsuki/builder:#{Akatsuki::VERSION}")
CONTAINER = "akatsuki-bench-linuxvm"
WEB_PORT = 18_081
SSH_PORT = 12_222
MEMORY_MIB = Integer(ENV.fetch("VM_MEMORY_MIB", "3072"))

def run!(*cmd, quiet: false, **opts)
  out, st = Open3.capture2e(*cmd, **opts)
  abort "linux_vm: #{cmd.join(' ')} failed:\n#{out}" unless st.success?
  puts out unless quiet || out.strip.empty?
  out
end

def prepare
  FileUtils.mkdir_p(SHARE)
  run!("curl", "-sfL", "-o", BASE, BASE_URL) unless File.exist?(BASE)
  actual = run!("sha256sum", BASE, quiet: true).split.first
  abort "linux_vm: #{BASE}: SHA-256 mismatch (#{actual})" unless actual == BASE_SHA256

  run!("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", KEY) unless File.exist?(KEY)
  FileUtils.rm_f(DISK)
  run!("qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", BASE, DISK, "20G")

  user_data = <<~YAML
    #cloud-config
    ssh_authorized_keys:
      - #{File.read("#{KEY}.pub").strip}
    package_update: true
    packages: [docker.io]
    mounts:
      - [bench, /mnt/bench, 9p, "trans=virtio,version=9p2000.L,msize=262144,ro", "0", "0"]
    runcmd:
      - [sh, -c, "mkdir -p /mnt/bench && (mountpoint -q /mnt/bench || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,ro bench /mnt/bench)"]
      - [sh, -c, "docker load -i /mnt/bench/app.tar"]
      - [sh, -c, "echo AKATSUKI-BENCH-READY > /dev/ttyS0"]
  YAML
  seed = File.join(DIR, "seed")
  FileUtils.rm_rf(seed)
  FileUtils.mkdir_p(seed)
  File.write(File.join(seed, "user-data"), user_data)
  File.write(File.join(seed, "meta-data"), "instance-id: akatsuki-bench\nlocal-hostname: akatsuki-bench\n")
  run!("docker", "run", "--rm", "-u", "#{Process.uid}:#{Process.gid}", "-v", "#{DIR}:#{DIR}", BUILDER,
       "xorriso", "-as", "mkisofs", "-quiet", "-o", SEED, "-V", "cidata", "-J", "-r", seed)

  tar = File.join(SHARE, "app.tar")
  if IMAGE == "none"
    File.write(tar, "") # docker load in cloud-init merely fails (the VM keeps booting)
  else
    puts "linux_vm: docker save #{IMAGE} -> #{tar}"
    run!("docker", "save", "-o", tar, IMAGE)
  end
  File.chmod(0o644, tar)
  puts "linux_vm: prepared #{DISK}, #{SEED}, #{tar}"
end

def ssh(*cmd, quiet: false)
  run!("ssh", "-q", "-i", KEY, "-p", SSH_PORT.to_s, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
       "-o", "ConnectTimeout=5", "ubuntu@127.0.0.1", *cmd, quiet: quiet)
end

def ssh_ok?
  Open3.capture2e("ssh", "-q", "-i", KEY, "-p", SSH_PORT.to_s, "-o", "StrictHostKeyChecking=no", "-o",
                  "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5", "-o", "BatchMode=yes", "ubuntu@127.0.0.1",
                  "test -f /var/lib/cloud/instance/boot-finished")[1].success?
end

def boot
  abort "linux_vm: run prepare first" unless File.exist?(DISK)
  secrets = File.join(WORK, "secrets.env")
  if File.exist?(secrets)
    FileUtils.cp(secrets, File.join(SHARE, "secrets.env"))
    File.chmod(0o644, File.join(SHARE, "secrets.env"))
  end
  Open3.capture2e("docker", "rm", "-f", CONTAINER)
  kvm_gid = File.stat("/dev/kvm").gid
  qemu = ["qemu-system-x86_64", "-machine", "q35", "-accel", "kvm", "-cpu", "host,+invtsc", "-smp", "1",
          "-m", "#{MEMORY_MIB}M", "-nographic", "-serial", "file:#{DIR}/serial.log", "-monitor", "none",
          "-drive", "file=#{DISK},if=virtio,format=qcow2", "-drive", "file=#{SEED},if=virtio,format=raw,readonly=on",
          "-device", "virtio-net-pci,netdev=n0",
          "-netdev", "user,id=n0,hostfwd=tcp::8080-:3000,hostfwd=tcp::2222-:22",
          "-virtfs", "local,path=#{SHARE},mount_tag=bench,security_model=none,readonly=on"]
  # For debugging: LINUX_VM_NET_DUMP=FILE (under work/vm) writes packets in and out of the VM to a pcap (QEMU's filter-dump)
  qemu += ["-object", "filter-dump,id=netdump0,netdev=n0,file=#{ENV["LINUX_VM_NET_DUMP"]}"] if ENV["LINUX_VM_NET_DUMP"]
  run!("docker", "run", "-d", "--name", CONTAINER, "-u", "#{Process.uid}:#{Process.gid}", "--device", "/dev/kvm",
       "--group-add", kvm_gid.to_s, "-v", "#{DIR}:#{DIR}", "-p", "#{WEB_PORT}:8080", "-p", "#{SSH_PORT}:2222",
       BUILDER, *qemu, quiet: true)
  print "linux_vm: waiting for cloud-init"
  600.times do
    break if ssh_ok?

    print "."
    sleep 2
  end
  puts
  abort "linux_vm: the VM did not finish cloud-init (see #{DIR}/serial.log)" unless ssh_ok?
end

def start
  boot
  web(ENV.fetch("RUBY_YJIT_ENABLE", "1"))
end

# (Re)create and run the app's Web with Docker inside the VM
# If yjit is "0", disable YJIT. Both RUBY_YJIT_ENABLE=1 in the image's ENV and Rails's config.yjit (which enables YJIT at
# the end of boot) must be disabled (in the Mastodon benchmark, zz_bench_rate_limit.rb from prepare.rb reads BENCH_DISABLE_YJIT)
def web(yjit)
  env = yjit == "0" ? "-e RUBY_YJIT_ENABLE=0 -e BENCH_DISABLE_YJIT=true" : "-e RUBY_YJIT_ENABLE=1"
  # For debugging: LINUX_VM_WEB_ARGS adds arguments to docker run (e.g. load memstat.rb with -v and RUBYOPT; see README)
  ssh("sudo docker rm -f app >/dev/null 2>&1; sudo docker run -d --name app --env-file /mnt/bench/secrets.env " \
      "#{env} #{ENV["LINUX_VM_WEB_ARGS"]} -p 3000:3000 #{IMAGE} #{COMMAND}", quiet: true)
  120.times do
    out, = Open3.capture2e("curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "3",
                           "http://127.0.0.1:#{WEB_PORT}#{HEALTH}")
    if out == "200"
      state = ssh("sudo docker exec app bundle exec rails runner 'print RubyVM::YJIT.enabled?' 2>/dev/null", quiet: true)
      puts "linux_vm: #{IMAGE} (Docker in the VM, YJIT enabled in a new process: #{state.strip}) at http://127.0.0.1:#{WEB_PORT}"
      return
    end
    sleep 1
  end
  abort "linux_vm: the app did not answer #{HEALTH}"
end

# Run the network microbenchmark server (bench/micro/bin/netserver) with Docker inside the VM.
# Stops the app's Web and listens on the same port 3000 (host WEB_PORT). Copies bench/micro to the shared micro/ and uses it
def micronet(yjit)
  micro = File.join(SHARE, "micro")
  FileUtils.rm_rf(micro)
  FileUtils.mkdir_p(micro)
  FileUtils.cp_r(File.expand_path("micro/bin", __dir__), micro)
  FileUtils.chmod_R("a+rX", micro)
  ssh("sudo docker rm -f app micronet >/dev/null 2>&1; sudo docker run -d --name micronet -p 3000:3000 " \
      "-v /mnt/bench/micro:/app:ro -w /app -e MICRO_NET=1 -e MICRO_YJIT=#{yjit} docker.io/library/ruby:4.0.10-slim " \
      "ruby bin/micro", quiet: true)
  60.times do
    out, = Open3.capture2e("curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "3",
                           "http://127.0.0.1:#{WEB_PORT}/16")
    if out == "200"
      puts "linux_vm: netserver (Docker in the VM, MICRO_YJIT=#{yjit}) at http://127.0.0.1:#{WEB_PORT}"
      return
    end
    sleep 1
  end
  abort "linux_vm: netserver did not answer"
end

def stop
  Open3.capture2e("docker", "rm", "-f", CONTAINER)
  puts "linux_vm: removed #{CONTAINER}"
end

case ARGV[0]
when "prepare" then prepare
when "start" then start
when "boot" then boot
when "web" then web(ARGV[1] || "1")
when "micronet" then micronet(ARGV[1] || "1")
when "ssh" then puts ssh(*ARGV.drop(1), quiet: true)
when "load"
  # When the Docker image was rebuilt: docker save it to the share again and load it inside the VM (the disk is not recreated)
  tar = File.join(SHARE, "app.tar")
  run!("docker", "save", "-o", tar, IMAGE)
  File.chmod(0o644, tar)
  ssh("sudo docker load -i /mnt/bench/app.tar", quiet: true)
  puts "linux_vm: loaded #{IMAGE} into the VM"
when "stop" then stop
else abort "usage: ruby #{$PROGRAM_NAME} prepare|start|boot|web YJIT|micronet YJIT|ssh CMD|load|stop"
end
