# frozen_string_literal: true

# The whole benchmark flow (measure Akatsuki and Docker in the same time window and compute the ratio; bench/README.md)
#
#   ruby bench/run.rb micro LABEL
#     Run the microbenchmarks (bench/micro) on Akatsuki (without and with YJIT) and the Docker VM (the same), and print a table
#
#   ruby bench/run.rb rails LABEL --app DIR --bench FILE [--config FILE] [--env-file FILE] [--repeat N]
#     Boot the Rails app on Akatsuki and run bench/rails/bench.rb N times in a row (default 3). Then run it once on the
#     Docker VM and print the ratio of the Akatsuki average to Docker. Also prints Akatsuki's heap peak and the number of exhaustions.
#     The Docker side is bench/linux_vm.rb (prepare it first, with environment variables such as BENCH_WORK and BENCH_IMAGE)
#
# Both boot with the release kernel (the benchmark convention). Always pass all tests (make -C builder test-all) first.
# Results are written to bench/micro/work/results/ and <--bench directory>/work/results/
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "socket"
require "timeout"
require "yaml"

ROOT = File.expand_path("..", __dir__)
AKATSUKI = [RbConfig.ruby, File.join(ROOT, "exe", "akatsuki")].freeze
LINUX_VM = [RbConfig.ruby, File.join(__dir__, "linux_vm.rb")].freeze

