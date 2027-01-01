# frozen_string_literal: true

# Test of rails console on a terminal (called inside the builder image by integration/task-test.sh; docs/spec.md §11.6)
#
# Runs akatsuki run integration/apps/blog bin/rails console in a pseudo-terminal (PTY) and types input like a person:
#   1. A prompt appears (Reline; on a terminal, isatty is true and termios and the window size are available)
#   2. An expression is evaluated and its result shown
#   3. A line fixed with Backspace is evaluated as fixed
#   4. A running statement (sleep) can be stopped with Ctrl-C, returning to the prompt (SIGINT -> Interrupt)
#   5. The database (same disk as the server) is readable
#   6. exit quits, and akatsuki run exits with status 0
# Terminal queries (cursor position, ESC [ 6 n) are answered on the terminal's behalf.
#
# Usage: ruby integration/task_console.rb [make arguments (KVM=1 etc.)]

require "pty"
require "io/console"
require "timeout"

BOOT_TIMEOUT = Integer(ENV.fetch("BOOT_TIMEOUT", "900"))
STEP_TIMEOUT = 60

def log(msg) = puts("task_console: #{msg}")

# BLOG_OUT: work directory for integration/apps/blog (passed by task-test.sh; kept separate when test-all runs tests in parallel)
out_opt = ENV["BLOG_OUT"].to_s.empty? ? [] : ["-o", ENV["BLOG_OUT"]]
cmd = ["akatsuki", "run", *out_opt, "integration/apps/blog", "bin/rails", "console", "--", *ARGV]
out = +""
lock = Mutex.new
seen = 0 # search the output (control characters removed) after this position

PTY.spawn(*cmd) do |r, w, pid|
  r.winsize = [40, 120]
  reader = Thread.new do
    loop do
      s = r.readpartial(4096)
      $stdout.write(s)
      $stdout.flush
      lock.synchronize { out << s }
      w.write("\e[1;1R") if s.include?("\e[6n") # cursor position query
    end
  rescue EOFError, Errno::EIO
    nil
  end

  # Search the output with terminal control sequences (colors, cursor movement) removed
  # Once found, search for the next match right after it (starting at the end of what was received would skip the next prompt arriving in the same chunk and wait forever)
  plain = -> { lock.synchronize { out.gsub(/\e\[[0-9;?]*[A-Za-z]|\e[()][A-Z0-9]|\r/, "") } }
  wait_for = lambda do |what, re, timeout = STEP_TIMEOUT|
    m = nil
    Timeout.timeout(timeout) { sleep 0.2 until (m = plain.call[seen..]&.match(re)) }
    log "seen: #{what} (#{m[0].strip[0, 60].inspect})"
    seen += m.end(0)
  rescue Timeout::Error
    raise "timed out waiting for #{what} (#{re.inspect})"
  end
  type = ->(s) { s.each_char { |c| w.write(c); sleep 0.02 } }
  prompt = /\(prod\)(:\d+)?>\s*\z/ # rails console in Rails 8.1: blog(prod):001>

  begin
    wait_for.call("the console prompt", prompt, BOOT_TIMEOUT)
    raise "the console is not a terminal" unless out.include?("console is a terminal")

    type.call("puts \"TTY \#{6 * 7}\"\r")
    wait_for.call("an evaluated expression", /^TTY 42$/)
    wait_for.call("the prompt", prompt)

    # Type 7 and x, delete x with Backspace (DEL), then add 00+77: puts 700+77
    type.call("puts 7x\x7f00+77\r")
    wait_for.call("a line edited with Backspace", /^777$/)
    wait_for.call("the prompt", prompt)

    type.call("sleep 300\r")
    sleep 3
    w.write("\x03") # Ctrl-C
    # IRB catches SIGINT itself and stops the running statement (abort then interrupt! (IRB::Abort))
    wait_for.call("Ctrl-C interrupting a running statement", /interrupt/i)
    wait_for.call("the prompt after Ctrl-C", prompt)

    type.call("puts \"COUNT=\#{Post.count}\"\r")
    wait_for.call("a database query", /^COUNT=\d+$/)
    wait_for.call("the prompt", prompt)

    type.call("exit\r")
    Timeout.timeout(STEP_TIMEOUT) { Process.wait(pid) }
    status = $?.exitstatus
    raise "akatsuki run exited with status #{status}" unless status.zero?

    log "akatsuki run exited with status 0"
    log "OK"
  rescue StandardError => e
    log "FAILED: #{e.message}"
    Process.kill(:TERM, pid) rescue nil # rubocop:disable Style/RescueModifier
    exit 1
  ensure
    reader.join(5)
  end
end
