#!/bin/bash
# Builds the PoketLab engine image: Ubuntu 24.04 with everything SUPER SETUP needs already installed.
# Runs INSIDE a fresh ubuntu:24.04 container (native arm64 runner), as root:
#   docker run --rm -v "$PWD:/src" ubuntu:24.04 bash /src/engine-image/build.sh /src/dist
# Output: <out>/poketlab-engine-<arch>-v<VERSION>.tar.gz (+ .sha256)
set -euo pipefail
OUT="${1:-/src/dist}"; SRC="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${ENGINE_VERSION:-$(date -u +%Y%m%d)}"
ARCH="$(dpkg --print-architecture)"            # arm64 | amd64
export DEBIAN_FRONTEND=noninteractive
mkdir -p "$OUT"

# 1. PoketLab's Termux-compatible layer + apt settings (same script the app runs)
mkdir -p /root/.pl-engine
cp "$SRC/app/src/main/assets/engine.sh" /root/.pl-engine/engine.sh
bash /root/.pl-engine/engine.sh init

# 2. what SUPER SETUP installs (Ubuntu names; keep in step with setup.sh pkgmap)
apt-get install -y --no-install-recommends \
  openssl gnupg git util-linux unzip zip \
  nginx php-cli php-fpm php-mysql php-curl php-mbstring php-xml php-zip php-gd php-intl php-sqlite3 php-bcmath \
  mariadb-server mariadb-client

# 3. Node.js LTS with npm (nodejs.org build: one download, no ~300 node-* debs) + PM2
case "$ARCH" in arm64) NA=arm64 ;; amd64) NA=x64 ;; *) echo "unsupported $ARCH"; exit 1 ;; esac
B=https://nodejs.org/dist/latest-v22.x
F="$(curl -fsSL "$B/SHASUMS256.txt" | awk '{print $2}' | grep -E "^node-v[0-9.]+-linux-$NA\.tar\.gz$" | head -n 1)"
curl -fsSL "$B/$F" -o /tmp/node.tgz
(cd /tmp && curl -fsSL "$B/SHASUMS256.txt" | grep " $F\$" | sed "s| $F\$| node.tgz|" | sha256sum -c -)
tar -xzf /tmp/node.tgz -C /usr --strip-components=1 --no-same-owner --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/share/doc'
mkdir -p /usr/share/doc/nodejs && mv /usr/LICENSE /usr/share/doc/nodejs/copyright
rm -f /tmp/node.tgz
UV_USE_IO_URING=0 npm install -g pm2 --no-fund --no-audit --loglevel=error

# 4. Cloudflare tunnel
CA=$([ "$ARCH" = amd64 ] && echo amd64 || echo arm64)
curl -fsSL -o /usr/local/bin/cloudflared "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$CA"
chmod 755 /usr/local/bin/cloudflared

# 5. slim down: caches, docs, man pages (the phone never needs them); license files stay, the image is public
apt-get clean; rm -rf /var/lib/apt/lists/* /var/cache/apt/*.bin /root/.npm /tmp/* /var/tmp/*
find /usr/share/doc -type f ! -name copyright -delete; find /usr/share/doc -xtype l -delete
rm -rf /usr/share/man/* /usr/share/info/* /usr/share/lintian/*
find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true
find / -xdev -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
: > /var/log/dpkg.log; rm -f /var/log/apt/*.log

# 6. mark it: the app skips "Preparing Ubuntu" and SUPER SETUP skips the downloads
{ echo "version=$VERSION"; echo "arch=$ARCH"; echo "built=$(date -u +%FT%TZ)"
  echo "nginx=$(nginx -v 2>&1 | cut -d/ -f2)"; echo "php=$(php -r 'echo PHP_VERSION;')"; echo "node=$(node -v)"
  echo "mariadb=$(mariadbd --version | awk '{print $3}')"; echo "pm2=$(UV_USE_IO_URING=0 pm2 -v 2>/dev/null | tail -1)"; } > /etc/poketlab-engine
date -u > /root/.pl-engine/ready
rm -f /root/.pl-engine/engine.sh          # the app writes its own copy at every start
rm -rf /root/.pm2

# 7. pack (no /proc, /sys, /dev contents; PRoot binds them on the phone)
NAME="poketlab-engine-$ARCH-v$VERSION.tar.gz"
tar --numeric-owner -czf "$OUT/$NAME" -C / \
  --exclude=./proc/* --exclude=./sys/* --exclude=./dev/* --exclude=./run/* --exclude=./src \
  --exclude=./.dockerenv --exclude=./etc/hostname --exclude=./etc/hosts --exclude=./etc/resolv.conf .
(cd "$OUT" && sha256sum "$NAME" > "$NAME.sha256")
cat /etc/poketlab-engine; ls -la "$OUT"
