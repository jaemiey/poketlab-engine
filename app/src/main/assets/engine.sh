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

case "$1" in
daemon)
  mkdir -p "$Q" "$E/events" /tmp /run/mysqld /run/php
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
b="$(ls /usr/sbin/php-fpm[0-9]* 2>/dev/null | sort -V | tail -n 1)"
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

*) echo "usage: engine.sh daemon|init|boot"; exit 2 ;;
esac
