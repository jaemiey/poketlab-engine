#!/bin/bash
# Apt sources the engine image uses, shared by build.sh and check.sh (run after `engine.sh init`).
# PHP 8.4 from ppa:ondrej/php (Ubuntu 24.04 has 8.3; current Laravel and Termux use 8.4). PHP_VERSION=8.3 keeps Ubuntu's.
# Makes sure noble-updates and noble-security are on, so the image always gets Ubuntu's latest patches.
set -euo pipefail
PHPV="${PHP_VERSION:-8.4}"

S=/etc/apt/sources.list.d/ubuntu.sources
if [ -f "$S" ] && ! grep -q 'noble-security' "$S"; then
  echo "apt-setup: $S has no noble-security" >&2; exit 1
fi

if [ "$PHPV" != 8.3 ]; then
  mkdir -p /etc/apt/keyrings
  curl -fsSL 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x14AA40EC0831756756D7F66C4F4EA0AAE5267A6C' -o /etc/apt/keyrings/ondrej-php.asc
  grep -q 'BEGIN PGP PUBLIC KEY' /etc/apt/keyrings/ondrej-php.asc
  printf 'Types: deb\nURIs: https://ppa.launchpadcontent.net/ondrej/php/ubuntu\nSuites: noble\nComponents: main\nSigned-By: /etc/apt/keyrings/ondrej-php.asc\n' > /etc/apt/sources.list.d/ondrej-php.sources
fi
apt-get update
