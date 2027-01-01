# frozen_string_literal: true

# Runs all tests (the test* targets of builder/Makefile) in parallel (called on the host by make -C builder test-all)
#
#   ruby integration/test_all.rb [-j N] [--list] [PATTERN...]
#
# - Each test uses the existing builder/Makefile target as is. Long ones (test-restart, test-boot,
#   test-pci-bridge, test-disk-choose, test-db, test-ch) are split into their individual runs (fault kind, boot disk,
#   database adapter, the VMM=ch tests)
# - Up to N tests run at once (default 6; TEST_JOBS). Parallel slot i keeps its apps/blog work directory at
#   integration/apps/blog/.akatsuki/t/slotI (BLOG_OUT). The first run rebuilds from scratch (about 2 minutes); later runs rebuild only what changed
# - The longest expected tests start first. If any test fails, no new tests start, running ones are stopped (their containers
#   removed too), and the tail of the failed test's log is printed (after fixing, rerun just that test with PATTERN)
# - Logs go to integration/apps/blog/.akatsuki/t/logs/NAME.log
# - With --kernel release (TEST_KERNEL), tests run on the release kernel (KERNEL_CONFIG in runtime.mk; work directories are release-slotN)
#
# The builder image is not rebuilt (run make -C builder image first)
require "optparse"
require "fileutils"
require "securerandom"

ROOT = File.expand_path("..", __dir__)
T_DIR = File.join(ROOT, "integration/apps/blog/.akatsuki/t")
LOG_DIR = File.join(T_DIR, "logs")

# name: display name, target: builder/Makefile target, vars: make variables, est: expected seconds (measured with QEMU without KVM;
# used to start the longest ones first)
Job = Struct.new(:name, :target, :vars, :est)

def job(name, target, vars = {}, est = 60) = Job.new(name, target, vars, est)

FAULTS = %w[segv abort hang panic exit oom].freeze

def jobs
  list = [
    job("test", "test", {}, 40),
    job("test-blog", "test-blog", {}, 50),
    job("test-blog-features", "test-blog-features", {}, 55),
    job("test-shutdown", "test-shutdown", {}, 35),
    job("test-shutdown-timeout", "test-shutdown-timeout", {}, 47),
    job("test-outbound", "test-outbound", {}, 47),
    job("test-config", "test-config", {}, 61),
    job("test-assets", "test-assets", {}, 60),
    job("test-cxx", "test-cxx", {}, 60),
    job("test-task", "test-task", {}, 197),
    job("test-disk-mark", "test-disk-mark", {}, 16),
    job("test-net-repeat", "test-net-repeat", {}, 42),
    job("test-libvirt", "test-libvirt", {}, 120),
  ]
  # test-db per adapter (each with its own database server and work directory; DB_TEST_ID in integration/db-test.sh)
  %w[postgresql trilogy mysql2].each do |db|
    list << job("test-db:#{db}", "test-db", { "DBS" => db, "DB_TEST_ID" => db }, 240)
  end
  FAULTS.each do |f|
    list << job("test-restart:#{f}", "test-restart", { "FAULTS" => f, "RESTART_NO_TEST" => "" }, f == "oom" ? 70 : 40)
  end
  list << job("test-restart:no", "test-restart", { "FAULTS" => "", "RESTART_NO_TEST" => "1" }, 30)
  %w[FIRMWARE=uefi,BOOT_MEDIA=cdrom FIRMWARE=uefi,BOOT_MEDIA=disk FIRMWARE=bios,BOOT_MEDIA=disk].each do |v|
    list << job("test-boot:#{v}", "test-boot", { "BOOT_VARIANTS" => v }, 50)
  end
  %w[nvme virtio].each { |b| list << job("test-disk-choose:#{b}", "test-disk-choose", { "DISK_CHOOSE_DRIVERS" => b }, 55) }
  %w[rootport,nvme,1 rootport,virtio,1 pcibridge,nvme,0 pcibridge,virtio,1].each do |v|
    list << job("test-pci-bridge:#{v}", "test-pci-bridge", { "PCI_BRIDGE_VARIANTS" => v }, 45)
  end
  # test-ch (Cloud Hypervisor) one at a time. test-restart is split per fault kind
  %w[test-blog test-blog-features test-shutdown test-shutdown-timeout test-outbound test-disk-mark test-config].each do |t|
    list << job("ch:#{t}", t, { "VMM" => "ch" }, 60)
  end
  list << job("ch:test-task", "test-task", { "VMM" => "ch" }, 150)
  FAULTS.each do |f|
    list << job("ch:test-restart:#{f}", "test-restart", { "VMM" => "ch", "FAULTS" => f, "RESTART_NO_TEST" => "" }, 45)
  end
  list << job("ch:test-restart:no", "test-restart", { "VMM" => "ch", "FAULTS" => "", "RESTART_NO_TEST" => "1" }, 30)
  list << job("ch:test-shutdown:data-first", "test-shutdown", { "VMM" => "ch", "MAKE_ARGS" => "CH_DISK_ORDER=data-first" }, 40)
  list
end

def fmt_time(sec)
  sec = sec.round
  sec >= 60 ? format("%dm%02ds", sec / 60, sec % 60) : "#{sec}s"
end

def log_path(job) = File.join(LOG_DIR, "#{job.name.tr(':,=/', '____')}.log")

