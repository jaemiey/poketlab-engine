#!/bin/bash
# PoketLab built-in engine (2.19 beta): Ubuntu under proot, run by the PoketLab app itself — no Termux.
#   engine.sh daemon   the job runner the app talks to (one per app process)
#   engine.sh init     one-time preparation: Termux-compatible commands, apt settings, base packages
#   engine.sh boot     start the server after the app (or the phone) restarts
# The app writes a job to /root/.pl-engine/q/<id>.sh and its id to the FIFO; the result lands in <id>.out/.err/.rc.
E=/root/.pl-engine
Q=$E/q
# UV_USE_IO_URING=0: Node's io_uring file calls bypass PRoot (wrong paths) — use plain syscalls
export HOME=/root PREFIX=/usr TMPDIR=/tmp LANG=C.UTF-8 PL_ENGINE=builtin DEBIAN_FRONTEND=noninteractive UV_USE_IO_URING=0
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 2.22: pl-lane <lane> <command> [args…] — PM2 starts a server through this; the server itself runs in that lane's
# PRoot. This process stays as PM2's handle: it passes stop signals on and ends when the server ends.
# Lane not running (or conf/engine-lanes-off) → the command simply runs here, as before.
write_lane_cmd() {
  mkdir -p /usr/local/bin
  cat > /usr/local/bin/pl-lane.tmp <<'LANE'
#!/bin/bash
lane="$1"; shift
[ $# -gt 0 ] || { echo "usage: pl-lane <lane> <command> [args]" >&2; exit 2; }
E=/root/.pl-engine; Q="$E/q-$lane"; L="$E/lanes"
local_run() { exec "$@"; }
[ -f /root/poketlab/conf/engine-lanes-off ] && local_run "$@"
lp="$(cat "$E/lane-$lane.pid" 2>/dev/null)"; lt="$(cat "$E/lane-$lane.tracer" 2>/dev/null)"
tracer_ok() { [ -z "$lt" ] || [ "$lt" = 0 ] || kill -0 "$lt" 2>/dev/null; }
{ [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null && tracer_ok && [ -p "$Q/fifo" ]; } || local_run "$@"
mkdir -p "$L"; name="$lane-$(basename "$1")"
# a copy left running by an earlier handle that was killed hard: stop it first (same port)
old="$(cat "$L/$name.cpid" 2>/dev/null)"
if [ -n "$old" ] && kill -0 "$old" 2>/dev/null && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q -- "$(basename "$1")"; then
  kill -TERM "$old" 2>/dev/null
  for i in $(seq 1 120); do kill -0 "$old" 2>/dev/null || break; sleep 0.5; done
  kill -KILL "$old" 2>/dev/null
fi
rm -f "$L/$name.cpid"
id="l$(date +%s%N)$$"
# the server's output comes back through a FIFO to this process, so it still lands in PM2's log
F="$L/$name.$$.out"; rm -f "$F"; mkfifo "$F" 2>/dev/null && { cat "$F" & catp=$!; } || F=""
{
  if [ -n "$F" ]; then echo "exec >$F 2>&1 </dev/null"; else echo "exec >>$L/$name.log 2>&1 </dev/null"; fi
  echo "echo \$\$ > $L/$name.cpid.tmp && mv -f $L/$name.cpid.tmp $L/$name.cpid"
  printf 'cd %q 2>/dev/null\n' "$PWD"
  printf 'exec'; printf ' %q' "$@"; printf '\n'
} > "$Q/$id.sh.tmp" && mv -f "$Q/$id.sh.tmp" "$Q/$id.sh"
echo "$id" > "$Q/fifo"
c=""; for i in $(seq 1 100); do c="$(cat "$L/$name.cpid" 2>/dev/null)"; [ -n "$c" ] && break; sleep 0.2; done
if [ -z "$c" ]; then   # the lane didn't take it (20 s): run here instead
  rm -f "$Q/$id.sh"; [ -n "$F" ] && { kill "$catp" 2>/dev/null; rm -f "$F"; }
  echo "pl-lane: $lane didn't start $1 — running it in the main engine" >&2; local_run "$@"
fi
echo "$c" > "$L/w$$"
T="$L/w$$.tick"; rm -f "$T"; mkfifo "$T" && exec 9<>"$T"; rm -f "$T"
fwd() { kill -"$1" "$c" 2>/dev/null; }
trap 'fwd TERM' TERM INT QUIT; trap 'fwd HUP' HUP; trap 'fwd USR1' USR1; trap 'fwd USR2' USR2
while kill -0 "$c" 2>/dev/null; do
  tracer_ok || { kill -KILL "$c" 2>/dev/null; gone=1; echo "pl-lane: the $lane engine lane stopped — restarting $1" >&2; break; }   # its PRoot is gone
  read -t 3 -u 9 _ 2>/dev/null   # a wait that needs no extra process (signals still stop it at once)
done
rc=1; [ -n "$gone" ] || for i in 1 2 3 4 5 6 7 8 9 10; do [ -f "$Q/$id.rc" ] && { rc="$(cat "$Q/$id.rc")"; break; }; sleep 0.2; done
rm -f "$Q/$id".* "$L/w$$" "$F"; [ "$(cat "$L/$name.cpid" 2>/dev/null)" = "$c" ] && rm -f "$L/$name.cpid"
exit "${rc:-1}"
LANE
  chmod 755 /usr/local/bin/pl-lane.tmp && mv -f /usr/local/bin/pl-lane.tmp /usr/local/bin/pl-lane
}

case "$1" in
daemon)
  # 2.22: "engine.sh daemon <lane>" — the same job runner in a separate PRoot (web / php / db), so busy servers
  # don't wait for each other inside one PRoot (PRoot handles one system call at a time)
  if [ -n "$2" ]; then
    case "$2" in *[!a-z]*) exit 2 ;; esac
    Q="$E/q-$2"; mkdir -p "$Q" "$E/lanes"; rm -f "$Q/fifo"; mkfifo "$Q/fifo" || exit 1
    echo $$ > "$E/lane-$2.pid"
    awk '/^TracerPid:/{print $2}' /proc/self/status > "$E/lane-$2.tracer" 2>/dev/null   # this lane's PRoot
    exec 3<>"$Q/fifo"
    while read -r id <&3; do
      case "$id" in ""|*[!a-z0-9]*) continue ;; esac
      [ -f "$Q/$id.sh" ] || continue
      ( cd /root; bash "$Q/$id.sh" > "$Q/$id.out" 2> "$Q/$id.err" < /dev/null; echo $? > "$Q/$id.rc.tmp"; mv -f "$Q/$id.rc.tmp" "$Q/$id.rc" ) &
    done
    exit 0
  fi
  mkdir -p "$Q" "$E/events" "$E/lanes" /tmp /run/mysqld /run/php
  write_lane_cmd
  # Termux paths (old configs, scripts and site files moved from Termux) lead to the same places here
  mkdir -p /data/data/com.termux/files
  [ -e /data/data/com.termux/files/home ] || ln -s /root /data/data/com.termux/files/home
  [ -e /data/data/com.termux/files/usr ] || ln -s /usr /data/data/com.termux/files/usr
  rm -f "$Q/fifo"; mkfifo "$Q/fifo" || exit 1
  echo $$ > "$E/daemon.pid"
  exec 3<>"$Q/fifo"            # held open read+write: never sees EOF, writers never block
  while read -r id <&3; do
    case "$id" in ""|*[!a-z0-9]*) continue ;; esac
    [ -f "$Q/$id.sh" ] || continue
    (
      echo $BASHPID > "$Q/$id.pid"
      cd /root
      bash "$Q/$id.sh" > "$Q/$id.out" 2> "$Q/$id.err" < /dev/null
      echo $? > "$Q/$id.rc.tmp"; mv -f "$Q/$id.rc.tmp" "$Q/$id.rc"
    ) &
  done ;;

