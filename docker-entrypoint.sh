#!/bin/sh
# Aligns the worker user with the host's docker.sock group so Angie's
# docker_endpoint upstream resolver can talk to the Docker daemon for
# service discovery. Idempotent: safe to run on every container start,
# whether or not the socket is mounted.
set -eu

SOCKET="${FILE_FOR_GROUP:-/var/run/docker.sock}"
TARGET_GROUP="${DOCKER_GROUP_NAME:-docker}"
USER_NAME="${ANGIE_USER:-angie}"

# The name is written into /etc/group, so it must be a plain group name.
case "$TARGET_GROUP" in
  [!a-z_]*|*[!a-z0-9_-]*) VALID_GROUP=0 ;;
  *) VALID_GROUP=1 ;;
esac

warn() { printf '[entrypoint] %s\n' "$*" >&2; }

# Prints what the socket does: `dead` (refused or missing), `slow` (no answer in time) or `alive`.
# A connect this user is not permitted to make says nothing about the daemon, and any other failure
# means we got in and only the HTTP conversation went sideways (the socket may not be Docker's), so
# both are `alive`. curl exits 7 for every failed connect; only its trace tells them apart.
socket_state() {
  rc=0
  trace="$(curl -sSv -o /dev/null --max-time "${ANGIE_SOCKET_TIMEOUT:-2}" \
                --unix-socket "$SOCKET" http://localhost/_ping 2>&1)" || rc=$?
  case "$rc" in
    28) echo slow ;;
    7)  case "$trace" in *'Permission denied'*) echo alive ;; *) echo dead ;; esac ;;
    *)  echo alive ;;
  esac
}

# ── worker_processes ────────────────────────────────────────────
# Angie's own `auto` counts host CPUs and ignores the container's CPU
# quota, so a `cpus: 2` container starts a worker per host core and they
# fight over two cores' worth of runtime. ANGIE_WORKER_PROCESSES:
#
#   auto    (default) — leave it to Angie: one worker per host CPU
#   cgroup            — derive it from this container's own CPU limit
#   <n>               — literally that many
#
# The value lands in a main-level include that the shipped angie.conf
# picks up. Mount your own angie.conf and this does nothing — you own the
# directive at that point.
WORKER_CONF=/etc/angie/main.d/worker_processes.conf

# CPUs this container may actually use: its cgroup CPU quota, capped by the
# affinity mask (`--cpuset-cpus`, which nproc honors and `auto` doesn't).
cgroup_cpus() {
  quota='' period=''
  if [ -r /sys/fs/cgroup/cpu.max ]; then                  # cgroup v2
    read -r quota period < /sys/fs/cgroup/cpu.max || true
  elif [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then   # cgroup v1
    quota="$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us 2>/dev/null || echo)"
    period="$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us 2>/dev/null || echo)"
  fi

  online="$(nproc 2>/dev/null || echo 1)"

  # "max", "-1" and anything non-numeric all mean unlimited.
  case "$quota"  in ''|*[!0-9]*) printf '%s' "$online"; return ;; esac
  case "$period" in ''|0|*[!0-9]*) printf '%s' "$online"; return ;; esac

  cpus=$(( (quota + period / 2) / period ))   # round to nearest
  [ "$cpus" -ge 1 ] || cpus=1
  [ "$cpus" -le "$online" ] || cpus="$online"
  printf '%s' "$cpus"
}

worker_processes_value() {
  requested="${ANGIE_WORKER_PROCESSES:-auto}"
  case "$requested" in
    auto)        printf 'auto' ;;
    cgroup)      cgroup_cpus ;;
    0|''|*[!0-9]*)
      warn "ANGIE_WORKER_PROCESSES='$requested' is not a positive number, 'auto' or 'cgroup'; using auto"
      printf 'auto' ;;
    *)           printf '%s' "$requested" ;;
  esac
}