# Picks the key lines (failures, missing items, timeouts, etc.) from a failed test's log
def failure_lines(path)
  lines = File.readlines(path, chomp: true, encoding: "binary").map { |l| l.force_encoding("UTF-8").scrub }
  picked = lines.grep(/FAILED|missing|timed out|returned [^2]|not detected|Error \d|error:|faulted|panic/i)
                .reject { |l| l.include?("WARNING: Failed to write cache") }
  (picked.empty? ? lines : picked).last(15)
end

# With the release kernel, pass KERNEL_CONFIG=release to every test (runtime.mk), and keep the database tests' work directories
# separate from debug (so switching does not force a rebuild each time)
def job_vars(job, kernel)
  return job.vars if kernel == "debug"

  v = job.vars.dup
  v["MAKE_ARGS"] = [v["MAKE_ARGS"], "KERNEL_CONFIG=#{kernel}"].compact.join(" ")
  v["DB_TEST_ID"] = "#{v['DB_TEST_ID']}-#{kernel}" if v.key?("DB_TEST_ID")
  v
end

jobs_n = Integer(ENV.fetch("TEST_JOBS", "6"))
kernel = ENV.fetch("TEST_KERNEL", "release")
list_only = false
OptionParser.new do |p|
  p.banner = "usage: ruby integration/test_all.rb [-j N] [--kernel debug|release] [--list] [PATTERN...]"
  p.on("-j", "--jobs N", Integer, "tests to run at the same time (default 6, TEST_JOBS)") { |v| jobs_n = v }
  p.on("--kernel CONFIG", %w[debug release], "Microkit kernel: release (default) or debug (TEST_KERNEL)") do |v|
    kernel = v
  end
  p.on("--list", "list the tests and exit") { list_only = true }
end.parse!

selected = jobs
selected = selected.select { |j| ARGV.any? { |pat| j.name.match?(Regexp.new(pat)) } } unless ARGV.empty?
abort "test-all: no test matches #{ARGV.join(' ')}" if selected.empty?
if list_only
  selected.each { |j| puts j.name }
  exit 0
end

FileUtils.mkdir_p(LOG_DIR)
run_id = SecureRandom.hex(4)
label = "akatsuki-test-all=#{run_id}"
queue = Queue.new
selected.sort_by { |j| -j.est }.each { |j| queue << j }
jobs_n = [jobs_n, selected.size].min
lock = Mutex.new
running = {} # pid => job
failed = nil
stopper = nil
done = 0
started = Time.now
puts "test-all: #{selected.size} tests, #{jobs_n} at a time, #{kernel} kernel (logs: #{LOG_DIR})"

# On failure: stop running tests (TERM to the process group, wait a bit, remove containers, KILL whatever remains)
stop_running = lambda do
  pids = lock.synchronize { running.keys }
  pids.each { |pid| Process.kill("TERM", -pid) rescue nil }
  deadline = Time.now + 10
  sleep 0.5 while Time.now < deadline && lock.synchronize { !running.empty? }
  # Remove containers (VMs, test database servers). Also wait a bit for the scripts' cleanup (trap) to finish
  ids = `docker ps -aq --filter label=#{label}`.split
  system("docker", "rm", "-f", *ids, out: File::NULL, err: File::NULL) unless ids.empty?
  deadline = Time.now + 20
  sleep 0.5 while Time.now < deadline && lock.synchronize { !running.empty? }
  lock.synchronize { running.keys }.each { |pid| Process.kill("KILL", -pid) rescue nil }
  ids = `docker ps -aq --filter label=#{label}`.split
  system("docker", "rm", "-f", *ids, out: File::NULL, err: File::NULL) unless ids.empty?
end

workers = Array.new(jobs_n) do |slot|
  Thread.new do
    out = File.join(T_DIR, kernel == "debug" ? "slot#{slot}" : "#{kernel}-slot#{slot}")
    loop do
      j = begin
        queue.pop(true)
      rescue ThreadError
        break
      end
      break if lock.synchronize { failed }

      vars = job_vars(j, kernel).map { |k, v| "#{k}=#{v}" }
      t0 = Time.now
      pid = Process.spawn({ "AKATSUKI_LABEL" => label },
                          "make", "-C", File.join(ROOT, "builder"), "--no-print-directory", j.target, *vars,
                          "BLOG_OUT=#{out}",
                          in: File::NULL, out: log_path(j), err: %i[child out], pgroup: true)
      lock.synchronize { running[pid] = j }
      _, status = Process.wait2(pid)
      lock.synchronize do
        running.delete(pid)
        next if failed && !status.success? # ones we stopped

        done += 1
        mark = status.success? ? "ok  " : "FAIL"
        puts format("  %s [%2d/%d] %-40s %7s", mark, done, selected.size, j.name, fmt_time(Time.now - t0))
        failed = j unless status.success?
      end
      if failed.equal?(j)
        lock.synchronize { stopper = Thread.new { stop_running.call } }
        break
      end
    end
  end
end
workers.each(&:join)
stopper&.join
sleep 0.5 while lock.synchronize { !running.empty? }

total = fmt_time(Time.now - started)
if failed
  puts "test-all: FAILED: #{failed.name} after #{total} (log: #{log_path(failed)})"
  failure_lines(log_path(failed)).each { |l| puts "  | #{l}" }
  puts "test-all: rerun it with: ruby integration/test_all.rb '^#{Regexp.escape(failed.name)}$'"
  exit 1
end
puts "test-all: OK (#{selected.size} tests in #{total})"
