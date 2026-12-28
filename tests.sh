#!/usr/bin/env bash
# Tests for the Angie base image.
#
#   IMAGE=lotuswebagency/angie:tag ./tests.sh
#
# IMAGE is required: the image is built by CI, or on the build host, never here.
# TESTS=smoke runs the subset that CI repeats for arm64 under QEMU: image contents, module
# loading, a reverse-proxy round trip, forwarded headers, compression, cache purge, TLS and the
# read-only / cap-drop runs. TESTS=full (default) adds the parity floor, docker.sock group alignment
# and the workers' access to a real unix socket, healthcheck variants, rootless mode, the two
# watchdogs and the sample vhosts in examples/ (with docker_endpoint discovery through a filtering
# socket proxy, so it needs /var/run/docker.sock on the Docker host).
set -euo pipefail

IMAGE="${IMAGE:?set IMAGE to the image under test}"
TESTS="${TESTS:-full}"
case "$TESTS" in full|smoke) ;; *) echo "TESTS must be full or smoke, got $TESTS" >&2; exit 2 ;; esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPSTREAM_IMAGE=busybox:1.38
PROXY_IMAGE=ghcr.io/wollomatic/socket-proxy:1.14.0@sha256:b9e5b7e320287ea329229c9cbe9c2f78492befe408c4510c6c76cd897696fa88
NETWORK="lwa-angie-test-net-$$"
UPSTREAM="lwa-angie-test-upstream-$$"
FIXTURE="lwa-angie-test-fixture-$$"
CONTAINER="lwa-angie-test-$$"
SOCKSRV="lwa-angie-test-socksrv-$$"
SOCKVOL="lwa-angie-test-sock-$$"
RUNHOLD="lwa-angie-test-runhold-$$"
RUNVOL="lwa-angie-test-run-$$"
EMPTYVOL="lwa-angie-test-empty-$$"
SOCKPROXY="lwa-angie-test-sockproxy-$$"
BACKEND="lwa-angie-test-backend-$$"
APP="lwaapp$$"
LABELS=(--label claude.adhoc=1)

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail + 1)); }
info() { printf '\n\033[1m%s\033[0m\n' "$1"; }

