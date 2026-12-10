#!/bin/bash
# Smoke test of a FINISHED engine image (not the build container), before it is published:
#   docker import dist/poketlab-engine-arm64-v<V>.tar.gz pl-engine:test
#   docker run --rm -v "$PWD/engine-image:/t:ro" pl-engine:test bash /t/smoke.sh
# Checks: every tool runs, configs parse, MariaDB starts and answers, and nginx -> PHP-FPM serves a PHP page that talks to MariaDB.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin UV_USE_IO_URING=0
fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }
ok() { echo "ok  $*"; }
T=$(mktemp -d); chmod 755 "$T"   # nginx workers must be able to read it
PIDS=()
cleanup() { rc=$?; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; wait 2>/dev/null || true; exit "$rc"; }
trap cleanup EXIT
mkdir -p /run/mysqld /run/php /var/log/nginx /var/lib/nginx

cat /etc/poketlab-engine
[ -f /root/.pl-engine/ready ] || fail "ready marker missing"
for c in nginx php mariadbd mariadb node npm pm2 cloudflared git curl jq openssl unzip; do
  command -v "$c" >/dev/null || fail "$c missing"
done; ok "tools present"
node -e 'process.exit(0)' && pm2 -v >/dev/null && ok "node + pm2"
cloudflared --version >/dev/null && ok "cloudflared"
# syntax only: the stock config listens on [::]:80, which a container without IPv6 may refuse (the phone uses its own config)
nginx -t >"$T/nt" 2>&1 || true; grep -q 'syntax is ok' "$T/nt" || { cat "$T/nt"; fail "nginx config"; }; ok "nginx config syntax"
FPM=$(ls /usr/sbin/php-fpm* | head -n 1); $FPM -t >"$T/ft" 2>&1 || { cat "$T/ft"; fail "$FPM -t"; }; ok "$FPM -t"
for e in pdo_mysql mysqli mbstring curl xml zip gd intl sqlite3 bcmath "Zend OPcache"; do
  php -m | grep -qix "$e" || fail "PHP extension $e missing"
done; ok "PHP extensions"

# MariaDB
mariadb-install-db --user=root --datadir="$T/db" --auth-root-authentication-method=normal --skip-name-resolve --force >"$T/mi.log" 2>&1 || { tail -20 "$T/mi.log"; fail "mariadb-install-db"; }
mariadbd --user=root --datadir="$T/db" --socket="$T/m.sock" --skip-networking --pid-file="$T/m.pid" >"$T/m.log" 2>&1 &
PIDS+=($!)
for _ in $(seq 60); do [ -S "$T/m.sock" ] && break; sleep 1; done
[ -S "$T/m.sock" ] || { tail -20 "$T/m.log"; fail "MariaDB did not start"; }
mariadb -S "$T/m.sock" -uroot -e 'CREATE DATABASE smoke; SELECT VERSION();' >/dev/null || fail "MariaDB query"
ok "MariaDB"

# PHP-FPM + nginx serving a PHP page that uses PDO -> MariaDB
cat > "$T/fpm.conf" <<EOF
[global]
error_log = $T/fpm.log
daemonize = no
[www]
user = root
listen = 127.0.0.1:9199
pm = static
pm.max_children = 1
EOF
$FPM -R -y "$T/fpm.conf" >/dev/null 2>&1 &
PIDS+=($!)
mkdir -p "$T/www"
cat > "$T/www/index.php" <<EOF
<?php \$d = new PDO('mysql:unix_socket=$T/m.sock;dbname=smoke', 'root', '');
echo 'smoke-ok ' . \$d->query('SELECT 40+2')->fetchColumn() . ' ' . PHP_VERSION;
EOF
cat > "$T/nginx.conf" <<EOF
user root; pid $T/nginx.pid; error_log $T/nginx.err; daemon off;
events {}
http { access_log off;
  server { listen 127.0.0.1:8199; root $T/www; index index.php;
    location ~ \.php\$ { include /etc/nginx/fastcgi_params; fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name; fastcgi_pass 127.0.0.1:9199; } } }
EOF
nginx -c "$T/nginx.conf" &
PIDS+=($!)
R=""; for _ in $(seq 30); do R=$(curl -fsS http://127.0.0.1:8199/ 2>/dev/null || true); [ -n "$R" ] && break; sleep 1; done
echo "page: $R"
[[ "$R" == "smoke-ok 42 "* ]] || { cat "$T"/nginx.err "$T"/fpm.log 2>/dev/null | tail -20; fail "nginx -> PHP -> MariaDB"; }
ok "nginx -> PHP-FPM -> MariaDB"
echo "SMOKE PASS"
