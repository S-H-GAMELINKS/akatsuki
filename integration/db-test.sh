#!/bin/sh
# PostgreSQL and MySQL test (docs/spec.md §11.7)
#
# Runs PostgreSQL and MySQL servers on the host's Docker and checks a copy of apps/blog connected to those servers.
# The copy adds pg, trilogy and mysql2 to the Gemfile and uses integration/db-test-database.yml as config/database.yml
# (same shape as rails new -d postgresql / -d mysql / -d trilogy; the 4 production databases live on the server).
# For each adapter:
#   1. bin/rails db:prepare as a one-off task (creates the 4 databases and loads the schema)
#   2. bin/rails runner as a one-off task (creates posts and counts them)
#   3. Boots as a server and runs the Rails feature test (integration/blog-features-test.sh: Active Storage, Solid Queue inside Puma,
#      Action Cable (Solid Cable), persistence across reboots). All of them use the database server
#
# QEMU runs inside the builder container and, through user-mode networking, connects to the servers on the Docker bridge
# (the containers' IP addresses).
#
# Usage (from the repository root): SECRETS=integration/apps/blog/.akatsuki/secrets.env MAKE_ARGS='KVM=1' sh integration/db-test.sh
#   DBS="postgresql trilogy mysql2" (default; adapters to check), KEEP_DB=1 (keep the servers after finishing)
#   DB_TEST_ID=NAME (appended to the work directory and server container names; kept separate when integration/test_all.rb runs adapters in parallel)
#
# The work directory (akatsuki's -o; $WORK/out) is kept outside the copy. Copied files whose contents match the previous run keep
# the previous modification time, so from the second run only what changed is rebuilt (akatsuki build compares path, size and mtime)
#   (called by make -C builder test-db)
set -u
cd "$(dirname "$0")/.."
SECRETS=${SECRETS:?SECRETS (the env file with RAILS_MASTER_KEY) is required}
MAKE_ARGS=${MAKE_ARGS:-}
DBS=${DBS:-postgresql trilogy mysql2}
PG_IMAGE=${PG_IMAGE:-postgres:18}
MYSQL_IMAGE=${MYSQL_IMAGE:-mysql:8.4}
DB_TEST_ID=${DB_TEST_ID:-}
WORK=integration/apps/blog/.akatsuki/db-test${DB_TEST_ID:+-$DB_TEST_ID}
APP=$WORK/app
OUT=$WORK/out
PG=akatsuki-test-postgres${DB_TEST_ID:+-$DB_TEST_ID}
MY=akatsuki-test-mysql${DB_TEST_ID:+-$DB_TEST_ID}
PASSWORD=akatsuki-test-password
FAILED=0

ok() { echo "db: ok: $*"; }
ng() { echo "db: FAILED: $*"; FAILED=1; }

cleanup() {
    [ -n "${KEEP_DB:-}" ] && return
    docker rm -f "$PG" "$MY" > /dev/null 2>&1
}
trap cleanup EXIT INT TERM

mkdir -p "$WORK"

# ---- Database servers ----
need_pg=; need_my=
for db in $DBS; do
    case "$db" in
        postgresql) need_pg=1 ;;
        trilogy|mysql2) need_my=1 ;;
        *) echo "db: unknown adapter $db"; exit 2 ;;
    esac
done
docker rm -f "$PG" "$MY" > /dev/null 2>&1
if [ -n "$need_pg" ]; then
    docker run -d --name "$PG" ${AKATSUKI_LABEL:+--label "$AKATSUKI_LABEL"} -e POSTGRES_USER=blog -e POSTGRES_PASSWORD="$PASSWORD" "$PG_IMAGE" > /dev/null ||
        { echo "db: cannot start $PG_IMAGE"; exit 1; }
fi
if [ -n "$need_my" ]; then
    docker run -d --name "$MY" ${AKATSUKI_LABEL:+--label "$AKATSUKI_LABEL"} -e MYSQL_ROOT_PASSWORD="$PASSWORD" "$MYSQL_IMAGE" > /dev/null ||
        { echo "db: cannot start $MYSQL_IMAGE"; exit 1; }
fi
i=0
while :; do
    ready=1
    [ -n "$need_pg" ] && ! docker exec "$PG" pg_isready -h 127.0.0.1 -U blog > /dev/null 2>&1 && ready=
    # The MySQL image restarts once after initialisation. Wait until it accepts TCP connections
    [ -n "$need_my" ] && ! docker exec "$MY" mysql -h 127.0.0.1 -uroot -p"$PASSWORD" -e 'select 1' > /dev/null 2>&1 && ready=
    [ -n "$ready" ] && break
    i=$((i + 1))
    [ "$i" -lt 120 ] || { echo "db: the database servers did not start"; exit 1; }
    sleep 1
