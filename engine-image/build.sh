#!/bin/bash
# Builds the PoketLab engine image: Ubuntu 24.04 with everything SUPER SETUP needs already installed.
# Runs INSIDE a fresh ubuntu:24.04 container (native arm64 runner), as root:
#   docker run --rm -v "$PWD:/src" ubuntu:24.04 bash /src/engine-image/build.sh /src/dist
# Output in <out>:
#   poketlab-engine-<arch>-v<VERSION>.tar.gz (+ .sha256)
#   packages-<arch>.txt   every package and version in the image (check.sh compares against it)
#   security-<arch>.json  minimum versions of the server packages (the app compares the phone against it)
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

# 2. apt sources (+ PHP PPA), then bring EVERY package already in the base image up to the latest
#    security/updates version: the ubuntu:24.04 Docker image is only refreshed about once a month.
PHPV="${PHP_VERSION:-8.4}"
PHP_VERSION="$PHPV" bash "$SRC/engine-image/apt-setup.sh"
apt-get -y full-upgrade

# 3. what SUPER SETUP installs (Ubuntu names; keep in step with setup.sh pkgmap)
PHPPK=""; for e in cli fpm mysql curl mbstring xml zip gd intl sqlite3 bcmath opcache; do apt-cache show "php$PHPV-$e" >/dev/null 2>&1 && PHPPK="$PHPPK php$PHPV-$e"; done
apt-get install -y --no-install-recommends \
  openssl gnupg git util-linux unzip zip \
  nginx $PHPPK \
  mariadb-server mariadb-client
update-alternatives --set php "/usr/bin/php$PHPV" 2>/dev/null || true

# 4. Node.js LTS with npm (nodejs.org build: one download, no ~300 node-* debs) + PM2
case "$ARCH" in arm64) NA=arm64 ;; amd64) NA=x64 ;; *) echo "unsupported $ARCH"; exit 1 ;; esac
B=https://nodejs.org/dist/latest-v22.x
F="$(curl -fsSL "$B/SHASUMS256.txt" | awk '{print $2}' | grep -E "^node-v[0-9.]+-linux-$NA\.tar\.gz$" | head -n 1)"
curl -fsSL "$B/$F" -o /tmp/node.tgz
(cd /tmp && curl -fsSL "$B/SHASUMS256.txt" | grep " $F\$" | sed "s| $F\$| node.tgz|" | sha256sum -c -)
tar -xzf /tmp/node.tgz -C /usr --strip-components=1 --no-same-owner --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/share/doc'
mkdir -p /usr/share/doc/nodejs && mv /usr/LICENSE /usr/share/doc/nodejs/copyright
rm -f /tmp/node.tgz
UV_USE_IO_URING=0 npm install -g pm2 --no-fund --no-audit --loglevel=error

# 5. Cloudflare tunnel: latest release, checked against the sha256 GitHub records for the file
CA=$([ "$ARCH" = amd64 ] && echo amd64 || echo arm64)
CFA="cloudflared-linux-$CA"
AUTH=(); [ -n "${GH_TOKEN:-}" ] && AUTH=(-H "Authorization: Bearer $GH_TOKEN")
CFJ="$(curl -fsSL "${AUTH[@]}" https://api.github.com/repos/cloudflare/cloudflared/releases/latest)"
CFTAG="$(jq -r .tag_name <<<"$CFJ")"
CFSHA="$(jq -r --arg n "$CFA" '.assets[] | select(.name==$n) | .digest // empty' <<<"$CFJ" | sed 's/^sha256://')"
curl -fsSL -o /usr/local/bin/cloudflared "https://github.com/cloudflare/cloudflared/releases/download/$CFTAG/$CFA"
if [ -n "$CFSHA" ]; then
  echo "$CFSHA  /usr/local/bin/cloudflared" | sha256sum -c -
else
  echo "WARNING: GitHub gave no sha256 for $CFA $CFTAG; not verified" >&2
fi
chmod 755 /usr/local/bin/cloudflared

# 6. versions: the full package list (before docs are trimmed; dpkg's database is unchanged by that)
{ dpkg-query -W -f='${Package}\t${Version}\n'
  printf '~node\t%s\n' "$(node -v)"
  printf '~pm2\t%s\n' "$(UV_USE_IO_URING=0 pm2 -v 2>/dev/null | tail -1)"
  printf '~cloudflared\t%s\n' "$CFTAG"
} | sort > "$OUT/packages-$ARCH.txt"
# the server packages the app checks on existing phones (they can't swap the image, so they apt-upgrade these)
awk -F'\t' -v v="$VERSION" '
  $1 ~ /^(nginx|nginx-common|openssl|libssl3t64|mariadb-server|mariadb-client|mariadb-server-core|curl|libcurl4t64|git|libxml2|zlib1g|libc6|redis-server)$/ ||
  $1 ~ /^php[0-9.]+-(cli|fpm|common|mysql|curl|mbstring|xml|zip|gd|intl|sqlite3|bcmath|opcache)$/ ||
  $1 ~ /^~(node|cloudflared)$/ { a[n++] = sprintf("    \"%s\": \"%s\"", $1, $2) }
  END { printf "{\n  \"image\": \"%s\",\n  \"min\": {\n", v
        for (i = 0; i < n; i++) printf "%s%s\n", a[i], (i < n-1 ? "," : "")
        printf "  }\n}\n" }' "$OUT/packages-$ARCH.txt" > "$OUT/security-$ARCH.json"
jq -e .min "$OUT/security-$ARCH.json" >/dev/null

# 7. slim down: caches, docs, man pages (the phone never needs them); license files stay, the image is public
apt-get clean; rm -rf /var/lib/apt/lists/* /var/cache/apt/*.bin /root/.npm /tmp/* /var/tmp/*
find /usr/share/doc -type f ! -name copyright -delete; find /usr/share/doc -xtype l -delete
rm -rf /usr/share/man/* /usr/share/info/* /usr/share/lintian/*
find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true
find / -xdev -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
: > /var/log/dpkg.log; rm -f /var/log/apt/*.log

# 8. mark it: the app skips "Preparing Ubuntu" and SUPER SETUP skips the downloads
{ echo "version=$VERSION"; echo "arch=$ARCH"; echo "built=$(date -u +%FT%TZ)"
  echo "nginx=$(nginx -v 2>&1 | cut -d/ -f2)"; echo "php=$(php -r 'echo PHP_VERSION;')"; echo "node=$(node -v)"
  echo "mariadb=$(mariadbd --version | awk '{print $3}')"; echo "pm2=$(UV_USE_IO_URING=0 pm2 -v 2>/dev/null | tail -1)"
  echo "cloudflared=$CFTAG"; echo "openssl=$(openssl version | awk '{print $2}')"; } > /etc/poketlab-engine
date -u > /root/.pl-engine/ready
rm -f /root/.pl-engine/engine.sh          # the app writes its own copy at every start
rm -rf /root/.pm2

# 9. pack (no /proc, /sys, /dev contents; PRoot binds them on the phone)
NAME="poketlab-engine-$ARCH-v$VERSION.tar.gz"
tar --numeric-owner -czf "$OUT/$NAME" -C / \
  --exclude=./proc/* --exclude=./sys/* --exclude=./dev/* --exclude=./run/* --exclude=./src \
  --exclude=./.dockerenv --exclude=./etc/hostname --exclude=./etc/hosts --exclude=./etc/resolv.conf .
(cd "$OUT" && sha256sum "$NAME" > "$NAME.sha256")
cat /etc/poketlab-engine; ls -la "$OUT"