# Rewritten on every start, but only when it actually changes — an
# unconditional write would look like a config change to the watchdog.
desired="worker_processes  $(worker_processes_value);"
if [ "$(cat "$WORKER_CONF" 2>/dev/null || echo)" != "$desired" ]; then
  if ( printf '%s\n' "$desired" > "$WORKER_CONF" ) 2>/dev/null; then
    warn "$desired"
  else
    warn "could not write $WORKER_CONF (read-only /etc/angie?);" \
         "ANGIE_WORKER_PROCESSES is being ignored — in effect:" \
         "$(cat "$WORKER_CONF" 2>/dev/null || echo 'nothing, Angie will use its own default')"
  fi
fi

# ── Docker socket → group alignment ─────────────────────────────
# Only runs when the socket is actually mounted. Skipped silently
# otherwise so the image works fine for plain reverse-proxy duty
# without docker_endpoint service discovery.
if [ -e "$SOCKET" ]; then
  if [ "$(id -u)" != 0 ]; then
    warn "not running as root; leaving the groups of $SOCKET alone (the process keeps what group_add gave it)"
  elif ! id "$USER_NAME" >/dev/null 2>&1; then
    warn "user '$USER_NAME' not found; skipping socket group alignment"
  else
    SOCK_GID="$(stat -c %g "$SOCKET" 2>/dev/null || echo '')"

    # Guard: must be a positive integer. Root-owned sockets (GID 0) are a
    # misconfiguration — we'd be granting the worker root group, which
    # defeats the privilege separation, so refuse to touch /etc/group.
    case "$SOCK_GID" in
      ''|*[!0-9]*) warn "could not read GID of $SOCKET; skipping" ;;
      0)           warn "$SOCKET is owned by GID 0; refusing to add '$USER_NAME' to root group" ;;
      *)
        if [ "$VALID_GROUP" != 1 ]; then
          warn "DOCKER_GROUP_NAME='$TARGET_GROUP' is not a valid group name; skipping"
        else
          # No getent in this image: /etc/group is the whole account database.
          EXISTING_GROUP="$(awk -F: -v gid="$SOCK_GID" '$3==gid{print $1; exit}' /etc/group)"
          if [ -n "$EXISTING_GROUP" ]; then
            # GID already mapped to a known group — just join it.
            addgroup "$USER_NAME" "$EXISTING_GROUP" 2>/dev/null || true
          else
            # GID is unknown. Reuse TARGET_GROUP's name (renumber if needed)
            # or create it fresh at SOCK_GID, then add USER_NAME to it.
            # busybox has no groupmod: renumbering is delete + create, and the
            # join below restores the only member there is.
            CURRENT_GID="$(awk -F: -v g="$TARGET_GROUP" '$1==g{print $3; exit}' /etc/group)"
            if [ -n "$CURRENT_GID" ] && ! delgroup "$TARGET_GROUP" >/dev/null 2>&1; then
              warn "failed to renumber group '$TARGET_GROUP' to GID $SOCK_GID"
            # busybox addgroup stops at GID 256000; Linux (and groupadd) go to 4294967294, so
            # only a GID above that range is appended to /etc/group by hand.
            elif [ "$SOCK_GID" -gt 256000 ]; then
              printf '%s:x:%s:\n' "$TARGET_GROUP" "$SOCK_GID" >> /etc/group \
                || warn "failed to create group '$TARGET_GROUP' with GID $SOCK_GID"
            elif ! addgroup -g "$SOCK_GID" "$TARGET_GROUP" >/dev/null 2>&1; then
              warn "failed to create group '$TARGET_GROUP' with GID $SOCK_GID"
            fi
            addgroup "$USER_NAME" "$TARGET_GROUP" 2>/dev/null || true
          fi
        fi
        ;;
    esac
  fi
fi

# ── Background watchdogs ────────────────────────────────────────
# Both are opt-in and both are skipped unless we are actually starting the
# server — `angie -t`, `angie -v`, `angie -s reload` must stay one-shot.
is_server_start() {
  case " $* " in
    *" -t "*|*" -T "*|*" -v "*|*" -V "*|*" -s "*) return 1 ;;
  esac
  return 0
}

