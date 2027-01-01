# frozen_string_literal: true
#
# Small test tool that receives Action Cable broadcasts over WebSocket (uses only Ruby's standard library)
#
# Usage: ruby ws_listen.rb URL ORIGIN IDENTIFIER MATCH TIMEOUT STATUS_FILE
#   URL         ws://localhost:8080/cable
#   ORIGIN      http://localhost:8080 (in production, Action Cable accepts connections only from the same origin)
#   IDENTIFIER  channel to subscribe to (JSON: {"channel":"Turbo::StreamsChannel","signed_stream_name":"..."})
#   MATCH       succeeds (exit code 0) when a broadcast containing this string arrives
#   TIMEOUT     seconds
#   STATUS_FILE "subscribed" is written here once subscribed (the test script waits for it before triggering the broadcast)
# Received broadcasts are printed to standard output.

require "json"
require "securerandom"
require "socket"
require "uri"

url, origin, identifier, match, timeout, status_file = ARGV
abort "usage: ws_listen.rb URL ORIGIN IDENTIFIER MATCH TIMEOUT STATUS_FILE" unless status_file
uri = URI(url)
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Integer(timeout)

sock = TCPSocket.new(uri.host, uri.port)
key = [SecureRandom.random_bytes(16)].pack("m0")
sock.write("GET #{uri.path} HTTP/1.1\r\nHost: #{uri.host}:#{uri.port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
           "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n" \
           "Origin: #{origin}\r\n\r\n")
header = +""
header << sock.readpartial(1) until header.end_with?("\r\n\r\n")
status = header.lines.first.to_s.strip
abort "ws: handshake failed: #{status}" unless status.include?(" 101 ")
puts "ws: connected (#{status})"

# Frames from the client are masked, as the spec requires
def send_frame(sock, opcode, payload)
  payload = payload.b
  head = [0x80 | opcode].pack("C")
  len = payload.bytesize
  head << if len < 126
            [0x80 | len].pack("C")
          elsif len < 65_536
            [0x80 | 126, len].pack("Cn")
          else
            [0x80 | 127, len].pack("CQ>")
          end
  mask = SecureRandom.random_bytes(4)
  masked = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*")
  sock.write(head + mask + masked)
end

def read_exact(sock, n)
  buf = +""
  buf << sock.readpartial(n - buf.bytesize) while buf.bytesize < n
  buf
end

def read_frame(sock)
  b1, b2 = read_exact(sock, 2).bytes
  len = b2 & 0x7f
  len = read_exact(sock, 2).unpack1("n") if len == 126
  len = read_exact(sock, 8).unpack1("Q>") if len == 127
  mask = (b2 & 0x80).zero? ? nil : read_exact(sock, 4)
  payload = read_exact(sock, len)
  payload = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*") if mask
  [b1 & 0x0f, payload]
end

loop do
  left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
  abort "ws: timed out waiting for #{match.inspect}" if left <= 0
  next unless IO.select([sock], nil, nil, [left, 1].min)

  opcode, payload = read_frame(sock)
  case opcode
  when 0x9 then send_frame(sock, 0xA, payload) # ping -> pong
  when 0x8 then abort "ws: closed by the server"
  when 0x1
    msg = JSON.parse(payload) rescue next
    case msg["type"]
    when "welcome"
      send_frame(sock, 0x1, JSON.generate({ command: "subscribe", identifier: identifier }))
    when "confirm_subscription"
      puts "ws: subscribed"
      File.write(status_file, "subscribed\n")
    when "reject_subscription"
      abort "ws: subscription rejected"
    when "ping"
      next
    else
      next unless msg["message"]

      text = msg["message"].to_s
      puts "ws: message: #{text[0, 300]}"
      if text.include?(match)
        puts "ws: got the broadcast"
        exit 0
      end
    end
  end
end