def sh!(*cmd, env: {}, log: nil, allow_fail: false)
  out, st = Open3.capture2e(env, *cmd)
  File.write(log, out) if log
  abort "run: #{cmd.join(' ')} failed#{log ? " (#{log})" : ''}:\n#{out.lines.last(20).join}" unless st.success? || allow_fail
  [out, st]
end

def container_running?(name)
  out, = Open3.capture2e("docker", "inspect", "-f", "{{.State.Running}}", name)
  out.strip == "true"
end

def wait_http(url, headers: [], seconds: 300)
  deadline = Time.now + seconds
  until Time.now > deadline
    out, = Open3.capture2e("curl", "-s", "-m", "3", "-o", "/dev/null", "-w", "%{http_code}",
                           *headers.flat_map { |h| ["-H", h] }, url)
    return true if out == "200"

    sleep 2
  end
  false
end

# ---- Microbenchmarks ----

def micro(label)
  dir = File.join(__dir__, "micro")
  results = File.join(dir, "work", "results")
  FileUtils.mkdir_p(results)
  # Peer for outbound TCP (runs in the host's Docker)
  unless container_running?("akatsuki-bench-ext")
    sh!("docker", "run", "--rm", "-d", "--name", "akatsuki-bench-ext", "--network", "host", "-v", "#{dir}:/app:ro",
        "-w", "/app", "docker.io/library/ruby:4.0.10-slim", "ruby", "bin/extserver")
  end
  out = File.join(dir, "work", "akatsuki")
  puts "== akatsuki build (release)"
  sh!(*AKATSUKI, "build", dir, "-o", out, "--", "KERNEL_CONFIG=release", log: File.join(dir, "work", "build.log"))
  files = []
  [0, 1].each do |y|
    puts "== akatsuki micro (YJIT #{y})"
    log = File.join(dir, "work", "run-yjit#{y}.log")
    sh!(*AKATSUKI, "run", dir, "-o", out, "-e", "MICRO_EXT=1", "-e", "MICRO_YJIT=#{y}", "--", "KVM=1",
        "QEMU_MEMORY_MIB=3072", "KERNEL_CONFIG=release", env: { "AKATSUKI_CONTAINER" => "akatsuki-bench-micro" },
        log: log, allow_fail: true)
    files << save_microbench(log, File.join(results, "#{label}-akatsuki-yjit#{y}.txt"))
  end
  puts "== docker micro (in the Linux VM)"
  vm_env = { "BENCH_WORK" => File.join(dir, "work"), "BENCH_IMAGE" => "none" }
  sh!(*LINUX_VM, "prepare", env: vm_env) unless File.exist?(File.join(dir, "work", "vm", "disk.qcow2"))
  sh!(*LINUX_VM, "boot", env: vm_env)
  share = File.join(dir, "work", "vm", "share", "micro")
  FileUtils.rm_rf(share)
  FileUtils.mkdir_p(share)
  FileUtils.cp_r(File.join(dir, "bin"), share)
  FileUtils.chmod_R("a+rX", share)
  begin
    [0, 1].each do |y|
      log = File.join(dir, "work", "docker-yjit#{y}.log")
      sh!(*LINUX_VM, "ssh", "sudo docker run --rm -v /mnt/bench/micro:/app:ro -w /app -e MICRO_EXT=1 " \
                            "-e MICRO_EXT_HOST=#{ENV.fetch('MICRO_EXT_HOST', '172.18.0.1')} -e MICRO_YJIT=#{y} " \
                            "docker.io/library/ruby:4.0.10-slim ruby bin/micro", env: vm_env, log: log)
      files << save_microbench(log, File.join(results, "#{label}-docker-vm-yjit#{y}.txt"))
    end
  ensure
    sh!(*LINUX_VM, "stop", env: vm_env, allow_fail: true)
  end
  system(RbConfig.ruby, File.join(dir, "compare.rb"), *files)
end

def save_microbench(log, dest)
  line = File.exist?(log) && File.binread(log).force_encoding("UTF-8").scrub.lines.grep(/^MICROBENCH /).last
  abort "run: no MICROBENCH line in #{log}" unless line
  File.write(dest, line)
  dest
end

# ---- Rails ----

def rails(label, o)
  bench = File.expand_path(o.fetch(:bench))
  settings = YAML.safe_load_file(bench)
  headers = Array(settings["headers"])
  health = settings.fetch("health", settings.fetch("paths").values.first)
  work = File.join(File.dirname(bench), "work")
  out = File.join(work, "akatsuki-build")
  mon = File.join(out, "build", "mon.sock")
  FileUtils.mkdir_p(work)
  config = o[:config] ? ["-c", File.expand_path(o[:config])] : []
  env_file = o[:env_file] ? ["--env-file", File.expand_path(o[:env_file])] : []

  puts "== akatsuki build (release)"
  sh!(*AKATSUKI, "build", o.fetch(:app), "-o", out, *config, "--", "KERNEL_CONFIG=release",
      log: File.join(work, "build-#{label}.log"))
  puts "== akatsuki run"
  FileUtils.rm_f(mon)
  sh!("docker", "rm", "-f", "akatsuki-bench-run", allow_fail: true)
  run_log = File.join(work, "run-#{label}.log")
  pid = Process.spawn({ "AKATSUKI_CONTAINER" => "akatsuki-bench-run" }, *AKATSUKI, "run", o.fetch(:app), "-o", out,
                      *config, *env_file, "-e", "AKATSUKI_MEMSTAT=1", "--", "KVM=1", "KERNEL_CONFIG=release",
                      "QEMU_EXTRA_ARGS=-monitor unix:#{mon},server,nowait",
                      in: File::NULL, out: run_log, err: %i[child out])
  begin
    abort "run: the app did not answer #{health} (#{run_log})" unless wait_http("http://localhost:8080#{health}", headers: headers)
    o.fetch(:repeat).times do |i|
      sh!(RbConfig.ruby, File.join(__dir__, "rails", "bench.rb"), "--config", bench, "akatsuki-#{label}-#{i + 1}",
          "http://localhost:8080", log: File.join(work, "bench-#{label}-#{i + 1}.log"))
      puts "bench #{i + 1} done"
    end
  ensure
    # Stop with the power button (QEMU monitor) and have it print the heap record at exit
    begin
      UNIXSocket.open(mon) { |s| s.write("system_powerdown\n") }
    rescue SystemCallError
      nil
    end
    begin
      Timeout.timeout(90) { Process.wait(pid) }
    rescue Timeout::Error
      sh!("docker", "rm", "-f", "akatsuki-bench-run", allow_fail: true)
      Process.wait(pid)
    end
  end
  log = File.binread(run_log).force_encoding("UTF-8").scrub
  peak = log[/memstat: heap peak, KiB=(\d+)/, 1]
  puts "akatsuki: heap peak #{peak ? format('%.0f MiB', peak.to_i / 1024.0) : 'unknown'}, " \
       "out of memory #{log.scan('OUT OF MEMORY').size} times"

  puts "== docker (in the Linux VM)"
  vm_env = { "BENCH_WORK" => work }
  sh!(*LINUX_VM, "start", env: vm_env, log: File.join(work, "linuxvm-#{label}.log"))
  begin
    sh!(RbConfig.ruby, File.join(__dir__, "rails", "bench.rb"), "--config", bench, "docker-#{label}",
        "http://localhost:18081", log: File.join(work, "bench-docker-#{label}.log"))
  ensure
    sh!(*LINUX_VM, "stop", env: vm_env, allow_fail: true)
  end
  compare(File.join(work, "results"), label, o.fetch(:repeat))
end

def compare(dir, label, repeat)
  load = ->(name) { JSON.parse(File.read(File.join(dir, "#{name}.json")))["results"] }
  runs = (1..repeat).map { |i| load.("akatsuki-#{label}-#{i}") }
  docker = load.("docker-#{label}").to_h { |r| [[r["name"], r["concurrency"]], r] }
  puts "| URL | concurrency | Akatsuki (#{repeat} runs) | Docker | Akatsuki / Docker |"
  puts "|---|---|---|---|---|"
  runs.first.each_with_index do |r, i|
    key = [r["name"], r["concurrency"]]
    rows = runs.map { |run| run[i] }
    valid = rows.select { |x| x["valid"] != false && x["rps"] }
    avg = valid.empty? ? nil : valid.sum { |x| x["rps"] } / valid.size
    d = docker[key]
    ratio = avg && d && d["rps"] ? format("%.2f", avg / d["rps"]) : "-"
    puts "| #{key[0]} | #{key[1]} | #{rows.map { |x| x['rps'] ? format('%.1f', x['rps']) : '-' }.join(' / ')} | " \
         "#{d && d['rps'] ? format('%.1f', d['rps']) : '-'} | #{ratio} |"
  end
end

command = ARGV.shift
o = { repeat: 3 }
OptionParser.new do |p|
  p.banner = "usage: ruby #{$PROGRAM_NAME} micro LABEL\n" \
             "       ruby #{$PROGRAM_NAME} rails LABEL --app DIR --bench FILE [--config FILE] [--env-file FILE] [--repeat N]"
  p.on("--app DIR", "the Rails app (rails)") { |v| o[:app] = v }
  p.on("--bench FILE", "benchmark settings for bench/rails/bench.rb (rails)") { |v| o[:bench] = v }
  p.on("--config FILE", "akatsuki.yaml (rails)") { |v| o[:config] = v }
  p.on("--env-file FILE", "secrets for the disk's config area (rails)") { |v| o[:env_file] = v }
  p.on("--repeat N", Integer, "bench.rb runs in a row on Akatsuki (rails; default 3)") { |v| o[:repeat] = v }
end.parse!
label = ARGV.shift
case command
when "micro" then label ? micro(label) : abort("usage: ruby #{$PROGRAM_NAME} micro LABEL")
when "rails"
  abort "usage: ruby #{$PROGRAM_NAME} rails LABEL --app DIR --bench FILE ..." unless label && o[:app] && o[:bench]
  rails(label, o)
else abort "usage: ruby #{$PROGRAM_NAME} micro|rails LABEL ..."
end