# With ANGIE_DROP_MASTER the master belongs to $USER_NAME while the watchdogs stay root, and a root
# process without CAP_KILL (--cap-drop ALL) cannot signal another user's process. Whatever touches
# the master therefore runs as that user; setpriv needs only the SETUID and SETGID that the
# hand-off at the bottom needs anyway. With `user: "100:101"` the watchdogs are that user already.
as_master() {
  if [ "${ANGIE_DROP_MASTER:-}" = "true" ] && [ "$USER_NAME" != "root" ] && [ "$(id -u)" = 0 ]; then
    setpriv --reuid "$USER_NAME" --regid "$USER_NAME" --init-groups -- "$@"
  else
    "$@"
  fi
}

# Stop the container when the Docker socket stops answering, so the restart
# policy re-binds a fresh socket inode. A dead socket is silent otherwise:
# discovery keeps failing every poll while the already-populated upstreams
# serve traffic, and the outage only lands at the next reload.
socket_watchdog() {
  interval="${ANGIE_SOCKET_WATCH_INTERVAL:-15}"
  threshold="${ANGIE_SOCKET_WATCH_RETRIES:-8}"
  failures=0
  seen=0

  [ ! -e "$SOCKET" ] || seen=1

  while sleep "$interval"; do
    # A socket that was never mounted is plain reverse-proxy duty; one that vanished is dead.
    [ ! -e "$SOCKET" ] || seen=1
    [ "$seen" = 1 ] || continue

    # A slow daemon is busy, not gone: stopping would take a working site down.
    if [ "$(socket_state)" != dead ]; then
      failures=0
      continue
    fi

    failures=$((failures + 1))
    warn "docker socket unreachable ($failures/$threshold): $SOCKET"
    [ "$failures" -ge "$threshold" ] || continue

    warn "service discovery is dead — stopping so the restart policy re-binds the socket"
    as_master sh -c 'kill -QUIT "$(cat /run/angie.pid 2>/dev/null || echo 1)"' 2>/dev/null \
      || as_master sh -c 'kill -QUIT 1'
    return
  done
}

# Fingerprint of every config file, content-based: mtimes survive an rsync -a
# deploy, contents don't.
config_fingerprint() {
  find "$1" -type f -exec md5sum {} + 2>/dev/null | sort | md5sum
}

# The master's children that carry its command name, which leaves out the watchdogs: its workers
# and cache processes.
master_children() {
  comm="$(cat "/proc/$1/comm" 2>/dev/null)" || return 0
  cat /proc/[0-9]*/stat 2>/dev/null |
    awk -v master="$1" -v comm="($comm)" \
      '$2 == comm { pid = $1; sub(/^.*\) /, ""); if ($2 == master) printf "%s ", pid }'
}

# `angie -s reload` only sends a signal: the master can still reject the config (a port in use) and
# keep the old workers. The reload happened once the master has a child it did not have before.
reload_angie() {
  master="$(cat /run/angie.pid 2>/dev/null || true)"
  before=" $(master_children "$master")"
  as_master angie -s reload 2>/dev/null || return 1
  # Nothing to compare with when your angie.conf keeps its pid file elsewhere.
  [ "$before" != " " ] || return 0
  for _ in $(seq 1 10); do
    sleep 1
    for pid in $(master_children "$master"); do
      case "$before" in *" $pid "*) ;; *) return 0 ;; esac
    done
  done
  return 1
}