init)
  set -e
  mkdir -p /usr/local/bin "$E/events" /root/.termux/boot /root/poketlab /var/run /var/log /tmp
  chmod 1777 /tmp
  # Termux paths ($PREFIX/etc, $PREFIX/var) used by PoketLab's scripts land on the normal Ubuntu ones
  [ -e /usr/etc ] || ln -s ../etc /usr/etc
  [ -e /usr/var ] || ln -s ../var /usr/var
  # "Ubuntu inside Termux" (proot-distro) is this system itself
  mkdir -p /var/lib/proot-distro/installed-rootfs
  [ -e /var/lib/proot-distro/installed-rootfs/ubuntu ] || ln -s / /var/lib/proot-distro/installed-rootfs/ubuntu
  # apt under proot: no privilege drop, no services started by package scripts
  cat > /etc/apt/apt.conf.d/01-poketlab <<'EOF'
APT::Sandbox::User "root";
Acquire::Languages "none";
Acquire::Retries "5";
Dpkg::Use-Pty "0";
APT::Install-Recommends "0";
EOF
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d
  # everything runs as (fake) root here: let MariaDB and npm accept that
  mkdir -p /etc/mysql/conf.d /etc/mysql/mariadb.conf.d
  printf '[mysqld]\nuser=root\n' > /etc/mysql/mariadb.conf.d/99-poketlab.cnf
  mkdir -p /run/mysqld /run/php /var/log/nginx /var/lib/nginx
  printf 'prefix=/usr\nupdate-notifier=false\nfund=false\naudit=false\n' > /etc/npmrc

  # ---- Termux-compatible commands, so ctl.sh / setup.sh / agents.js run unchanged
  cat > /usr/bin/pkg <<'EOF'
#!/bin/bash
# pkg (Termux) -> apt-get, with Termux package names mapped to Ubuntu ones
map() { case "$1" in
  openssl-tool) echo openssl ;; nodejs-lts) echo nodejs ;; mariadb) echo mariadb-server mariadb-client ;;
  php) echo php-cli php-mysql php-curl php-mbstring php-xml php-zip php-gd php-intl php-sqlite3 php-bcmath ;;
  termux-api|termux-exec|proot-distro|cloudflared) ;;
  *) echo "$1" ;; esac; }