tmp="$(mktemp -d)"
cleanup() {
  docker rm -fv "$CONTAINER" "$SOCKSRV" "$UPSTREAM" "$RUNHOLD" "$SOCKPROXY" "$BACKEND" >/dev/null 2>&1 || true
  docker volume rm "$SOCKVOL" "$RUNVOL" "$EMPTYVOL" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  docker rmi -f "$FIXTURE" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
echo "Testing image: $IMAGE ($TESTS)"

check_eq() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
check_match() { # name pattern actual
  if grep -Eqi -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (expected to match '$2', got '$3')"; fi
}
# run <args...>: a throwaway container of the image under test, no network.
run() { docker run --rm --init "${LABELS[@]}" --network none "$@"; }

# ── Static image checks (no container needed) ───────────────────
info "Image contents"
version_label="$(docker inspect -f '{{index .Config.Labels "com.lotuswebagency.angie.version"}}' "$IMAGE")"
check_match "angie -v reports the version in the label" "^Angie version: Angie/${version_label//./\\.}\$" \
  "$(run "$IMAGE" angie -v 2>&1)"
check_match "Angie 1.12 or newer" '^Angie version: Angie/1\.(1[2-9]|[2-9][0-9])\.' "$(run "$IMAGE" angie -v 2>&1)"
check_match "base is Wolfi" '^ID=wolfi$' "$(run "$IMAGE" cat /etc/os-release)"
check_eq "config parses" 0 "$(run "$IMAGE" angie -t >/dev/null 2>&1; echo $?)"
check_match "shipped angie.conf is the latency-tuned one, not the stock default" 'accept_mutex +off' \
  "$(run "$IMAGE" cat /etc/angie/angie.conf)"
check_eq "brotli + cache-purge + zstd modules present" 5 \
  "$(run "$IMAGE" sh -c 'ls /usr/lib/angie/modules | grep -Ec "brotli|zstd|cache_purge"')"
check_eq "no *-debug.so modules shipped" 0 \
  "$(run "$IMAGE" sh -c 'find /usr/lib/angie/modules -name "*-debug.so" | wc -l')"
check_eq "no /usr/sbin/angie-debug binary shipped" "" \
  "$(run "$IMAGE" sh -c '[ -e /usr/sbin/angie-debug ] && echo present')"
check_eq "/usr/sbin/angie resolves to the binary" /usr/bin/angie \
  "$(run "$IMAGE" sh -c 'readlink -f /usr/sbin/angie')"
check_eq "/etc/angie/modules points at the modules directory" /usr/lib/angie/modules \
  "$(run "$IMAGE" readlink /etc/angie/modules)"
check_eq "angie user is 100:101, as the official image" "100:101" \
  "$(run "$IMAGE" sh -c 'echo "$(id -u angie):$(id -g angie)"')"
check_eq "angie user has no login shell" "/sbin/nologin" \
  "$(run "$IMAGE" sh -c "grep '^angie:' /etc/passwd | cut -d: -f7")"
check_eq "/etc/group is 644 and root-owned (the entrypoint edits it)" "644 root:root" \
  "$(run "$IMAGE" stat -c '%a %U:%G' /etc/group)"
check_eq "no setuid/setgid binaries anywhere in the image" "" \
  "$(run "$IMAGE" find / -xdev -type f -perm /6000 2>/dev/null)"
check_eq "upstream license notices ship with the binaries" "angie brotli cache-purge lotuswebagency-angie zstd" \
  "$(run "$IMAGE" sh -c 'for d in /usr/share/licenses/*/; do [ -n "$(ls "$d")" ] && basename "$d"; done' | grep -E '^(angie|brotli|cache-purge|zstd|lotuswebagency-angie)$' | sort | tr '\n' ' ' | sed 's/ $//')"
check_match "Angie's own license is the upstream one, not the image's MIT" 'Igor Sysoev|Web Server LLC|Angie' \
  "$(run "$IMAGE" sh -c 'cat /usr/share/licenses/angie/LICENSE*')"
check_match "default vhost drops unknown hosts instead of serving a welcome page" 'return +444' \
  "$(run "$IMAGE" cat /etc/angie/http.d/default.conf)"
check_match "image declares a HEALTHCHECK" 'angie-healthcheck' \
  "$(docker inspect -f '{{.Config.Healthcheck.Test}}' "$IMAGE")"
check_eq "ports 80/tcp, 443/tcp and 443/udp are exposed" "443/tcp 443/udp 80/tcp" \
  "$(docker inspect -f '{{range $p, $_ := .Config.ExposedPorts}}{{$p}} {{end}}' "$IMAGE" | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/^ //; s/ $//')"
check_eq "kit-ref label is a commit id" 1 \
  "$(docker inspect -f '{{index .Config.Labels "com.lotuswebagency.kit-ref"}}' "$IMAGE" | grep -Ec '^[0-9a-f]{40}$')"
if [ -f "$HERE/kit/KIT_REF" ]; then
  check_eq "kit-ref label matches kit/KIT_REF" "$(cat "$HERE/kit/KIT_REF")" \
    "$(docker inspect -f '{{index .Config.Labels "com.lotuswebagency.kit-ref"}}' "$IMAGE")"
fi

if [ "$TESTS" = full ]; then
  info "Parity floor (angie -V of dementev/angie, the Debian build)"
  vout="$(run "$IMAGE" angie -V 2>&1)"
  # Every configure argument the Debian package reported, minus build-tree paths and the
  # --sbin-path (Wolfi merges /usr/sbin into /usr/bin).
  floor=(--prefix=/etc/angie --conf-path=/etc/angie/angie.conf
    --error-log-path=/var/log/angie/error.log --http-log-path=/var/log/angie/access.log
    --lock-path=/run/angie.lock --modules-path=/usr/lib/angie/modules --pid-path=/run/angie.pid
    --http-acme-client-path=/var/lib/angie/acme
    --http-client-body-temp-path=/var/cache/angie/client_temp
    --http-fastcgi-temp-path=/var/cache/angie/fastcgi_temp
    --http-proxy-temp-path=/var/cache/angie/proxy_temp
    --http-scgi-temp-path=/var/cache/angie/scgi_temp
    --http-uwsgi-temp-path=/var/cache/angie/uwsgi_temp
    --user=angie --group=angie --with-file-aio --with-threads
    --with-http_acme_module --with-http_addition_module --with-http_auth_request_module
    --with-http_dav_module --with-http_flv_module --with-http_gunzip_module
    --with-http_gzip_static_module --with-http_mp4_module --with-http_random_index_module
    --with-http_realip_module --with-http_secure_link_module --with-http_slice_module
    --with-http_ssl_module --with-http_stub_status_module --with-http_sub_module
    --with-http_v2_module --with-http_v3_module --with-mail --with-mail_ssl_module
    --with-stream --with-stream_acme_module --with-stream_mqtt_preread_module
    --with-stream_rdp_preread_module --with-stream_realip_module --with-stream_ssl_module
    --with-stream_ssl_preread_module)
  missing=""
  for arg in "${floor[@]}"; do
    grep -qF -- " $arg " <<<" $vout " || missing="$missing $arg"
  done
  check_eq "every configure argument of the Debian build is present" "" "${missing# }"
  check_match "built with PCRE JIT (angie.conf turns pcre_jit on)" '--with-pcre-jit' "$vout"
  check_match "built with OpenSSL 4" 'built with OpenSSL 4\.' "$vout"
fi

# ── Dynamic modules ─────────────────────────────────────────────
# Users load them with the same relative load_module lines the Debian packages used.
info "Dynamic modules"
for so in ngx_http_brotli_filter_module ngx_http_brotli_static_module ngx_http_zstd_filter_module \
          ngx_http_zstd_static_module ngx_http_cache_purge_module; do
  check_eq "load_module modules/$so.so" 0 \
    "$(run "$IMAGE" sh -c "printf 'load_module modules/$so.so;\nevents {}\n' > /tmp/m.conf && angie -t -c /tmp/m.conf" >/dev/null 2>&1; echo $?)"
done
check_eq "load_module with the absolute path" 0 \
  "$(run "$IMAGE" sh -c "printf 'load_module /usr/lib/angie/modules/ngx_http_zstd_filter_module.so;\nevents {}\n' > /tmp/m.conf && angie -t -c /tmp/m.conf" >/dev/null 2>&1; echo $?)"

# ── Fixture: load the bundled modules + a vhost proxying to a real upstream ──
# The modules ship but nothing loads them by default — a consumer opts in via load_module in
# main.d, same as this fixture does. Loading them and exercising brotli/zstd/cache-purge against
# real traffic is the only way to prove they work, not just that the .so exist.
mkdir -p "$tmp/main.d" "$tmp/http.d" "$tmp/www"
cat > "$tmp/main.d/modules.conf" <<'CONF'
load_module modules/ngx_http_brotli_filter_module.so;
load_module modules/ngx_http_brotli_static_module.so;
load_module modules/ngx_http_zstd_filter_module.so;
load_module modules/ngx_http_zstd_static_module.so;
load_module modules/ngx_http_cache_purge_module.so;
CONF
cat > "$tmp/http.d/fixture.conf" <<CONF
# Docker's embedded DNS (127.0.0.11) resolves \$backend at request time via
# this resolver — a literal proxy_pass hostname is instead resolved once at
# config-parse/startup time and takes the whole vhost down if that lookup
# ever fails, so the fixture uses the same variable+resolver pattern the
# image's own docker_endpoint use case requires.
resolver 127.0.0.11 valid=5s;

proxy_cache_path /var/cache/angie/test_cache levels=1:2 keys_zone=testcache:10m max_size=10m;
proxy_cache_key \$scheme\$host\$request_uri;

brotli on;
brotli_types text/plain application/octet-stream;
brotli_min_length 20;

zstd on;
zstd_types text/plain application/octet-stream;
zstd_min_length 20;

server {
    listen 80;
    server_name _;

    location / {
        set \$backend "http://$UPSTREAM:8000";
        proxy_pass \$backend;
        proxy_cache testcache;
        proxy_cache_valid 200 10m;
        add_header X-Cache-Status \$upstream_cache_status always;
    }

    location ~ ^/purge(/.*)\$ {
        proxy_cache_purge testcache \$scheme\$host\$1;
    }

    # Pre-compressed siblings, served by the *_static modules.
    location /static/ {
        alias /srv/static/;
        types { application/javascript js; }
        brotli_static on;
        zstd_static on;
    }

    location = /ping { return 200 "pong\n"; }

    # Forwarded headers, as an upstream sees them (the echo server below).
    location = /xff { proxy_pass http://127.0.0.1:8081; }
    location = /xff-own-headers {
        proxy_set_header X-Extra 1;
        include snippets/proxy-headers.conf;
        proxy_pass http://127.0.0.1:8081;
    }
    location = /xff-behind-lb {
        set_real_ip_from 0.0.0.0/0;
        real_ip_header X-Forwarded-For;
        proxy_pass http://127.0.0.1:8081;
    }

    # mime.types as shipped, no override.
    location /types/ { alias /srv/static/; }

    # A worker reaching a unix socket: the stand-in for docker_endpoint discovery.
    location = /viasock { proxy_pass http://unix:/var/run/dock/docker.sock:/ping; }
}

server {
    listen 8081;
    location / { return 200 "xff=\$http_x_forwarded_for conn=\$http_connection real=\$http_x_real_ip proto=\$http_x_forwarded_proto fhost=\$http_x_forwarded_host fport=\$http_x_forwarded_port fwd=\$http_forwarded\n"; }
}

# TLS with the shipped ssl_* settings (ciphers, curves, session cache), HTTP/2 on top.
server {
    listen 443 ssl;
    http2 on;
    server_name _;
    ssl_certificate     /etc/angie/certs/cert.pem;
    ssl_certificate_key /etc/angie/certs/key.pem;

    location = /ping { return 200 "pong\n"; }
}
CONF
# The .br / .zst siblings are made in a throwaway Wolfi stage (the family digest), so the image
# under test keeps its package set; the stage is arch-independent, so it runs natively on the
# build platform and the fixture build needs no emulation for arm64.
cat > "$tmp/Dockerfile" <<DOCKERFILE
FROM --platform=\$BUILDPLATFORM $(cat "$HERE/kit/wolfi-base.digest") AS compress
RUN apk add --no-cache brotli zstd openssl
RUN mkdir /static && head -c 2048 /dev/zero | tr '\0' 'b' > /static/app.js \
    && brotli -k -f /static/app.js && zstd -q -k -f /static/app.js \
    && : > /static/app.mjs && : > /static/app.apk
RUN mkdir /certs && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -subj /CN=localhost -keyout /certs/key.pem -out /certs/cert.pem \
    && chmod 644 /certs/key.pem

FROM $IMAGE
RUN rm -f /etc/angie/http.d/default.conf
COPY --from=compress /static /srv/static
COPY --from=compress /certs /etc/angie/certs
COPY main.d/modules.conf /etc/angie/main.d/modules.conf
COPY http.d/fixture.conf /etc/angie/http.d/fixture.conf
RUN angie -t
DOCKERFILE

info "Building fixture"
docker build -q -t "$FIXTURE" "$tmp" >/dev/null

# ── Upstream: a real second container to reverse-proxy to ───────
# 1 KiB of compressible text so brotli/zstd have something worth compressing, and a separate
# file for the cache-purge sequence so it starts out uncached.
printf 'upstream ok\n' > "$tmp/www/index.html"
head -c 1024 /dev/zero | tr '\0' 'a' > "$tmp/www/big.txt"
printf 'purge me\n' > "$tmp/www/cache.txt"

docker network create "${LABELS[@]}" "$NETWORK" >/dev/null
docker run -d --name "$UPSTREAM" "${LABELS[@]}" --network "$NETWORK" \
  -v "$tmp/www:/www:ro" "$UPSTREAM_IMAGE" httpd -f -p 8000 -h /www >/dev/null

# ── Run ─────────────────────────────────────────────────────────
wait_healthy() {
  for _ in $(seq 1 90); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null)" = healthy ] && break
    sleep 1
  done
}
# Ephemeral host port: a fixed one collides with whatever else the machine (or a parallel CI job)
# happens to be running. The probe interval is shortened so a start does not wait out the image's 30s.
start() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" "${LABELS[@]}" --network "$NETWORK" \
    --health-interval 2s --health-timeout 5s --health-start-period 1s "$@" \
    -p 127.0.0.1::80 -p 127.0.0.1::443 "$FIXTURE" >/dev/null
  base="http://$(docker port "$CONTAINER" 80/tcp | head -1)"
  tls="https://$(docker port "$CONTAINER" 443/tcp | head -1)"
  wait_healthy
}
health() { docker inspect -f '{{.State.Health.Status}}' "$CONTAINER"; }
# Under QEMU user emulation (the arm64 smoke run) the kernel reports every process as the emulator
# binary, so the process-title checks cannot work, and io_setup (file AIO) is not implemented.
# The image's own architecture is compared with the Docker host's.
case "$(docker info -f '{{.Architecture}}')/$(docker inspect -f '{{.Architecture}}' "$IMAGE")" in
  x86_64/amd64|aarch64/arm64) EMULATED=0 ;;
  *) EMULATED=1 ;;