done
ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
[ -n "$need_pg" ] && PG_IP=$(ip "$PG") && echo "db: PostgreSQL ($PG_IMAGE) at $PG_IP: $(docker exec "$PG" postgres --version)"
[ -n "$need_my" ] && MY_IP=$(ip "$MY") && echo "db: MySQL ($MYSQL_IMAGE) at $MY_IP: $(docker exec "$MY" mysqld --version)"

# TLS certificates for MySQL. A test CA issues a certificate for the server's IP address (the certificate the MySQL image creates
# automatically contains neither a host name nor an IP address; mysql2 (MariaDB Connector/C) verifies the CA and host name by default).
# The server swaps it in with ALTER INSTANCE RELOAD TLS. Only the CA certificate goes into the app. The CA is kept and reused in the
# work directory (keeping the app contents the same as last time avoids a rebuild); the server certificate is created each run for that run's IP address.
# Both become valid one day earlier: tests boot the VM with its clock 2 hours behind (TEST_RTC_BASE in runtime.mk) and correct it
# with NTP, but if NTP did not answer, Rails started with the clock still behind and rejected a just-created certificate as "not yet valid" (2026-12-24).
# What is checked (CA and host name) is unchanged
if [ -n "$need_my" ]; then
    CERTS=$WORK/mysql-certs
    mkdir -p "$CERTS"
    docker run --rm -u "$(id -u):$(id -g)" -v "$(pwd):$(pwd)" -w "$(pwd)/$CERTS" -e MY_IP="$MY_IP" \
        "${AKATSUKI_IMAGE:-akatsuki/builder:dev}" sh -c '
        NB=$(date -u -d "-1 day" +%Y%m%d%H%M%SZ) &&
        { [ -f ca.pem ] && [ -f ca-key.pem ] && [ -f ca.backdated ] ||
          { openssl req -x509 -newkey rsa:2048 -nodes -not_before "$NB" -days 3650 -subj "/CN=Akatsuki test CA" \
              -keyout ca-key.pem -out ca.pem && touch ca.backdated; }; } &&
        openssl req -newkey rsa:2048 -nodes -subj "/CN=akatsuki-test-mysql" -keyout server-key.pem -out server.csr &&
        printf "subjectAltName=IP:%s\n" "$MY_IP" > san.cnf &&
        openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial -not_before "$NB" -days 2 -extfile san.cnf \
            -out server-cert.pem' > "$WORK/certs.log" 2>&1 || { cat "$WORK/certs.log"; echo "db: FAILED: certificates"; exit 1; }
    docker exec "$MY" mkdir -p /etc/mysql-test
    for f in ca.pem server-cert.pem server-key.pem; do docker cp "$CERTS/$f" "$MY:/etc/mysql-test/$f" > /dev/null; done
    docker exec -u root "$MY" chown -R mysql:mysql /etc/mysql-test
    docker exec "$MY" mysql -h 127.0.0.1 -uroot -p"$PASSWORD" -e "SET GLOBAL ssl_ca='/etc/mysql-test/ca.pem';
        SET GLOBAL ssl_cert='/etc/mysql-test/server-cert.pem'; SET GLOBAL ssl_key='/etc/mysql-test/server-key.pem';
        ALTER INSTANCE RELOAD TLS;" 2> "$WORK/tls.log" || { cat "$WORK/tls.log"; echo "db: FAILED: TLS reload"; exit 1; }
    echo "db: MySQL TLS: a certificate for IP:$MY_IP from a test CA"
fi

# ---- App (copy of apps/blog) ----
# If a generated file (Gemfile etc.) has the same contents as last time, restore its previous modification time (the previous copy is kept in $WORK/prev)
keep_mtime() {
    prev="$WORK/prev/$1"
    if [ -f "$prev" ] && cmp -s "$prev" "$APP/$1"; then
        touch -r "$prev" "$APP/$1"
    else
        mkdir -p "$(dirname "$prev")" && cp -p "$APP/$1" "$prev"
    fi
}
rm -rf "$APP"
mkdir -p "$APP"
(cd integration/apps/blog && tar cf - --exclude=./.akatsuki --exclude=./tmp --exclude=./log --exclude=./storage \
    --exclude=./node_modules --exclude=./config/master.key .) | (cd "$APP" && tar xf -)
