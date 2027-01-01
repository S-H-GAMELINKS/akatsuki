# frozen_string_literal: true

# Connects the Cloud Hypervisor serial port (--serial socket=PATH) to this terminal (stdin/stdout) (docs/spec.md §12.11, §11.6)
#
# Used by make run / make task in runtime.mk (VMM=ch; akatsuki run). Cloud Hypervisor's --serial tty reads input only when
# stdin is a terminal (printf ... | akatsuki run APP bin/rails console does not work), and copying the output with tee does not put
# the terminal in raw mode (Ctrl-C does not reach the command). So the serial port is made a Unix socket and connected here:
#   - Writes socket output to stdout and copies it to the --log file (akatsuki run reads the final status from it)
#   - Sends stdin to the socket. A terminal is put in raw mode (Ctrl-C becomes SIGINT in Ruby). With a pipe, keeps reading
#     output after sending everything up to EOF
#   - On a terminal, accepts keys similar to QEMU's -serial mon:stdio: Ctrl-A X stops the VMM (like pulling the plug),
#     Ctrl-A P presses the ACPI power button (stops the server normally), Ctrl-A Ctrl-A sends Ctrl-A
#   - When the VM powers off and Cloud Hypervisor exits, the socket closes and this exits
#   - --hold-input-until TEXT: when stdin is not a terminal (a pipe), does not send input until TEXT appears in the output.
#     Cloud Hypervisor puts socket input into the serial receive buffer immediately, so anything sent during boot is lost
#     entirely while the sDDF serial driver discards the receive register during initialisation (QEMU passes it only a little at a time,
#     so only a few characters were lost). akatsuki run waits for the line that starts the command ("--- R1 one-off command:")
#
# Usage: ruby serial_relay.rb --socket PATH --api PATH --remote CH_REMOTE --pid PID [--log FILE]
#         [--hold-input-until TEXT]

require "socket"
require "io/console"
require "optparse"

opts = {}
OptionParser.new do |o|
  o.on("--socket PATH") { |v| opts[:socket] = v }
  o.on("--api PATH") { |v| opts[:api] = v }
  o.on("--remote PATH") { |v| opts[:remote] = v }
  o.on("--pid PID", Integer) { |v| opts[:pid] = v }
  o.on("--log FILE") { |v| opts[:log] = v }
  o.on("--hold-input-until TEXT") { |v| opts[:hold] = v }
end.parse!(ARGV)
abort "usage: serial_relay.rb --socket PATH --api PATH --remote CH_REMOTE --pid PID [--log FILE]" unless opts[:socket] && opts[:pid]

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH, Errno::EPERM
  false
end

# Wait for Cloud Hypervisor to create the socket
sock = nil
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
until sock
  begin
    sock = UNIXSocket.new(opts[:socket])
  rescue Errno::ENOENT, Errno::ECONNREFUSED
    abort "akatsuki: Cloud Hypervisor exited before its serial socket was ready" unless alive?(opts[:pid])
    abort "akatsuki: Cloud Hypervisor's serial socket did not appear" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    sleep 0.05
  end
end

log = opts[:log] && File.open(opts[:log], "wb")
tty = $stdin.tty?
$stdin.raw! if tty

remote = lambda do |*args|
  next unless opts[:remote] && opts[:api]

  system(opts[:remote], "--api-socket", opts[:api], *args, out: File::NULL, err: File::NULL)
end

# Whether input may be sent (--hold-input-until; no waiting on a terminal: a person types after seeing the prompt)
hold = !tty && opts[:hold]
released = Queue.new
released << true unless hold

output = Thread.new do
  seen = +""
  loop do
    data = sock.readpartial(4096)
    $stdout.write(data)
    $stdout.flush
    if log
      log.write(data)
      log.flush
    end
    next unless hold

    seen << data
    if seen.include?(hold)
      released << true
      hold = nil
    else
      seen = seen[-(hold.bytesize + 4096)..] || seen
    end
  end
rescue EOFError, IOError, Errno::ECONNRESET
  nil
end

input = Thread.new do
  released.pop # wait until sending is allowed (input meanwhile accumulates in the pipe)
  escape = false
  loop do
    data = $stdin.readpartial(1024)
    unless tty
      sock.write(data)
      next
    end
    out = +""
    data.each_char do |c|
      if escape
        escape = false
        case c
        when "x", "X"
          $stdout.write("\r\nakatsuki: stopping Cloud Hypervisor (Ctrl-A X)\r\n")
          remote.call("shutdown-vmm") || Process.kill("TERM", opts[:pid])
        when "p", "P"
          $stdout.write("\r\nakatsuki: pressing the ACPI power button (Ctrl-A P)\r\n")
          remote.call("power-button")
        when "\x01"
          out << "\x01"
        else
          out << "\x01" << c
        end
      elsif c == "\x01"
        escape = true
      else
        out << c
      end
    end
    sock.write(out) unless out.empty?
  end
rescue EOFError, IOError, Errno::EPIPE, Errno::ECONNRESET
  nil # end of stdin (pipe). Keep reading output
end

begin
  output.join
ensure
  input.kill
  $stdin.cooked! if tty
  log&.close
end