esac
native() { [ "$EMULATED" = 0 ]; }
ALERT_IGNORE='^$'
[ "$EMULATED" = 0 ] || ALERT_IGNORE='io_setup\(\) failed'
alerts() { docker logs "$CONTAINER" 2>&1 | grep -E '\[(alert|emerg|crit)\]' | grep -Evc "$ALERT_IGNORE" || true; }
# proc_users <pattern>: sorted unique users of the processes whose command line matches.
proc_users() {
  docker exec "$CONTAINER" sh -c "ps -o user,args | grep '$1' | grep -v grep" | awk '{print $1}' | sort -u | tr '\n' ' '
}
capeff() { docker exec "$CONTAINER" sh -c 'grep CapEff /proc/1/status' | awk '{print $2}'; }
wait_log() { # pattern [seconds] -> the last log lines once they match (or after 12s)
  local logs=""
  for _ in $(seq 1 "${2:-12}"); do
    logs="$(docker logs "$CONTAINER" 2>&1 | tail -40)"
    grep -q -- "$1" <<<"$logs" && break
    sleep 1
  done
  printf '%s' "$logs"
}

get() { local url="$1"; shift; curl -sS -i --max-time 10 "$@" "$url"; }
status() { curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }
header() { get "$1" "${@:3}" | tr -d '\r' | awk -v h="$2" 'BEGIN{IGNORECASE=1} $0 ~ "^"h":" {sub("^[^:]*: *",""); print}'; }

info "Catch-all vhost"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
docker run -d --name "$CONTAINER" "${LABELS[@]}" -p 127.0.0.1::80 "$IMAGE" >/dev/null
plain="http://$(docker port "$CONTAINER" 80/tcp | head -1)"
catch_all_rc() { local rc=0; curl -s -o /dev/null --max-time 5 -H 'Host: scanner.invalid' "$plain" || rc=$?; echo "$rc"; }
# 444 + reset_timedout_connection sends a RST (curl 56); docker-proxy turns it into an empty close (curl 52).
for _ in $(seq 1 60); do case "$(catch_all_rc)" in 52|56) break;; esac; sleep 1; done
check_match "an unmatched Host gets a dropped connection, not a welcome page (curl 52/56)" '^(52|56)$' "$(catch_all_rc)"
docker rm -f "$CONTAINER" >/dev/null

start
info "Container health"
check_eq "healthcheck reports healthy with no docker.sock mounted (plain reverse-proxy duty)" healthy "$(health)"
native && check_match "workers run as angie, not root" '^angie $' "$(proc_users 'angie: worker process')"
native && check_eq "the master runs as root by default" "root " "$(proc_users 'angie: master process')"

info "Reverse-proxy round trip"
check_eq "/big.txt proxies through to the upstream container" 200 "$(status "$base/big.txt")"
check_match "response body is the upstream's, not angie's own" '^a{100,}$' "$(curl -sS --max-time 10 "$base/big.txt")"

info "Forwarded headers"
spoof=(-H 'X-Forwarded-For: 192.0.2.66' -H 'X-Real-IP: 192.0.2.67' -H 'Forwarded: for=192.0.2.68'
  -H 'X-Forwarded-Host: evil.invalid' -H 'X-Forwarded-Port: 1' -H 'X-Forwarded-Proto: https')
for loc in xff xff-own-headers; do
  body="$(curl -sS --max-time 10 "${spoof[@]}" "$base/$loc")"
  check_match "/$loc: the upstream gets one address, the connecting one" '^xff=([0-9a-f.:]+) conn= real=\1 ' "$body"
  check_eq "/$loc: the client's X-Forwarded-For and X-Real-IP are dropped" 0 "$(grep -Ec '192\.0\.2\.6[67]' <<<"$body" || true)"
done
check_match "a plain proxy_pass keeps a load balancer's X-Forwarded-Proto" ' proto=https ' \
  "$(curl -sS --max-time 10 "${spoof[@]}" "$base/xff")"
