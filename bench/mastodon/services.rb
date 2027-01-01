# frozen_string_literal: true

# PostgreSQL and Redis for benchmarking (in the host's Docker), secret settings, and database setup
#
#   ruby bench/mastodon/services.rb up      # start PostgreSQL and Redis and create work/secrets.env (if missing)
#   ruby bench/mastodon/services.rb setup   # db:setup and benchmark data (seed.rb) with the Docker Mastodon image
#   ruby bench/mastodon/services.rb down    # remove the containers (the data is removed too)
#
# Akatsuki (QEMU or Cloud Hypervisor inside the builder container) and Docker's Mastodon both connect via the containers'
# IP addresses on Docker's default bridge (same as integration/db-test.sh). Secrets (SECRET_KEY_BASE etc.) are kept only in
# work/secrets.env (put into neither the boot image nor the Docker image; Akatsuki gets them via the configuration area of
# the disk, Docker via --env-file)
require "fileutils"
require "open3"
require "securerandom"

IMAGE = ENV.fetch("BENCH_IMAGE", "akatsuki-bench/mastodon:dev")
PG = "akatsuki-bench-postgres"
REDIS = "akatsuki-bench-redis"
PG_IMAGE = ENV.fetch("PG_IMAGE", "postgres:17-alpine")
REDIS_IMAGE = ENV.fetch("REDIS_IMAGE", "redis:7-alpine")
WORK = File.expand_path("work", __dir__)
SECRETS = File.join(WORK, "secrets.env")
LOCAL_DOMAIN = "bench.example"

def run!(*cmd, quiet: false)
  out, st = Open3.capture2e(*cmd)
  abort "services: #{cmd.join(' ')} failed:\n#{out}" unless st.success?
  puts out unless quiet || out.strip.empty?
  out.strip
end

def ip(name) = run!("docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", name, quiet: true)

def running?(name) = Open3.capture2e("docker", "inspect", "-f", "{{.State.Running}}", name)[0].strip == "true"

def env_file
  abort "services: #{SECRETS} not found (run up first)" unless File.exist?(SECRETS)
  SECRETS
end

def up
  FileUtils.mkdir_p(WORK)
  password = File.exist?(SECRETS) ? File.read(SECRETS)[/^DB_PASS=(.*)$/, 1] : SecureRandom.hex(16)
  unless running?(PG)
    run!("docker", "rm", "-f", PG, quiet: true)
    run!("docker", "run", "-d", "--name", PG, "-e", "POSTGRES_USER=mastodon", "-e", "POSTGRES_PASSWORD=#{password}",
         PG_IMAGE, quiet: true)
  end
  unless running?(REDIS)
    run!("docker", "run", "-d", "--name", REDIS, REDIS_IMAGE, quiet: true) if Open3.capture2e("docker", "rm", "-f", REDIS)
  end
  120.times do
    break if Open3.capture2e("docker", "exec", PG, "pg_isready", "-h", "127.0.0.1", "-U", "mastodon")[1].success?

    sleep 1
  end
  pg_ip = ip(PG)
  redis_ip = ip(REDIS)
  puts "services: PostgreSQL (#{PG_IMAGE}) at #{pg_ip}, Redis (#{REDIS_IMAGE}) at #{redis_ip}"

  base = if File.exist?(SECRETS)
           File.readlines(SECRETS, chomp: true).reject { |l| l.match?(/\A(DB_HOST|REDIS_HOST)=/) }
         else
           vapid = run!("docker", "run", "--rm", "-e", "SECRET_KEY_BASE_DUMMY=1", IMAGE,
                        "bundle", "exec", "rails", "mastodon:webpush:generate_vapid_key", quiet: true)
           vapid_lines = vapid.lines.map(&:strip).grep(/\AVAPID_(PRIVATE|PUBLIC)_KEY=/)
           abort "services: cannot generate the VAPID keys:\n#{vapid}" unless vapid_lines.size == 2

           ["# Benchmark secrets (created by bench/mastodon/services.rb; never put into the boot image or the Docker image)",
            "LOCAL_DOMAIN=#{LOCAL_DOMAIN}", "RAILS_ENV=production",
            "DB_USER=mastodon", "DB_PASS=#{password}", "DB_NAME=mastodon_production", "DB_PORT=5432",
            "REDIS_PORT=6379",
            "SECRET_KEY_BASE=#{SecureRandom.hex(64)}",
            "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=#{SecureRandom.alphanumeric(32)}",
            "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=#{SecureRandom.alphanumeric(32)}",
            "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=#{SecureRandom.alphanumeric(32)}",
            *vapid_lines,
            "ES_ENABLED=false", "S3_ENABLED=false", "SMTP_SERVER=localhost", "SMTP_FROM_ADDRESS=notifications@#{LOCAL_DOMAIN}",
            # Puma: Akatsuki cannot fork, so both sides use single mode (workers 0) with the same number of threads
            "WEB_CONCURRENCY=0", "MAX_THREADS=5", "RAILS_LOG_LEVEL=warn",
            # Disable Rack::Attack's limits under load (zz_bench_rate_limit.rb from prepare.rb)
            "BENCH_DISABLE_RATE_LIMIT=true"]
         end
  File.write(SECRETS, [*base, "DB_HOST=#{pg_ip}", "REDIS_HOST=#{redis_ip}"].join("\n") + "\n")
  File.chmod(0o600, SECRETS)
  puts "services: #{SECRETS}"
end

def setup
  seed = File.expand_path("seed.rb", __dir__)
  run!("docker", "run", "--rm", "--env-file", env_file, IMAGE, "bundle", "exec", "rails", "db:setup")
  run!("docker", "run", "--rm", "--env-file", env_file, "-v", "#{seed}:/opt/mastodon/tmp/bench_seed.rb:ro", IMAGE,
       "bundle", "exec", "rails", "runner", "/opt/mastodon/tmp/bench_seed.rb")
end

def down
  [PG, REDIS].each { |c| Open3.capture2e("docker", "rm", "-f", c) }
  puts "services: removed #{PG} and #{REDIS}"
end

case ARGV[0]
when "up" then up
when "setup" then setup
when "down" then down
else abort "usage: ruby #{$PROGRAM_NAME} up|setup|down"
end