# Reload on config change, but only after the config parses. A failed parse is
# left running on the old config instead of taking the vhost down — a literal
# hostname in a proxy_pass whose DNS is broken exits the master at parse time
# and turns `restart: unless-stopped` into a crash loop. A change that did not
# load is retried, after 1, 2, 4 ... up to 32 intervals: what broke it (a name
# that did not resolve, a certificate not written yet) may be outside the tree.
config_watchdog() {
  path="${ANGIE_WATCH_CONFIG_PATH:-/etc/angie}"
  interval="${ANGIE_WATCH_CONFIG_INTERVAL:-10}"
  last="$(config_fingerprint "$path")"
  failed='' wait_for=0 backoff=1 held=0 socket_seen=0

  [ ! -S "$SOCKET" ] || socket_seen=1

  while sleep "$interval"; do
    [ ! -S "$SOCKET" ] || socket_seen=1
    current="$(config_fingerprint "$path")"
    if [ "$current" = "$last" ]; then
      failed='' held=0
      continue
    fi

    # A reload while the Docker socket is dead or hung drops the discovered upstreams, and discovery
    # cannot refill them: the running config is worth more than the new one. Said at once, then
    # every 32 checks, so a daemon that stays hung does not go unnoticed.
    state=alive
    [ "$socket_seen" = 0 ] || state="$(socket_state)"
    if [ "$state" != alive ]; then
      [ $((held % 32)) != 0 ] ||
        warn "config changed but the Docker socket is $state — NOT reloading until it answers" \
             "($held checks held so far): $SOCKET"
      held=$((held + 1))
      continue
    fi
    held=0

    if [ "$current" = "$failed" ]; then
      wait_for=$((wait_for - 1))
      [ "$wait_for" -le 0 ] || continue
    else
      backoff=1
    fi

    # No capture into a variable: a $(...) pipe is root-owned 0600, and angie -t as $USER_NAME
    # reopens its log files (symlinks to /dev/std*) by path. The container's own stdout/stderr
    # are handed to that user at start, so the test writes straight to them.
    if ! as_master angie -t; then
      warn "config changed but failed to parse — NOT reloading, will retry (the error is above)"
    elif ! reload_angie; then
      warn "config changed and parses, but the master did not take it — will retry"
    else
      last="$current" failed=''
      warn "config changed — reloaded"
      continue
    fi
    failed="$current" wait_for="$backoff"
    [ "$backoff" -ge 32 ] || backoff=$((backoff * 2))
  done
}

if is_server_start "$@"; then
  if [ "${ANGIE_SOCKET_WATCH:-}" = "true" ]; then
    socket_watchdog &
  fi
  if [ "${ANGIE_WATCH_CONFIG:-}" = "true" ]; then
    config_watchdog &
  fi
fi

# The healthcheck's listener, which angie.conf includes from /run. A master that was killed leaves
# the socket behind and bind() would fail on it, so it is removed on every start; the listener is
# written here, not baked in, so that a container started around this script has none to trip over.
# The file is removed first, not written through: /run may belong to $USER_NAME, and root must not
# follow a link left there. Without CAP_DAC_OVERRIDE only the owner of /run may remove or write
# there, hence as_master.
health_listener() {
  socket=/run/angie-health.sock
  file=/run/angie-health.conf
  if ! { rm -f "$socket" "$file" 2>/dev/null || as_master rm -f "$socket" "$file" 2>/dev/null; }; then
    warn "cannot remove a stale $socket: the healthcheck will not see frozen workers"
    return 0
  fi
  conf="server { listen unix:$socket; access_log off; location / { return 200; } }"
  ( printf '%s\n' "$conf" > "$file" ) 2>/dev/null ||
    as_master sh -c 'printf "%s\n" "$1" > "$2"' sh "$conf" "$file" 2>/dev/null ||
    warn "cannot write $file: the healthcheck will not see frozen workers"
}