check_match "the snippet replaces or removes the other forwarded headers" \
  ' proto=http fhost=[0-9.]+ fport=80 fwd=$' "$(curl -sS --max-time 10 "${spoof[@]}" "$base/xff-own-headers")"
check_match "real_ip behind a load balancer passes its client's address on" '^xff=192\.0\.2\.66 ' \
  "$(curl -sS --max-time 10 "${spoof[@]}" "$base/xff-behind-lb")"

info "MIME types"
check_match ".mjs is served as JavaScript" '^application/javascript' "$(header "$base/types/app.mjs" Content-Type)"
check_match ".apk is served as an Android package" '^application/vnd\.android\.package-archive' \
  "$(header "$base/types/app.apk" Content-Type)"

info "Compression"
check_match "brotli compresses a response for Accept-Encoding: br" '^br$' \
  "$(header "$base/big.txt" Content-Encoding -H 'Accept-Encoding: br')"
check_match "zstd compresses a response for Accept-Encoding: zstd" '^zstd$' \
  "$(header "$base/big.txt" Content-Encoding -H 'Accept-Encoding: zstd')"
check_match "brotli sibling served for Accept-Encoding: br" '^br$' \
  "$(header "$base/static/app.js" Content-Encoding -H 'Accept-Encoding: br')"
check_match "zstd sibling served for Accept-Encoding: zstd" '^zstd$' \
  "$(header "$base/static/app.js" Content-Encoding -H 'Accept-Encoding: zstd')"
check_eq "brotli sibling honors a Range request" 206 \
  "$(status "$base/static/app.js" -H 'Accept-Encoding: br' -H 'Range: bytes=0-3')"

info "cache-purge module"
check_match "first request for a fresh URL is a cache MISS" '^MISS$' "$(header "$base/cache.txt" X-Cache-Status)"
check_match "second request is a cache HIT" '^HIT$' "$(header "$base/cache.txt" X-Cache-Status)"
check_eq "PURGE via the module's purge location succeeds" 200 "$(status "$base/purge/cache.txt")"
check_match "request after purge is a cache MISS again" '^MISS$' "$(header "$base/cache.txt" X-Cache-Status)"

info "TLS"
check_eq "TLS 1.3 handshake and HTTP/2 with the shipped settings" "200 2" \
  "$(curl -sSk --max-time 10 --tlsv1.3 --http2 -o /dev/null -w '%{http_code} %{http_version}' "$tls/ping")"
check_eq "TLS 1.2 handshake with an ECDHE-GCM cipher" "200" \
  "$(curl -sSk --max-time 10 --tlsv1.2 --tls-max 1.2 -o /dev/null -w '%{http_code}' "$tls/ping")"
# The client offers only the hybrid group, with the image's own curl (OpenSSL 4).
check_eq "post-quantum key exchange (X25519MLKEM768)" 200 \
  "$(docker run --rm "${LABELS[@]}" --network "$NETWORK" --entrypoint curl "$IMAGE" \
     -sSk --max-time 20 --curves X25519MLKEM768 -o /dev/null -w '%{http_code}' "https://$CONTAINER/ping" 2>/dev/null)"

info "Access log"
check_match "access log reached stdout" 'GET /' "$(wait_log 'GET /')"

# ── Read-only root filesystem, all capabilities dropped ─────────
# The root master needs CHOWN (it hands the temp and cache directories to the worker user) plus
# SETUID and SETGID (workers switch to angie); nothing else. Writable paths are tmpfs: /run (pid,
# lock) and /var/cache/angie (temp and cache directories). With `--user 100:101` the master is
# non-root from the start and needs no capability at all.
info "Read-only, --cap-drop ALL, --user 100:101"
start --read-only --cap-drop ALL --security-opt no-new-privileges --user 100:101 \
  --tmpfs /run:uid=100,gid=101 --tmpfs /var/cache/angie:uid=100,gid=101
check_eq "healthy" healthy "$(health)"
check_eq "still proxies" 200 "$(status "$base/big.txt")"
native && check_eq "master and workers run as angie" "angie " "$(proc_users 'angie: ')"
check_eq "no effective capabilities" 0000000000000000 "$(capeff)"
check_eq "root filesystem is read-only" 1 \
  "$(docker exec "$CONTAINER" sh -c 'touch /etc/angie/x 2>/dev/null && echo 0 || echo 1')"
check_match "access log reached stdout" 'GET /' "$(wait_log 'GET /')"
check_eq "no alerts or emergencies in the log" 0 \
  "$(alerts)"

info "Read-only, --cap-drop ALL + CHOWN SETUID SETGID (root master, default user)"
start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID \
  --security-opt no-new-privileges --tmpfs /run --tmpfs /var/cache/angie
check_eq "healthy" healthy "$(health)"
check_eq "still proxies" 200 "$(status "$base/big.txt")"
native && check_match "workers run as angie" '^angie $' "$(proc_users 'angie: worker process')"
check_eq "only CHOWN, SETGID and SETUID are effective" 00000000000000c1 "$(capeff)"
check_eq "no alerts or emergencies in the log" 0 \
  "$(alerts)"

info "Read-only, ANGIE_DROP_MASTER=true (CHOWN SETUID SETGID)"
start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID \
  --security-opt no-new-privileges --tmpfs /run --tmpfs /var/cache/angie:uid=100,gid=101 --tmpfs /var/lib/angie/acme \
  -e ANGIE_DROP_MASTER=true
check_eq "healthy" healthy "$(health)"
check_eq "still proxies" 200 "$(status "$base/big.txt")"
native && check_eq "master and workers run as angie" "angie " "$(proc_users 'angie: ')"
check_eq "no effective capabilities after the hand-off" 0000000000000000 "$(capeff)"
check_match "access log reached stdout" 'GET /' "$(wait_log 'GET /')"