cmd="$1"; shift
case "$cmd" in
  install|i|add) a=(); for p in "$@"; do case "$p" in -*) ;; *) a+=($(map "$p")) ;; esac; done
                 [ ${#a[@]} -eq 0 ] && exit 0; exec apt-get install -y --no-install-recommends "${a[@]}" ;;
  uninstall|remove) exec apt-get remove -y "$@" ;;
  update|upgrade) apt-get update && exec apt-get "$cmd" -y ;;
  *) exec apt-get "$cmd" "$@" ;;
esac
EOF
  cat > /usr/bin/proot-distro <<'EOF'
#!/bin/bash
# proot-distro (Termux) -> this Ubuntu is already "the Ubuntu": run the command directly
case "$1" in
  login) shift; while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done; [ "$1" = "--" ] && shift
         [ $# -eq 0 ] && exec bash -l; exec "$@" ;;
  list) echo "ubuntu (installed)" ;;
  *) exit 0 ;;
esac
EOF
  for c in termux-wake-lock termux-wake-unlock termux-reload-settings termux-change-repo termux-setup-storage; do
    printf '#!/bin/sh\nexit 0\n' > /usr/bin/$c
  done
  # am / termux-am / termux-notification -> an event file the PoketLab app turns into the real Android call
  cat > /usr/bin/am <<'EOF'
#!/bin/bash
d=/root/.pl-engine/events; mkdir -p "$d"
f="$d/$(date +%s%N)-$$"
{ echo am; for a in "$@"; do printf '%s\n' "${a//$'\n'/ }"; done; } > "$f.tmp" && mv -f "$f.tmp" "$f.ev"
echo "Broadcast completed: result=0"
EOF
  cp /usr/bin/am /usr/bin/termux-am
  cat > /usr/bin/termux-notification <<'EOF'
#!/bin/bash
d=/root/.pl-engine/events; mkdir -p "$d"; f="$d/$(date +%s%N)-$$"
{ echo notify; for a in "$@"; do printf '%s\n' "${a//$'\n'/ }"; done; } > "$f.tmp" && mv -f "$f.tmp" "$f.ev"
EOF
  sed 's/echo notify/echo notify-remove/' /usr/bin/termux-notification > /usr/bin/termux-notification-remove
  # php-fpm: Ubuntu names it php-fpm8.x and it refuses to run as root without -R
  cat > /usr/bin/php-fpm <<'EOF'
#!/bin/bash
v="$(cat /root/poketlab/conf/php-version 2>/dev/null)"; b="/usr/sbin/php-fpm$v"
[ -n "$v" ] && [ -x "$b" ] || b="$(ls /usr/sbin/php-fpm[0-9]* 2>/dev/null | sort -V | tail -n 1)"
[ -n "$b" ] || { echo "php-fpm is not installed" >&2; exit 127; }
exec "$b" -R "$@"
EOF
  chmod 755 /usr/bin/pkg /usr/bin/proot-distro /usr/bin/termux-* /usr/bin/am /usr/bin/php-fpm

  # PHP, Node etc. live in "universe": make sure every component is on
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    sed -i 's/^Components: .*/Components: main restricted universe multiverse/' /etc/apt/sources.list.d/ubuntu.sources
  elif [ -f /etc/apt/sources.list ]; then
    sed -i -E 's/^(deb [^ ]+ [a-z-]+) main$/\1 main restricted universe multiverse/' /etc/apt/sources.list
  fi
  # base tools the app's own commands need (gzip/base64 come with Ubuntu)
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl jq procps psmisc util-linux less nano
  date > "$E/ready"
  echo "engine-ready" ;;

boot)
  mkdir -p /run/mysqld /run/php /tmp; chmod 1777 /tmp
  # what Termux:Boot used to do: every script in ~/.termux/boot
  for f in /root/.termux/boot/*; do [ -f "$f" ] && bash "$f" >/dev/null 2>&1; done
  echo booted ;;

heal)
  # 2.20 watchdog (the app calls it every 30 s): Android may kill processes it doesn't see as the app (the "phantom
  # process" limit). PM2 restarts its own apps; if PM2 itself is gone, start the server again the way a reboot does.
  [ -f "$E/ready" ] && [ -s /root/.pm2/dump.pm2 ] || { echo idle; exit 0; }
  p="$(cat /root/.pm2/pm2.pid 2>/dev/null)"
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then echo ok; exit 0; fi
  echo "$(date '+%d %b %H:%M:%S')  pm2 was gone — restarting the server" >> "$E/heal.log"
  tail -n 200 "$E/heal.log" > "$E/heal.log.tmp" 2>/dev/null && mv -f "$E/heal.log.tmp" "$E/heal.log"
  bash "$0" boot >/dev/null 2>&1; echo healed ;;

*) echo "usage: engine.sh daemon [lane]|init|boot|heal"; exit 2 ;;
esac