# May Angie take ownership of /run? Yes when it is the container's own directory, or a tmpfs or a
# Docker volume with nothing in it; never when it is a bind mount (a host /var/run): a chown there
# changes the host's directory. The host's /run is a tmpfs too, so "nothing in it" means nothing
# but directories, Angie's files and what Docker mounted into it.
run_is_ours() {
  mounted="$(awk '$5 == "/run" { m = $4; for (i = 7; i < NF; i++) if ($i == "-") { m = m " " $(i + 1); break } }
    END { print m }' /proc/self/mountinfo)"
  case "$mounted" in
    '')                               return 0 ;;
    '/ tmpfs' | */volumes/*/_data\ *) ;;
    *)                                return 1 ;;
  esac
  ! find /run -xdev ! -type d ! -name angie.pid ! -name angie.lock ! -name 'angie-health.*' 2>/dev/null |
    while IFS= read -r f; do
      awk -v f="$f" '$5 == f { found = 1 } END { exit !found }' /proc/self/mountinfo || printf '%s\n' "$f"
    done | grep -q .
}

# ── Master process privilege ────────────────────────────────────
# By default the master runs as root and the "user" directive in
# angie.conf handles worker privilege separation — matching the
# stock nginx Docker image.
#
# Set ANGIE_DROP_MASTER=true to run the master as ANGIE_USER instead.
# Ports 80/443 still bind — Docker sets net.ipv4.ip_unprivileged_port_start=0
# inside the container — but every path Angie writes to has to belong to that
# user, and the "user" directive in angie.conf becomes a no-op (it logs a
# warning and is ignored, since a non-root master can't switch users).
if [ "${ANGIE_DROP_MASTER:-}" = "true" ] && [ "$USER_NAME" != "root" ]; then
  # `user:` already made the process non-root: there is nothing to hand over or to drop.
  if [ "$(id -u)" != 0 ]; then
    warn "already running as uid $(id -u); ANGIE_DROP_MASTER has no privilege to drop"
    health_listener
    exec setpriv --inh-caps=-all --no-new-privs -- "$@"
  fi

  # Docker hands the container its stdout/stderr as root-owned 0600 pipes and
  # Angie *reopens* them by path (/var/log/angie/*.log are symlinks to
  # /dev/std*), so a non-root master dies at startup with "Permission denied"
  # before it logs anything useful. Same story for the pid and lock files it
  # creates directly in /run. Hand both to the user we're about to become —
  # while we still have the privilege to do it.
  # No `2>/dev/null` here, on purpose: the redirect would replace chown's own
  # fd 2, so /proc/self/fd/2 would resolve to /dev/null and the chown would
  # "succeed" against the wrong file. /proc/$$/fd/2 doesn't work either — the
  # magic symlinks only resolve to the open file for the process itself.
  for fd in 1 2; do
    chown "$USER_NAME" "/proc/self/fd/$fd" \
      || warn "could not chown fd $fd to '$USER_NAME'; Angie may fail to open its logs"
  done
  if run_is_ours; then
    health_listener
    chown "$USER_NAME" /run 2>/dev/null \
      || warn "could not chown /run to '$USER_NAME'; Angie may fail to write its pid file"
  elif as_master test -w /run; then
    health_listener
  else
    warn "/run is mounted from outside the container (the host's /var/run?): not changing its owner," \
         "and '$USER_NAME' cannot write there, so ANGIE_DROP_MASTER cannot start. Mount the host's" \
         "/var/run at /host/run:ro with FILE_FOR_GROUP=/host/run/docker.sock, or use a tmpfs on /run."
    exit 1
  fi

  # The ACME store ships owned by the user, but a volume or bind mount that
  # was root-owned before keeps that, and then the built-in ACME client can't
  # write its account key or the issued certificates.
  if [ -d /var/lib/angie/acme ]; then
    chown -R "$USER_NAME" /var/lib/angie/acme 2>/dev/null \
      || warn "could not chown /var/lib/angie/acme to '$USER_NAME'; ACME issuance will fail"
  fi

  # setpriv is util-linux's (the busybox applet is removed by harden.sh).
  # --init-groups picks up the docker group we just joined;
  # --inh-caps and --no-new-privs make sure nothing downstream of the master
  # can gain a capability back.
  exec setpriv --reuid "$USER_NAME" --regid "$USER_NAME" --init-groups \
               --inh-caps=-all --no-new-privs -- "$@"
fi

health_listener
exec "$@"