if [ "$TESTS" = full ]; then
  info "ANGIE_WORKER_PROCESSES"
  start -e ANGIE_WORKER_PROCESSES=2
  check_eq "ANGIE_WORKER_PROCESSES=2 spawns exactly 2 workers" 2 \
    "$(docker exec "$CONTAINER" sh -c "ps -o args | grep -c '[a]ngie: worker process'")"
  worker_rss="$(docker exec "$CONTAINER" sh -c \
    "for p in \$(ps -o pid,args | awk '/angie: worker process/ && !/awk/ {print \$1}'); do awk '/VmRSS/ {print \$2}' /proc/\$p/status; done" \
    | sort -n | tail -1)"
  native && check_eq "an idle worker stays under 20 MB (worker_connections)" yes \
    "$([ "${worker_rss:-999999}" -lt 20000 ] && echo yes || echo "no: ${worker_rss} kB")"

  # ── Docker socket group alignment ───────────────────────────────
  # A plain file standing in for /var/run/docker.sock, owned by an arbitrary GID: the entrypoint
  # only stats it for a GID and never speaks Docker's API itself (that's the healthcheck's job),
  # so this exercises the join/create/renumber logic deterministically.
  # ANGIE_SOCKET_CHECK=false: a plain file isn't a listening socket, so the healthcheck's own probe
  # of it would fail — irrelevant for the entrypoint cases; the probe gets its own check below.
  info "Docker socket group alignment (fake socket file)"
  set_gid() { docker run --rm "${LABELS[@]}" --network none -v "$tmp:/data" "$UPSTREAM_IMAGE" chown "0:$1" /data/fake.sock; }
  : > "$tmp/fake.sock"

  SOCK_GID=59872
  set_gid "$SOCK_GID"
  start -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_eq "still starts healthy with a socket mounted" healthy "$(health)"
  check_match "docker group is created at the socket's GID" ":$SOCK_GID:(angie)?\$" \
    "$(docker exec "$CONTAINER" grep '^docker:' /etc/group)"
  check_match "angie user joins the new group" "$SOCK_GID\\(docker\\)" "$(docker exec "$CONTAINER" id angie)"
  check_match "the workers carry the group" "$SOCK_GID" \
    "$(docker exec "$CONTAINER" sh -c "grep Groups /proc/\$(ps -o pid,args | awk '/angie: worker process/ && !/awk/ {print \$1; exit}')/status")"

  SOCK_GID=59873
  set_gid "$SOCK_GID"
  docker restart "$CONTAINER" >/dev/null
  wait_healthy
  check_eq "restart with a new socket GID renumbers the group" "docker:x:$SOCK_GID:angie" \
    "$(docker exec "$CONTAINER" grep '^docker:' /etc/group)"
  check_eq "/etc/group is still 644 and root-owned after the edit" "644 root:root" \
    "$(docker exec "$CONTAINER" stat -c '%a %U:%G' /etc/group)"

  # Any system group the base ships, looked up so the case does not depend on Wolfi's /etc/group.
  # shellcheck disable=SC2016 # the awk program is for the container shell-less exec, not for this shell
  read -r SOCK_GID SOCK_GROUP < <(run "$IMAGE" awk -F: '$3 > 0 && $3 < 1000 && $1 != "angie" {print $3, $1; exit}' /etc/group)
  set_gid "$SOCK_GID"
  start -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_match "a GID that already has a group ($SOCK_GROUP) is joined, not recreated" "$SOCK_GID\\($SOCK_GROUP\\)" \
    "$(docker exec "$CONTAINER" id angie)"
  check_eq "no docker group is created then" "" "$(docker exec "$CONTAINER" grep '^docker:' /etc/group || true)"

  SOCK_GID=3000000000
  set_gid "$SOCK_GID"
  start -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_match "a GID above busybox's range is still aligned" "$SOCK_GID\\(docker\\)" \
    "$(docker exec "$CONTAINER" id angie)"

  set_gid 0
  start -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_match "a root-owned socket is refused" 'owned by GID 0' "$(docker logs "$CONTAINER" 2>&1)"
  check_eq "angie does not join the root group" "" \
    "$(docker exec "$CONTAINER" id -Gn angie | tr ' ' '\n' | grep -x root || true)"

  info "Healthcheck"
  start
  check_eq "the HTTP probe passes on a vhost that answers" 0 \
    "$(docker exec -e ANGIE_HEALTHCHECK_URL=http://127.0.0.1/ping "$CONTAINER" /usr/local/bin/angie-healthcheck >/dev/null 2>&1; echo $?)"
  check_eq "the HTTP probe fails on a 404" 1 \
    "$(docker exec -e ANGIE_HEALTHCHECK_URL=http://127.0.0.1/nope.txt "$CONTAINER" /usr/local/bin/angie-healthcheck >/dev/null 2>&1; echo $?)"
  set_gid 59872
  start -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_eq "a mounted socket nobody listens on fails the probe" 1 \
    "$(docker exec -e ANGIE_SOCKET_CHECK=true "$CONTAINER" /usr/local/bin/angie-healthcheck >/dev/null 2>&1; echo $?)"

  probe_rc() { docker exec "$CONTAINER" /usr/local/bin/angie-healthcheck >/dev/null 2>&1; echo $?; }
  signal_workers() { # signal
    docker exec "$CONTAINER" sh -c "kill -$1 \$(ps -o pid,args | awk '/angie: worker process/ && !/awk/ {print \$1}')"
  }
  start -e ANGIE_WORKER_PROCESSES=2
  signal_workers STOP
  check_eq "frozen workers fail the healthcheck" 1 "$(probe_rc)"
  signal_workers CONT
  check_eq "and it passes again once they run" 0 "$(probe_rc)"
  printf 'events {}\nhttp { server { listen 80; return 200; } }\n' > "$tmp/own.conf"
  start -v "$tmp/own.conf:/etc/angie/angie.conf:ro"
  check_eq "your own angie.conf, without the listener, is healthy" healthy "$(health)"

  # A killed master leaves the listener's socket file behind; the next start has to bind again.
  restart_killed() {
    docker kill "$CONTAINER" >/dev/null
    docker start "$CONTAINER" >/dev/null
    wait_healthy
  }
  start
  restart_killed
  check_eq "a killed container starts again" healthy "$(health)"
  start --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID -e ANGIE_DROP_MASTER=true
  restart_killed
  check_eq "also with ANGIE_DROP_MASTER and --cap-drop ALL" healthy "$(health)"
  # run_killed <docker run args, image included>: started, killed and started again.
  run_killed() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker run -d --name "$CONTAINER" "${LABELS[@]}" --network none --health-interval 2s "$@" >/dev/null
    wait_healthy
    restart_killed
  }
  run_killed "$IMAGE" sh -c 'angie -t && exec angie -g "daemon off;"'
  check_eq "also with a command that checks the config before it starts angie" healthy "$(health)"
  run_killed --entrypoint angie "$IMAGE" -g 'daemon off;'
  check_eq "also when started around the entrypoint" healthy "$(health)"

  # ── A real socket for the workers to reach ────────────────────
  # A second container of the image under test listens on a unix socket in a volume; the fixture's
  # /viasock proxies to it, so a 200 means a worker (not root, not the entrypoint) connected. The
  # volume's directory carries the socket's group, as /var/run does on a Docker host: the group
  # is the only way in.
  info "Docker socket access of the workers (real unix socket)"
  docker volume create "${LABELS[@]}" "$SOCKVOL" >/dev/null
  printf 'server { listen unix:/var/run/dock/docker.sock; location / { return 200 "sock ok\n"; } }\n' > "$tmp/sock.conf"
  docker run -d --name "$SOCKSRV" "${LABELS[@]}" --network none \
    -v "$SOCKVOL:/var/run/dock" -v "$tmp/sock.conf:/etc/angie/http.d/sock.conf:ro" "$IMAGE" >/dev/null
  for _ in $(seq 1 30); do docker exec "$SOCKSRV" test -S /var/run/dock/docker.sock 2>/dev/null && break; sleep 1; done
  sock_dir() { # gid mode
    docker run --rm "${LABELS[@]}" --network none -v "$SOCKVOL:/v" "$UPSTREAM_IMAGE" sh -c "chown 0:$1 /v /v/docker.sock && chmod $2 /v && chmod 660 /v/docker.sock"
  }
  worker_groups() {
    docker exec "$CONTAINER" sh -c "grep Groups /proc/\$(ps -o pid,args | awk '/angie: (worker process|master process)/ && !/awk/ {print \$1; exit}')/status"
  }
  SOCK_ARGS=(-v "$SOCKVOL:/var/run/dock:ro" -e FILE_FOR_GROUP=/var/run/dock/docker.sock)
  SOCK_GID=59880
  sock_dir "$SOCK_GID" 0750

  info "Docker socket access: writable root filesystem, GID alignment by the entrypoint"
  start "${SOCK_ARGS[@]}"
  check_eq "the workers reach the socket through the group the entrypoint created" 200 "$(status "$base/viasock")"

  info "Docker socket access: writable root filesystem, ANGIE_DROP_MASTER"
  start -e ANGIE_DROP_MASTER=true "${SOCK_ARGS[@]}"
  check_eq "the group joined before the hand-off survives setpriv --init-groups" 200 "$(status "$base/viasock")"

  info "Docker socket access: read-only, user 100:101 + group_add (the documented recipe)"
  start --read-only --cap-drop ALL --security-opt no-new-privileges --user 100:101 --group-add "$SOCK_GID" \
    --tmpfs /run:uid=100,gid=101 --tmpfs /var/cache/angie:uid=100,gid=101 "${SOCK_ARGS[@]}"
  check_eq "healthy" healthy "$(health)"
  check_eq "the workers reach the socket" 200 "$(status "$base/viasock")"
  check_match "the process carries the socket's group" "$SOCK_GID" "$(worker_groups)"

  info "Docker socket access: read-only, root master + group_add (does not work)"
  start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --group-add "$SOCK_GID" \
    --security-opt no-new-privileges --tmpfs /run --tmpfs /var/cache/angie "${SOCK_ARGS[@]}"
  check_eq "the workers drop group_add: no access (502)" 502 "$(status "$base/viasock")"

  info "Docker socket access: read-only, ANGIE_DROP_MASTER + group_add (does not work)"
  start --read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --group-add "$SOCK_GID" \
    --security-opt no-new-privileges --tmpfs /run --tmpfs /var/cache/angie:uid=100,gid=101 \
    --tmpfs /var/lib/angie/acme -e ANGIE_DROP_MASTER=true "${SOCK_ARGS[@]}"
  check_eq "setpriv --init-groups drops group_add: no access (502)" 502 "$(status "$base/viasock")"

  # ── Watchdogs ─────────────────────────────────────────────────
  # The hardened recipe the README documents for ANGIE_DROP_MASTER: the watchdogs start as root
  # without CAP_KILL and the master belongs to angie, so they must signal it as angie.
  HARDENED=(--read-only --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID
    --security-opt no-new-privileges --tmpfs /run --tmpfs "/var/cache/angie:uid=100,gid=101"
    --tmpfs /var/lib/angie/acme -e ANGIE_DROP_MASTER=true)

  info "ANGIE_WATCH_CONFIG (read-only, ANGIE_DROP_MASTER, cap-drop ALL)"
  watched_conf() { # body
    printf 'server { listen 80; server_name reload.test; location = /rl { return 200 "%s\n"; } }\n' "$1" > "$tmp/reload.conf"
  }
  served() { curl -sS --max-time 5 -H 'Host: reload.test' "$base/rl" 2>/dev/null || true; }
  wait_served() { # expected [seconds]
    for _ in $(seq 1 "${2:-20}"); do [ "$(served)" = "$1" ] && break; sleep 1; done
    served
  }
  watched_conf v1
  chmod 644 "$tmp/reload.conf"
  start "${HARDENED[@]}" -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  check_eq "the vhost serves its first version" v1 "$(served)"
  watched_conf v2
  check_eq "a config change is reloaded" v2 "$(wait_served v2)"
  check_match "the reload is logged" 'config changed — reloaded' "$(wait_log 'config changed — reloaded')"
  printf 'server { listen 80; server_name reload.test; this_is_not_a_directive; }\n' > "$tmp/reload.conf"
  check_match "a config that does not parse is refused" 'failed to parse — NOT reloading' "$(wait_log 'NOT reloading')"
  check_eq "and the running config keeps serving" v2 "$(served)"
  watched_conf v3
  check_eq "the next good config is reloaded again" v3 "$(wait_served v3)"

  # A change that fails for a reason outside the watched tree is retried, at a growing interval.
  start -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  refusals() { docker logs "$CONTAINER" 2>&1 | grep -c 'NOT reloading' || true; }
  { echo 'include /tmp/external.conf;'
    printf 'server { listen 80; server_name reload.test; location = /rl { return 200 "v4\n"; } }\n'
  } > "$tmp/reload.conf"
  sleep 12
  count="$(refusals)"
  check_eq "a failing change is retried with backoff, not on every check" yes \
    "$([ "$count" -ge 3 ] && [ "$count" -le 6 ] && echo yes || echo "no: $count attempts in 12s")"
  docker exec "$CONTAINER" touch /tmp/external.conf
  check_eq "and loaded once the cause is gone, with no further change to the tree" v4 "$(wait_served v4)"

  info "ANGIE_WATCH_CONFIG with a dead Docker socket"
  restart_socksrv() {
    docker run --rm "${LABELS[@]}" --network none -v "$SOCKVOL:/v" "$UPSTREAM_IMAGE" rm -f /v/docker.sock
    docker restart "$SOCKSRV" >/dev/null
    for _ in $(seq 1 30); do docker exec "$SOCKSRV" test -S /var/run/dock/docker.sock 2>/dev/null && break; sleep 1; done
    sock_dir "$SOCK_GID" 0750
  }
  watched_conf v1
  start -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 "${SOCK_ARGS[@]}" \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  docker kill "$SOCKSRV" >/dev/null
  watched_conf v2
  check_match "a config change waits while the socket is dead" 'Docker socket is dead — NOT reloading' \
    "$(wait_log 'socket is dead')"
  sleep 3
  check_eq "the running config keeps serving" v1 "$(served)"
  check_eq "it is said once, not on every check" 1 "$(refusals)"
  restart_socksrv
  check_eq "and reloaded when the socket answers again" v2 "$(wait_served v2)"

  info "ANGIE_WATCH_CONFIG with a hung Docker daemon"
  watched_conf v1
  start -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 -e ANGIE_SOCKET_TIMEOUT=1 "${SOCK_ARGS[@]}" \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  docker pause "$SOCKSRV" >/dev/null
  watched_conf v2
  check_match "a config change waits while the socket does not answer" 'Docker socket is slow — NOT reloading' \
    "$(wait_log 'socket is slow')"
  sleep 3
  check_eq "the running config keeps serving" v1 "$(served)"
  docker unpause "$SOCKSRV" >/dev/null
  check_eq "and reloaded once the daemon answers" v2 "$(wait_served v2)"

  # The socket is there, but user 100 has no access to it: that says nothing about the daemon.
  info "ANGIE_WATCH_CONFIG without access to the Docker socket"
  sock_dir "$SOCK_GID" 0755
  watched_conf v1
  start --user 100:101 --tmpfs /run:uid=100,gid=101 --tmpfs /var/cache/angie:uid=100,gid=101 \
    -e ANGIE_SOCKET_CHECK=false -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 "${SOCK_ARGS[@]}" \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  watched_conf v2
  check_eq "a config change is still reloaded" v2 "$(wait_served v2)"
  sock_dir "$SOCK_GID" 0750

  # A second angie holds a port: `angie -t` lets that pass, the reload does not.
  info "ANGIE_WATCH_CONFIG with a reload the master rejects"
  watched_conf v1
  start -e ANGIE_WATCH_CONFIG=true -e ANGIE_WATCH_CONFIG_INTERVAL=1 \
    -v "$tmp/reload.conf:/etc/angie/http.d/reload.conf:ro"
  docker exec "$CONTAINER" sh -c "printf 'pid /tmp/holder.pid;\nevents {}\nhttp { server { listen 8099; return 200; } }\n' > /tmp/holder.conf && angie -c /tmp/holder.conf" >/dev/null 2>&1
  { printf 'server { listen 80; server_name reload.test; location = /rl { return 200 "v5\\n"; } }\n'
    echo 'server { listen 8099; }'
  } > "$tmp/reload.conf"
  check_match "a rejected reload is not reported as done" 'did not take it' "$(wait_log 'did not take it' 40)"
  check_eq "and the running config keeps serving" v1 "$(served)"
  check_eq "nothing claims it was reloaded" 0 "$(docker logs "$CONTAINER" 2>&1 | grep -c 'config changed — reloaded' || true)"
  docker exec "$CONTAINER" sh -c 'kill "$(cat /tmp/holder.pid)"'
  check_eq "it is retried and loaded once the port is free" v5 "$(wait_served v5 45)"

  info "ANGIE_SOCKET_WATCH"
  start -e ANGIE_SOCKET_WATCH=true -e ANGIE_SOCKET_WATCH_INTERVAL=1 -e ANGIE_SOCKET_WATCH_RETRIES=2 \
    "${SOCK_ARGS[@]}"
  sleep 6
  check_eq "a live socket keeps the container running" running "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")"
  check_eq "and nothing is reported" 0 "$(docker logs "$CONTAINER" 2>&1 | grep -c 'docker socket unreachable' || true)"
  wait_exit() {
    for _ in $(seq 1 30); do [ "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")" = exited ] && break; sleep 1; done
  }
  start -e ANGIE_SOCKET_WATCH=true -e ANGIE_SOCKET_WATCH_INTERVAL=1 -e ANGIE_SOCKET_WATCH_RETRIES=2 \
    -e ANGIE_SOCKET_TIMEOUT=1 "${SOCK_ARGS[@]}"
  docker pause "$SOCKSRV" >/dev/null
  sleep 9
  check_eq "a socket that is only slow to answer is not dead" running "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")"
  docker unpause "$SOCKSRV" >/dev/null
  docker run --rm "${LABELS[@]}" --network none -v "$SOCKVOL:/v" "$UPSTREAM_IMAGE" rm -f /v/docker.sock
  wait_exit
  check_eq "a socket that disappears is dead" exited "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")"
  restart_socksrv
  start -e ANGIE_SOCKET_WATCH=true -e ANGIE_SOCKET_WATCH_INTERVAL=1 "${SOCK_ARGS[@]}"
  docker kill "$SOCKSRV" >/dev/null
  check_match "the default threshold is 8 failures" 'unreachable \(1/8\)' "$(wait_log 'unreachable (1/8)' | grep -E 'unreachable \(1/' || true)"
  start -e ANGIE_SOCKET_CHECK=false -e ANGIE_SOCKET_WATCH=true -e ANGIE_SOCKET_WATCH_INTERVAL=1 \
    -e ANGIE_SOCKET_WATCH_RETRIES=2 "${SOCK_ARGS[@]}"
  wait_exit
  check_eq "a dead socket stops the container" exited "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")"
  check_eq "gracefully, with exit code 0" 0 "$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER")"
  check_match "and says why" 'service discovery is dead' "$(docker logs "$CONTAINER" 2>&1)"
  # The stale socket file is still there: the same watchdog in the hardened drop-master setup.
  docker rm -f "$CONTAINER" >/dev/null
  docker run -d --name "$CONTAINER" "${LABELS[@]}" --network "$NETWORK" "${HARDENED[@]}" \
    -e ANGIE_SOCKET_CHECK=false -e ANGIE_SOCKET_WATCH=true -e ANGIE_SOCKET_WATCH_INTERVAL=1 \
    -e ANGIE_SOCKET_WATCH_RETRIES=2 "${SOCK_ARGS[@]}" "$FIXTURE" >/dev/null
  wait_exit
  check_eq "the hardened drop-master container is stopped too (the watchdog signals as angie)" exited \
    "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")"
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

  # ── Rootless mode ─────────────────────────────────────────────
  info "ANGIE_DROP_MASTER=true"
  start -e ANGIE_DROP_MASTER=true
  check_eq "container is healthy with a non-root master" healthy "$(health)"
  native && check_eq "master process runs as angie, not root" "angie " "$(proc_users 'angie: master process')"
  check_eq "still serves traffic" 200 "$(status "$base/big.txt")"
  check_match "access log reached stdout as a non-root master" 'GET /' "$(wait_log 'GET /')"
  check_eq "no capabilities are left" 0000000000000000 "$(capeff)"
  check_eq "NoNewPrivs is set" "1" \
    "$(docker exec "$CONTAINER" sh -c "grep NoNewPrivs /proc/1/status" | awk '{print $2}')"

  info "ANGIE_DROP_MASTER=true with user: 100:101"
  start --user 100:101 --cap-drop ALL -e ANGIE_DROP_MASTER=true \
    --tmpfs /run:uid=100,gid=101 --tmpfs /var/cache/angie:uid=100,gid=101
  check_eq "starts: there is nothing left to drop" healthy "$(health)"
  check_eq "NoNewPrivs is still set" "1" \
    "$(docker exec "$CONTAINER" sh -c "grep NoNewPrivs /proc/1/status" | awk '{print $2}')"

  # ── /run from outside the container ───────────────────────────
  # A tmpfs volume another container already wrote to has the shape of the host's /run: a whole
  # tmpfs with files in it. ANGIE_DROP_MASTER must leave its owner alone.
  info "ANGIE_DROP_MASTER and a mounted /run"
  docker volume create "${LABELS[@]}" --opt type=tmpfs --opt device=tmpfs "$RUNVOL" >/dev/null
  docker run -d --name "$RUNHOLD" "${LABELS[@]}" --network none -v "$RUNVOL:/v" "$UPSTREAM_IMAGE" \
    sh -c 'chmod 755 /v && touch /v/docker.pid && exec sleep 600' >/dev/null
  for _ in $(seq 1 30); do docker exec "$RUNHOLD" test -f /v/docker.pid 2>/dev/null && break; sleep 1; done
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" "${LABELS[@]}" --network none -v "$RUNVOL:/run" \
    -e ANGIE_DROP_MASTER=true "$IMAGE" >/dev/null
  for _ in $(seq 1 20); do [ "$(docker inspect -f '{{.State.Status}}' "$CONTAINER")" = exited ] && break; sleep 1; done
  check_eq "a host-like /run stops the start" "exited 1" \
    "$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$CONTAINER")"
  check_match "and says what to mount instead" '/host/run' "$(docker logs "$CONTAINER" 2>&1)"
  check_eq "its owner is untouched" "0:0" "$(docker exec "$RUNHOLD" stat -c '%u:%g' /v)"
  docker exec "$RUNHOLD" chown 100:101 /v
  docker rm -f "$CONTAINER" >/dev/null
  docker run -d --name "$CONTAINER" "${LABELS[@]}" --network none --health-interval 2s -v "$RUNVOL:/run" \
    -e ANGIE_DROP_MASTER=true "$IMAGE" >/dev/null
  wait_healthy
  check_eq "a mounted /run the user can already write is used as it is" healthy "$(health)"
  docker volume create "${LABELS[@]}" "$EMPTYVOL" >/dev/null
  for vol in "$EMPTYVOL:/run" /run; do
    docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true
    docker run -d --name "$CONTAINER" "${LABELS[@]}" --network none --health-interval 2s -v "$vol" \
      -e ANGIE_DROP_MASTER=true "$IMAGE" >/dev/null
    wait_healthy
    check_eq "an empty volume on /run (-v $vol) starts" healthy "$(health)"
  done
  docker rm -fv "$CONTAINER" >/dev/null

  set_gid 59872
  start "${HARDENED[@]}" -e ANGIE_SOCKET_CHECK=false -v "$tmp/fake.sock:/var/run/docker.sock"
  check_eq "a tmpfs /run with the socket file mounted into it still works" healthy "$(health)"

  # ── Sample vhosts ─────────────────────────────────────────────
  # examples/http.d mounted over http.d, as the README shows, with three substitutions: discovery
  # goes through a filtering proxy on the Docker socket, the upstream gets a name only this run's
  # backend claims, and ACME points at a closed port so no test ever calls a real CA.
  info "Sample vhosts (examples/http.d)"
  mkdir -p "$tmp/examples" "$tmp/certs"
  cp "$HERE"/examples/http.d/*.conf "$tmp/examples/"
  sed -i "s|^docker_endpoint .*|docker_endpoint  http://sockproxy:2375;|; s|^upstream app |upstream $APP |; s|zone       app |zone       $APP |; s|http://app;|http://$APP;|" "$tmp/examples/docker.conf"
  sed -i 's|https://acme-v02[^ ]*/directory|https://127.0.0.1:14000/dir|' "$tmp/examples/acme.conf"
  run "$FIXTURE" cat /etc/angie/certs/cert.pem > "$tmp/certs/h3.example.com.crt"
  run "$FIXTURE" cat /etc/angie/certs/key.pem > "$tmp/certs/h3.example.com.key"
  chmod 755 "$tmp" "$tmp/examples" "$tmp/certs"
  chmod 644 "$tmp/examples"/*.conf "$tmp/certs"/*

  # The proxy with the allowlist the README gives.
  docker_gid="$(docker run --rm "${LABELS[@]}" --network none -v /var/run/docker.sock:/s "$UPSTREAM_IMAGE" stat -c %g /s)"
  allow="$(sed -n "s/.*'-allowGET=\(.*\)'.*/\1/p" "$HERE/README.md")"
  docker run -d --name "$SOCKPROXY" "${LABELS[@]}" --network "$NETWORK" --network-alias sockproxy \
    --user "65534:$docker_gid" --read-only --cap-drop ALL --security-opt no-new-privileges \
    -v /var/run/docker.sock:/var/run/docker.sock:ro "$PROXY_IMAGE" \
    -listenip=0.0.0.0 "-allowfrom=$CONTAINER" "-allowGET=$allow" -watchdoginterval=60 -stoponwatchdog >/dev/null
  docker run -d --name "$BACKEND" "${LABELS[@]}" --network "$NETWORK" -v "$tmp/www:/www:ro" \
    -l "angie.http.upstreams.$APP.port=8000" -l "angie.network=$NETWORK" \
    "$UPSTREAM_IMAGE" httpd -f -p 8000 -h /www >/dev/null

  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" "${LABELS[@]}" --network "$NETWORK" --health-interval 2s \
    -v "$tmp/examples:/etc/angie/http.d:ro" -v "$tmp/certs:/etc/angie/certs:ro" \
    -p 127.0.0.1::80 "$IMAGE" >/dev/null
  wait_healthy
  check_eq "the samples load and serve" healthy "$(health)"
  plain="http://$(docker port "$CONTAINER" 80/tcp | head -1)"
  check_match "the catch-all survives the directory mount" '^(52|56)$' "$(catch_all_rc)"
  discovered() { curl -sS --max-time 5 -H 'Host: app.example.com' "$plain/" 2>/dev/null || true; }
  for _ in $(seq 1 30); do [ "$(discovered)" = "upstream ok" ] && break; sleep 1; done
  check_eq "docker_endpoint discovers the labelled container through the socket proxy" "upstream ok" "$(discovered)"
  api() { docker exec "$CONTAINER" curl -s -o /dev/null --max-time 10 -w '%{http_code}' "http://sockproxy:2375$1"; }
  check_eq "the proxy lets a container be inspected" 200 "$(api "/containers/$BACKEND/json")"
  check_eq "but not its files or logs" "403 403 403" \
    "$(api "/containers/$BACKEND/archive?path=/etc/hostname") $(api "/containers/$BACKEND/export") $(api "/containers/$BACKEND/logs?stdout=1")"
  # IPv6 with default.conf in place: every sample vhost listens on [::] too.
  v6() { docker exec "$CONTAINER" curl -sSk --max-time 10 --connect-to "$1:$2:[::1]:$2" "${@:3}" 2>&1 || true; }
  check_eq "a sample vhost answers over IPv6" ok "$(v6 h3.example.com 443 https://h3.example.com/)"
  check_eq "over IPv6 and QUIC too" ok "$(v6 h3.example.com 443 --http3-only https://h3.example.com/)"
  check_eq "and on port 80" "upstream ok" "$(v6 app.example.com 80 http://app.example.com/)"
  check_eq "an unknown name over QUIC is refused" 000 \
    "$(docker run --rm "${LABELS[@]}" --network "$NETWORK" --entrypoint sh "$IMAGE" -c \
       "curl -sk -o /dev/null --max-time 10 --http3-only --connect-to unknown.invalid:443:$CONTAINER:443 -w '%{http_code}' https://unknown.invalid/; true")"
  check_eq "HTTP/3 request over QUIC" "ok 3" \
    "$(docker run --rm "${LABELS[@]}" --network "$NETWORK" --entrypoint sh "$IMAGE" -c \
       "curl -sSk --max-time 10 --http3-only --connect-to h3.example.com:443:$CONTAINER:443 -w '%{http_version}' https://h3.example.com/" \
       | tr '\n' ' ')"
  check_eq "a TLS handshake for an unknown name is refused" 35 \
    "$(docker run --rm "${LABELS[@]}" --network "$NETWORK" --entrypoint sh "$IMAGE" -c \
       "curl -sk -o /dev/null --max-time 10 https://$CONTAINER/; echo \$?")"
  check_eq "no alerts or emergencies in the log" 0 "$(alerts)"
  docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true
fi

# ── Result ──────────────────────────────────────────────────────
printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
