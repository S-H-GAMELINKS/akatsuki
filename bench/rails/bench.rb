# frozen_string_literal: true

# Load-test a Rails app (the same is run on Akatsuki and Docker; bench/README.md)
#
#   ruby bench/rails/bench.rb --config bench/mastodon/bench.yml LABEL URL
#
# Load comes from oha (ghcr.io/hatoo/oha; Docker with --network host). For each URL and concurrency, warm up for warmup seconds,
# then measure for duration seconds, write results to <config directory>/work/results/<LABEL>.json, and print a table. If non-200
# responses are mixed in, that value is marked INVALID (not used for comparison).
#
# Configuration (YAML):
#   headers: ["Host: bench.example", "X-Forwarded-Proto: https"]   # added to every request
#   vars:                                                         # fetched via the API before measuring and substituted into {name} in paths
#     account: { get: "/api/v1/accounts/lookup?acct=bench00", json: id }
#   paths:                                                        # name: path (measured in the order written)
#     health: /health
#     account_statuses: "/api/v1/accounts/{account}/statuses?limit=20"
#   concurrency: [1, 5, 20]   # default [1, 5, 20]
#   duration: 20              # seconds; default 20
#   warmup: 5                 # seconds; default 5
# The environment variables DURATION, WARMUP and CONCURRENCY (space-separated) override the configuration (for quick checks)
require "fileutils"
require "json"
require "open3"
require "optparse"
require "time"
require "yaml"

config_path = nil
OptionParser.new do |p|
  p.banner = "usage: ruby #{$PROGRAM_NAME} --config FILE LABEL URL"
  p.on("--config FILE", "benchmark settings (YAML)") { |v| config_path = v }
end.parse!
label, base = ARGV
abort "usage: ruby #{$PROGRAM_NAME} --config FILE LABEL URL" unless config_path && label && base

config = YAML.safe_load_file(config_path)
abort "bench: #{config_path}: paths is required" unless config["paths"].is_a?(Hash) && !config["paths"].empty?

OHA = ENV.fetch("OHA_IMAGE", "ghcr.io/hatoo/oha:1.17.0")
DURATION = Integer(ENV.fetch("DURATION", config.fetch("duration", 20).to_s))
WARMUP = Integer(ENV.fetch("WARMUP", config.fetch("warmup", 5).to_s))
CONCURRENCY = (ENV["CONCURRENCY"]&.split || config.fetch("concurrency", [1, 5, 20])).map { |c| Integer(c.to_s) }
HEADERS = Array(config["headers"]).freeze

def get_json(url)
  out, st = Open3.capture2("curl", "-sf", "--max-time", "60", *HEADERS.flat_map { |h| ["-H", h] }, url)
  abort "bench: GET #{url} failed" unless st.success?
  JSON.parse(out)
end

vars = (config["vars"] || {}).to_h do |name, v|
  value = get_json("#{base}#{v.fetch('get')}")
  value = value.dig(*v.fetch("json").to_s.split(".")) if v["json"]
  [name, value.to_s]
end
paths = config["paths"].transform_values { |p| p.gsub(/\{(\w+)\}/) { vars.fetch(Regexp.last_match(1)) } }

def oha(url, seconds, concurrency)
  cmd = ["docker", "run", "--rm", "--network", "host", OHA, "-z", "#{seconds}s", "-c", concurrency.to_s, "--no-tui",
         "--output-format", "json", *HEADERS.flat_map { |h| ["-H", h] }, url]
  out, st = Open3.capture2(*cmd)
  abort "bench: oha failed for #{url}" unless st.success?
  JSON.parse(out)
end

results = []
paths.each do |name, path|
  url = "#{base}#{path}"
  CONCURRENCY.each do |c|
    oha(url, WARMUP, c)
    r = oha(url, DURATION, c)
    codes = r["statusCodeDistribution"] || {}
    lat = r.dig("metrics", "latency_ms") || {}
    # oha sometimes returns no response time (e.g. when there were no responses at all). Such values are not used either
    ok = codes.keys == ["200"] && !lat["p50"].nil?
    row = { "name" => name, "concurrency" => c, "rps" => r.dig("summary", "requestsPerSec"),
            "p50_ms" => lat["p50"], "p95_ms" => lat["p95"], "p99_ms" => lat["p99"], "codes" => codes, "valid" => ok }
    results << row
    ms = ->(v) { v ? format("%.2f", v) : "-" }
    printf("%-18s c=%-3d %9.1f req/s  p50 %8s ms  p99 %8s ms  %s\n", name, c, row["rps"].to_f, ms.(row["p50_ms"]),
           ms.(row["p99_ms"]), ok ? "" : "INVALID #{codes.inspect}")
  end
end

dir = File.join(File.dirname(File.expand_path(config_path)), "work", "results")
FileUtils.mkdir_p(dir)
path = File.join(dir, "#{label}.json")
File.write(path, JSON.pretty_generate({ "label" => label, "url" => base, "time" => Time.now.utc.iso8601,
                                        "duration" => DURATION, "warmup" => WARMUP, "results" => results }))
puts "bench: #{path}"