mkdir -p "$APP/tmp" "$APP/log" "$APP/storage"
printf '\n# PostgreSQL and MySQL (integration/db-test.sh)\ngem "pg"\ngem "trilogy"\ngem "mysql2"\n' >> "$APP/Gemfile"
cp integration/db-test-database.yml "$APP/config/database.yml"
keep_mtime Gemfile
keep_mtime config/database.yml
# CA certificate used to verify the MySQL server (created above). Put it into the app
[ -n "$need_my" ] && cp "$CERTS/ca.pem" "$APP/config/mysql-ca.pem" && keep_mtime config/mysql-ca.pem
# Add them to Gemfile.lock too, as if the developer had run bundle install (bundle lock with the builder image's Ruby; needs network access)
docker run --rm -u "$(id -u):$(id -g)" -v "$(pwd):$(pwd)" -w "$(pwd)/$APP" -e HOME=/tmp -e BUNDLE_FROZEN=false \
    -e BUNDLE_DEPLOYMENT=false "${AKATSUKI_IMAGE:-akatsuki/builder:dev}" \
    /opt/akatsuki/cruby/build/host-ruby/bin/bundle lock > "$WORK/lock.log" 2>&1 ||
    { tail -20 "$WORK/lock.log"; echo "db: FAILED: bundle lock"; exit 1; }
keep_mtime Gemfile.lock
grep -E "^    (pg|trilogy|mysql2) " "$APP/Gemfile.lock" | sed 's/^ */db: Gemfile.lock: /'
# shellcheck disable=SC2086
ruby exe/akatsuki build "$APP" -o "$OUT" --env-file "$SECRETS" -- $MAKE_ARGS > "$WORK/build.log" 2>&1 ||
    { tail -40 "$WORK/build.log"; echo "db: FAILED: akatsuki build"; exit 1; }
grep -E "gemext: (pg|trilogy|mysql2)-" "$WORK/build.log" | sed 's/^/db: /'
ok "akatsuki build with pg, trilogy and mysql2"

# ---- Per adapter ----
for db in $DBS; do
    case "$db" in
        postgresql) set -- -e DB_ADAPTER=postgresql -e DB_HOST="$PG_IP" -e DB_USERNAME=blog -e DB_PASSWORD="$PASSWORD" ;;
        trilogy|mysql2) set -- -e DB_ADAPTER="$db" -e DB_HOST="$MY_IP" -e DB_USERNAME=root -e DB_PASSWORD="$PASSWORD" \
            -e DB_SSL_CA=/rails/config/mysql-ca.pem ;;
    esac
    out="$WORK/$db"

    # shellcheck disable=SC2086
    ruby exe/akatsuki run -o "$OUT" "$APP" "$@" bin/rails db:prepare -- $MAKE_ARGS < /dev/null > "$out.prepare.log" 2>&1
    status=$?
    if [ "$status" -eq 0 ]; then
        ok "$db: bin/rails db:prepare (4 databases on the server)"
    else
        grep -av "^akatsuki: large mmap\|^MICROKIT\|^LDR" "$out.prepare.log" | tail -40
        ng "$db: bin/rails db:prepare (status $status)"
        continue
    fi

    # shellcheck disable=SC2086
    ruby exe/akatsuki run -o "$OUT" "$APP" "$@" bin/rails runner \
        'Post.create!(title: "on #{ActiveRecord::Base.connection.adapter_name}", body: "from a task"); c = ActiveRecord::Base.connection; tls = c.adapter_name =~ /postgres/i ? c.select_value("select ssl from pg_stat_ssl where pid = pg_backend_pid()") : c.select_rows("show session status like #{c.quote(%q(Ssl_version))}").dig(0, 1); puts "DB adapter=#{c.adapter_name}, server=#{c.select_value("select version()")}, tls=#{tls.inspect}, posts=#{Post.count}"' \
        -- $MAKE_ARGS < /dev/null > "$out.runner.log" 2>&1
    status=$?
    line=$(grep -a "^DB adapter=" "$out.runner.log" | tr -d '\r' | tail -1)
    if [ "$status" -eq 0 ] && [ -n "$line" ]; then
        ok "$db: $line"
    else
        grep -av "^akatsuki: large mmap\|^MICROKIT\|^LDR" "$out.runner.log" | tail -40
        ng "$db: bin/rails runner (status $status)"
        continue
    fi

    # shellcheck disable=SC2086
    ruby exe/akatsuki test "$APP" -o "$OUT" --script integration/blog-features-test.sh --stop-after 0 --env-file "$SECRETS" "$@" \
        -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async -- $MAKE_ARGS > "$out.features.log" 2>&1
    status=$?
    if [ "$status" -eq 0 ] && grep -q "^features: OK" "$out.features.log"; then
        ok "$db: $(grep '^features: OK' "$out.features.log")"
    else
        grep "^features:" "$out.features.log" | tail -20
        ng "$db: the Rails features test (status $status, log $out.features.log)"
    fi
done

if [ "$FAILED" -eq 0 ]; then
    echo "db: OK ($DBS)"
else
    echo "db: FAILED (logs in $WORK)"
    exit 1
fi
