#!/bin/bash
# Is there anything newer than the last engine image? Runs INSIDE a fresh ubuntu:24.04 container (same arch as the image):
#   docker run --rm -v "$PWD:/src" ubuntu:24.04 bash /src/engine-image/check.sh /src/dist/packages-arm64.txt /src/dist/changes.txt
# <old list> = packages-<arch>.txt from the last release. Writes "<package> <old> -> <new>" lines to <changes>
# (empty file = nothing new). An old list that is missing or empty counts as "everything changed".
set -euo pipefail
OLD="${1:?packages list}"; CH="${2:?changes file}"; SRC="$(cd "$(dirname "$0")/.." && pwd)"
export DEBIAN_FRONTEND=noninteractive
: > "$CH"
if [ ! -s "$OLD" ]; then echo "(no package list from the last image: build a new one) -> new" > "$CH"; cat "$CH"; exit 0; fi

mkdir -p /root/.pl-engine
cp "$SRC/app/src/main/assets/engine.sh" /root/.pl-engine/engine.sh
bash /root/.pl-engine/engine.sh init >/dev/null
bash "$SRC/engine-image/apt-setup.sh" >/dev/null

# apt packages: candidate (what a new build would get) newer than what the image has?
PK=$(awk -F'\t' '$1 !~ /^~/ {print $1}' "$OLD")
# shellcheck disable=SC2086
apt-cache policy $PK 2>/dev/null | awk '/^[^ ].*:$/ {p=substr($0,1,length($0)-1)} /^  Candidate:/ {print p "\t" $2}' > /tmp/cand.tsv
while IFS=$'\t' read -r p new; do
  old=$(awk -F'\t' -v p="$p" '$1==p {print $2; exit}' "$OLD")
  [ -n "$old" ] && [ "$new" != "(none)" ] || continue
  if dpkg --compare-versions "$new" gt "$old"; then echo "$p $old -> $new" >> "$CH"; fi
done < /tmp/cand.tsv

# outside apt: Node.js 22 LTS, PM2, cloudflared (CHECK_EXTRAS=0 skips them, for testing)
if [ "${CHECK_EXTRAS:-1}" = 1 ]; then
oldv() { awk -F'\t' -v p="$1" '$1==p {print $2; exit}' "$OLD"; }
NODE=$(curl -fsSL https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt | grep -oE 'node-v[0-9.]+' | head -n 1 | sed 's/^node-//')
PM2=$(curl -fsSL https://registry.npmjs.org/pm2/latest | jq -r .version)
AUTH=(); [ -n "${GH_TOKEN:-}" ] && AUTH=(-H "Authorization: Bearer $GH_TOKEN")
CF=$(curl -fsSL "${AUTH[@]}" https://api.github.com/repos/cloudflare/cloudflared/releases/latest | jq -r .tag_name)
for x in "node $NODE" "pm2 $PM2" "cloudflared $CF"; do
  # shellcheck disable=SC2086
  set -- $x; o=$(oldv "~$1")
  if [ -n "${2:-}" ] && [ "$2" != null ] && [ "$2" != "$o" ]; then echo "$1 ${o:-?} -> $2" >> "$CH"; fi
done
fi
echo "changes: $(wc -l < "$CH")"; cat "$CH"
