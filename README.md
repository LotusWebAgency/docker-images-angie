# angie

Reusable [Angie](https://angie.software/) base image, designed to live
**in front of** other containers on a docker host as the public-facing
reverse proxy / TLS terminator. TLS, HTTP/2, HTTP/3 (QUIC) and
public-internet exposure all happen here; downstream services sit on a
private docker network behind it.

Published as [`lotuswebagency/angie`](https://hub.docker.com/r/lotuswebagency/angie)
for `linux/amd64` and `linux/arm64`. Coming from `dementev/angie`? See
[Migrating from `dementev/angie`](#migrating-from-dementevangie).

`FROM` it in your project's Dockerfile (or use it directly in compose),
drop your vhosts into `/etc/angie/http.d/` and mount your certs.

## Tags

| Tag | Contents |
|---|---|
| `latest` | The newest build. |
| `1.12.8` | The exact Angie version inside the image. |
| `1.12` | The newest patch of that Angie minor. |
| `latest-v3`, `1.12.8-v3`, `1.12-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim a version the image does not run. Lifecycle and pinning:
[SUPPORT.md](SUPPORT.md).

**The `-v3` tags are for newer CPUs only.** On amd64 they need x86-64-v3 (AVX2, BMI1/2,
FMA: Intel Haswell / AMD Excavator and later) and exit with code 127 and a message on an
older CPU instead of dying with `SIGILL` later. On arm64 they target armv9-a with SVE2
(Neoverse N2/V2 and later: Graviton4, Axion, Cobalt 100, Grace), not Graviton2/3, Ampere or
Apple silicon. If you are unsure, use the tags without the suffix.

## What's in the image

- **[Wolfi](https://github.com/wolfi-dev)** base (glibc), pinned by digest, refreshed in release
  passes; the weekly rebuild runs `apk upgrade`. About 42 MB unpacked.
- **Angie**, compiled from the sha256-pinned source tarball with the family build kit
  (`kit/nginx-build.sh`): PIE, full RELRO, stack protector, `_FORTIFY_SOURCE=3`, CET on amd64
  and branch protection on arm64, against OpenSSL 4.0. `angie -V` lists the configure
  arguments: the same set as the Debian package, including ACME, HTTP/3, stream and mail.
- **brotli** ([ngx_brotli](https://github.com/google/ngx_brotli), with a patch for Range requests
  on `.br` siblings), **zstd** ([zstd-nginx-module](https://github.com/tokers/zstd-nginx-module))
  and **cache-purge** ([ngx_cache_purge](https://github.com/nginx-modules/ngx_cache_purge))
  as dynamic modules in `/usr/lib/angie/modules`, under the file names the Debian packages used.
- `ca-certificates-bundle` + `tzdata` (Angie may `proxy_pass` over HTTPS, its ACME client talks
  TLS, and operators expect local-time logs).
- `curl`: the healthcheck's Docker-socket probe (it speaks unix sockets) and its optional HTTP probe.
- `setpriv` (util-linux) for the optional master-process privilege drop.
- User `angie` is 100:101, as in the official `docker.angie.software/angie` image.
- No setuid/setgid bits, busybox network applets removed, and an `angie -t` gate so a typo in the
  baked config fails the build.

Angie's own `angie.conf` is replaced with a latency-tuned one (see below).
The stock `http.d/default.conf` welcome vhost is replaced with a
catch-all on port 80 that closes the connection (`return 444`) instead of
serving a page that names the proxy. Like the stock file it sets no
`default_server`, so it catches unmatched hosts only when it is the default
for port 80: when none of your vhosts sets `default_server` and none sorts
before `default.conf`. It does not listen on 443.

**Mounting a directory over `/etc/angie/http.d` hides it**, and then your first vhost answers
unknown hosts. Keep a catch-all in that directory:
[`examples/http.d/default.conf`](examples/http.d/default.conf) has one with `default_server` for
ports 80 and 443 (`ssl_reject_handshake`, TCP and QUIC).

**Before you copy it:** it listens on `[::]` as well, so give every vhost of yours the matching
`[::]` listeners. A vhost with only `listen 443 ssl` has its IPv6 handshakes refused, and one with
only `listen 80` gets its IPv6 requests dropped.

Probing this image by IP or `localhost` without a
vhost of yours behind it (an `ANGIE_HEALTHCHECK_URL`, a load-balancer check) gets a closed
connection: point the probe at one of your vhosts.

## What it does at startup

The whole reason this image exists: aligning the in-container worker
user with the host's `/var/run/docker.sock` group so Angie's
`docker_endpoint` upstream resolver can talk to the Docker daemon for
service discovery, even when the host's `docker` group GID differs
from the image's default (it usually does).

On every container start the entrypoint:

1. `stat`s `$FILE_FOR_GROUP` (default `/var/run/docker.sock`) for its GID.
2. If a group with that GID already exists in `/etc/group`, joins
   `$ANGIE_USER` to it.
3. Otherwise renumbers `$DOCKER_GROUP_NAME` to that GID or creates it, and joins
   `$ANGIE_USER` to it.
4. Refuses to touch root group (GID 0): joining it would defeat the
   worker's privilege separation.

If the socket isn't mounted, the entrypoint is a no-op: the image
works fine for plain reverse-proxy duty without service discovery.

The alignment edits `/etc/group`, so it needs a writable root filesystem and a root start. Which
setups give the workers access to the socket (all covered by `tests.sh`, against a real unix socket):

| Setup | Workers reach the socket |
|---|---|
| Default (root master, writable root filesystem) | Yes: the entrypoint aligns the group |
| `read_only: true`, `user: "100:101"`, `group_add: ["<host docker GID>"]` | Yes: the master starts as `angie` and the workers inherit its groups |
| `read_only: true`, default root master, `group_add` | No: the workers switch to `angie` and take their groups from `/etc/group`, which `group_add` does not touch |
| `ANGIE_DROP_MASTER=true` with `group_add` | No: `setpriv --init-groups` does the same |
| `ANGIE_DROP_MASTER=true`, writable root filesystem | Yes: the entrypoint joins the group first, and `--init-groups` keeps it |

Without access, discovery fails silently. `ANGIE_SOCKET_WATCH` and the healthcheck probe the socket
as root (in the default and `ANGIE_DROP_MASTER` setups), so they stay green.

By default the master process runs as root and the `user` directive in
`angie.conf` handles worker privilege separation, the stock nginx model.

`ANGIE_DROP_MASTER=true` `setpriv`s the entire master to `$ANGIE_USER`
instead, with `--init-groups` (so the docker group joined above survives),
`--inh-caps=-all` and `--no-new-privs`. Before it does, the entrypoint
hands that user the things Angie reopens by path and would otherwise be
denied: the container's stdout/stderr pipes (Docker creates them root-owned
`0600`, and `/var/log/angie/*.log` are symlinks to `/dev/std*`), `/run` for
the pid and lock files, and the ACME store at `/var/lib/angie/acme`. Ports
80/443 still bind: Docker sets `net.ipv4.ip_unprivileged_port_start=0`
inside the container. The `user` directive in your config becomes a no-op
and logs a warning: a non-root master cannot switch users, so drop it from
`angie.conf` when you use this. With `user: "100:101"` in compose there is nothing left to drop,
and the variable only sets `no_new_privs`.

`/run` is chowned only when it belongs to the container: its own directory, or an empty tmpfs or
Docker volume. A bind mount (a host `/var/run`), or a tmpfs or volume with files in it, keeps its
owner, and if `$ANGIE_USER` cannot write there the container exits with a message. Mount the
host's `/var/run` at `/host/run:ro` instead (see [Docker socket access](#docker-socket-access)).

## Docker socket access

**Access to the Docker socket is root on the host.** Whoever controls the proxy process can start
a privileged container. `:ro` on the mount does not limit the API behind the socket.

Mount the directory, not the socket file. A dockerd restart creates a new socket, and a
single-file mount keeps the old, dead one:

```yaml
    environment:
      FILE_FOR_GROUP: /host/run/docker.sock
    volumes:
      - /var/run:/host/run:ro
```

with `docker_endpoint unix:/host/run/docker.sock;` in your config. The container then sees the rest
of the host's `/var/run` too (read-only, though sockets in it stay connectable to processes that
have the permission). Do not mount it at `/var/run`, which is `/run` in the container.

To give Angie only what discovery reads, put a filtering proxy in front of the socket and mount no
socket into Angie at all:

```yaml
services:
  angie:
    image: lotuswebagency/angie:latest
    depends_on: [socket-proxy]
    networks: [edge, socket]
    # docker_endpoint http://socket-proxy:2375;
  socket-proxy:
    image: ghcr.io/wollomatic/socket-proxy:1.14.0
    restart: always
    user: "65534:999"          # your host's docker GID: stat -c %g /var/run/docker.sock
    command:
      - '-listenip=0.0.0.0'
      - '-allowfrom=angie'     # the service that may connect
      - '-allowGET=(/v1\.[0-9]+)?/(version|events|containers/json|containers/[a-zA-Z0-9_.-]+/json)'
      - '-watchdoginterval=60' # a dockerd restart leaves a dead socket file behind: exit, and
      - '-stoponwatchdog'      # let the restart policy mount the new one
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks: [socket]
networks:
  edge:
  socket:
    internal: true
```

This refuses writes and also container files (`/archive`, `/export`) and logs. Inspecting a
container still returns its environment variables, secrets included, so keep that network to these
two. A proxy that opens the whole `/containers` prefix (such as `docker-socket-proxy` with
`CONTAINERS=1`) blocks writes but lets any container's files, logs and environment be read.

Discovery reads the whole container list into one buffer of `docker_max_object_size` (default 64k).
A busy host exceeds that and nothing is discovered (`Docker sends too large` in the log): raise it,
for example `docker_max_object_size 1m;`.

## Latency tuning

The shipped `/etc/angie/angie.conf` is Angie's stock file with
main- and http-level tuning applied. It holds no vhost (the entrypoint adds only the
healthcheck's unix-socket listener), so your `http.d/*.conf` is still the source of truth — and
mounting your own `angie.conf` replaces all of it.

| Setting | Why |
|---|---|
| `pcre_jit on` | Location/map/rewrite regexes compile once at startup instead of being interpreted per request. |
| `accept_mutex off` | Workers accept the moment the kernel wakes them; no mutex hand-off in the accept path. |
| `worker_shutdown_timeout 30s` | A reload can't leave old workers (and their memory) pinned by one hung upstream. |
| `aio threads` | A cold page cache — including `proxy_cache` hits — blocks a thread, not the whole worker. |
| `access_log … buffer=32k flush=5s` | One `write()` per 32k of log instead of one per request. Logs stay ≤5s behind. |
| `tcp_nopush` + `tcp_nodelay` + `sendfile` | Full frames while the body streams, no Nagle delay on the last one. |
| `open_file_cache` | Serves a static file without a `stat()`/`open()` per request. Negative lookups stay uncached, so a file that appears mid-deploy is visible immediately. |
| `proxy_http_version 1.1` + empty `Connection` | What makes `keepalive N;` in an upstream block actually reuse sockets, so a proxied request skips the TCP (and TLS) handshake. |
| `proxy_connect_timeout 5s` | A dead upstream fails fast instead of holding the client for 60s. |
| `keepalive_requests 1000` | Client connections survive a page's worth of requests. |
| `gzip on`, `comp_level 5` | The knee of the ratio/CPU curve. |
| TLS 1.2 + 1.3 only, AES-GCM first, `ssl_session_cache shared:SSL:10m` | 1-RTT handshakes, resumption for the rest, AES-NI-friendly cipher order. |
| `ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1` | Post-quantum key exchange for clients that offer it, the classic curves for the rest. |
| `worker_connections 8192` | Per worker (a proxied request takes two); the table is allocated at start, about 29 MB at 65536. `worker_rlimit_nofile 65536` leaves room for upstream sockets and cached file descriptors. |
| `ssl_buffer_size 4k` | First byte reaches the client without waiting for a 16k record to fill. Costs a little peak throughput. |

`listen … reuseport` and `http2 on` / `listen 443 quic` are per-server
directives, so they stay yours — put them in your own vhost.

`worker_connections` is 8192; images before that used 65536. To raise it, mount your own
`angie.conf`.

## Client addresses

The shipped `angie.conf` sends upstreams `X-Forwarded-For` and `X-Real-IP` with the connecting
address, replacing whatever the client sent, so a backend that trusts them cannot be spoofed. A location or
server that sets any `proxy_set_header` of its own inherits none of these; include the shipped
snippet there:

```nginx
location / {
    include snippets/proxy-headers.conf;
    proxy_set_header X-Extra 1;
    proxy_pass http://app;
}
```

The snippet sets `Connection ""`, `Host`, `X-Real-IP`, `X-Forwarded-For`, `X-Forwarded-Proto`,
`X-Forwarded-Host` and `X-Forwarded-Port`, and removes `Forwarded`: don't set those again next to
it.

Behind a CDN or load balancer, tell Angie whom to trust, and the header carries the client it
reports:

```nginx
set_real_ip_from  10.0.0.0/8;           # the CDN's or load balancer's ranges
real_ip_header    X-Forwarded-For;
real_ip_recursive on;
```

Without the snippet, a plain `proxy_pass` passes `X-Forwarded-Proto`, `X-Forwarded-Host`,
`X-Forwarded-Port` and `Forwarded` on as the client sent them.

**`X-Forwarded-Proto` behind a load balancer that terminates TLS.** The snippet sets it to the
scheme Angie was reached on, which is `http` there, and the backend may redirect forever. In those
locations write the headers out in place of the include, safe only when nothing but the balancer
can reach Angie:

```nginx
proxy_set_header Connection        "";
proxy_set_header Host              $host;
proxy_set_header X-Real-IP         $remote_addr;
proxy_set_header X-Forwarded-For   $remote_addr;
proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;   # the balancer's
```

Upgrading: a client's `X-Forwarded-For` and `X-Real-IP` are no longer passed through. If your
`http.d` sets either with `proxy_set_header` outside a `server` block, remove it, or upstreams get
two.

### worker_processes

Angie's `auto` counts *host* CPUs and knows nothing about the container's
cgroup quota, so a `cpus: 2` container on a 16-core host starts 16 workers
to fight over two cores' worth of runtime. `ANGIE_WORKER_PROCESSES` picks
the value instead:

| Value | Result |
|---|---|
| `auto` (default) | Angie's own `auto` — one worker per host CPU. Unchanged behavior. |
| `cgroup` | Derived from this container's CPU limit: the cgroup (v2 or v1) quota rounded to the nearest whole CPU, capped by the affinity mask so `--cpuset-cpus` counts too. Unlimited falls back to `nproc`. |
| `<n>` | Literally that many. |

```yaml
services:
  angie:
    image: lotuswebagency/angie:latest
    cpus: 2
    environment:
      ANGIE_WORKER_PROCESSES: cgroup   # -> worker_processes 2;
```

Anything that isn't `auto`, `cgroup` or a positive integer warns and falls
back to `auto`.

The entrypoint writes the directive to
`/etc/angie/main.d/worker_processes.conf` on every start (only when the
value actually changes, so the config watchdog doesn't see it as a deploy),
and the shipped `angie.conf` pulls it in with
`include /etc/angie/main.d/*.conf;`. Two consequences:

- **Mount your own `angie.conf` and the variable does nothing** — you own
  the directive at that point.
- `main.d/` is a general main-level drop-in dir, which is where the
  `load_module` lines for the bundled modules can live now instead of
  forcing you to replace `angie.conf` wholesale.

If `/etc/angie` is mounted read-only the write fails, the entrypoint says
so loudly, and the baked `worker_processes auto;` stays in effect.

## Hardening

- Angie, the three modules and the Wolfi base are pinned in the `Dockerfile`: the source
  tarballs by sha256, the base by digest. The Angie tarball's signature was checked against
  the signing key published at [angie.software](https://angie.software/keys/angie-signing.gpg).
- Compiled with the family kit's flags; `kit/elf-audit.sh` fails the build on a missing PIE,
  RELRO, BIND_NOW, NX or CET, on an RPATH, and on setuid/setgid files.
- Every setuid/setgid bit is stripped, and the busybox applets with no job in a proxy
  (network, login, namespace, privilege) are removed.
- `apk upgrade` at build time, no apk cache, no debug binary or modules, no docs.
- `server_tokens off`, TLS 1.1 and older not offered, slowloris timeouts on the client
  side (`client_header_timeout` / `client_body_timeout` 15s).
- `ANGIE_DROP_MASTER=true` drops all inheritable capabilities and sets
  `no_new_privs` on the master.

### Read-only root filesystem, no capabilities

`tests.sh` runs three variants, all with `--read-only --cap-drop ALL`. The writable paths are
tmpfs: `/run` (pid, lock and healthcheck listener files) and `/var/cache/angie` (temp and cache directories), plus
`/var/lib/angie/acme` if you use the built-in ACME client (better a volume, to keep the account
and certificates). The directory ships owned by `angie` (0700), so a new named volume works for
every mode, `user: "100:101"` included. A tmpfs or an existing volume is root-owned: with the
default root master that is fine, with `ANGIE_DROP_MASTER=true` the entrypoint chowns it, and with
`user: "100:101"` use `tmpfs: /var/lib/angie/acme:uid=100,gid=101` or chown the volume yourself.

Default root master: it chowns its temp directories and switches the workers to `angie`, so it
needs `CHOWN`, `SETUID` and `SETGID`, and nothing else:

```yaml
services:
  angie:
    image: lotuswebagency/angie:latest
    read_only: true
    cap_drop: [ALL]
    cap_add: [CHOWN, SETUID, SETGID]
    security_opt: ["no-new-privileges:true"]
    tmpfs:
      - /run
      - /var/cache/angie
```

`ANGIE_DROP_MASTER=true` needs the same three capabilities to hand over the log pipes and drop
privileges, and holds none afterwards; make `/var/cache/angie` writable for the user
(`/var/cache/angie:uid=100,gid=101`). The watchdogs below start as root without `KILL`, so with
this setup they signal the master through `setpriv` as `$ANGIE_USER`; no `cap_add: [KILL]` is needed. Running as `user: "100:101"` needs no capability at all, with
`/run:uid=100,gid=101` and `/var/cache/angie:uid=100,gid=101`. Without a capability the master
cannot do its part and Angie exits at startup.

## Environment

| Variable             | Default                  | Purpose                                                                  |
|----------------------|--------------------------|--------------------------------------------------------------------------|
| `FILE_FOR_GROUP`     | `/var/run/docker.sock`   | File whose GID is mirrored into the worker user's groups.                |
| `DOCKER_GROUP_NAME`  | `docker`                 | Name of the group to renumber / create when no existing GID match.       |
| `ANGIE_USER`         | `angie`                  | User added to the resolved group.                                        |
| `ANGIE_DROP_MASTER`  | _(unset)_                | When `true`, runs the master as `ANGIE_USER` via `setpriv` instead of root. No effect when the container already starts non-root. |
| `ANGIE_WORKER_PROCESSES` | `auto`               | `auto`, `cgroup` (derive from the container's CPU limit), or a worker count. |

### Healthcheck

| Variable                    | Default     | Purpose                                                              |
|-----------------------------|-------------|----------------------------------------------------------------------|
| `ANGIE_SOCKET_CHECK`        | `true`      | Probe `$FILE_FOR_GROUP` when it's mounted. Set `false` to skip.      |
| `ANGIE_SOCKET_TIMEOUT`      | `2`         | Seconds for that socket probe (also used by the socket watchdog).    |
| `ANGIE_HEALTHCHECK_URL`     | _(unset)_   | When set, also HTTP-probe this URL (e.g. `http://127.0.0.1/ping`).   |
| `ANGIE_HEALTHCHECK_TIMEOUT` | `2`         | Seconds for that HTTP probe and for the workers' listener.           |

### Watchdogs

| Variable                      | Default      | Purpose                                                                 |
|-------------------------------|--------------|--------------------------------------------------------------------------|
| `ANGIE_SOCKET_WATCH`          | _(unset)_    | When `true`, stop the container once the Docker socket is gone or refuses connections. |
| `ANGIE_SOCKET_WATCH_INTERVAL` | `15`         | Seconds between socket probes.                                          |
| `ANGIE_SOCKET_WATCH_RETRIES`  | `8`          | Consecutive failures before stopping (about two minutes; the default was `3`). |
| `ANGIE_WATCH_CONFIG`          | _(unset)_    | When `true`, test + reload on config change.                            |
| `ANGIE_WATCH_CONFIG_PATH`     | `/etc/angie` | Tree that's watched (hashed by content, not mtime).                     |
| `ANGIE_WATCH_CONFIG_INTERVAL` | `10`         | Seconds between change checks.                                          |

## Healthcheck

`HEALTHCHECK` is built in and checks:

1. the master process is alive (`/run/angie.pid`);
2. the workers answer on `/run/angie-health.sock`, so frozen workers turn the container
   unhealthy. The entrypoint writes that listener to `/run/angie-health.conf`, which the shipped
   `angie.conf` includes; the check is skipped with your own `angie.conf` (unless it includes the
   file) or your own `entrypoint`;
3. when `$FILE_FOR_GROUP` is mounted, that the socket still **accepts a
   connection**.

The last one matters most with service discovery. When dockerd restarts it recreates
`/var/run/docker.sock`; a container that bind-mounts the socket as a single
file keeps the old, dead inode. Angie keeps serving from the upstreams it
discovered earlier, so an HTTP ping stays green — the failure only surfaces
at the next config reload, which wipes the discovered upstreams that
discovery can no longer repopulate, and every request 502s at once. This
healthcheck goes red while the site is still up.

The probe is `curl --unix-socket … /_ping`. Only curl's "couldn't connect"
(7) and "timed out" (28) fail the healthcheck; any other exit means the listener
accepted us and merely didn't speak Docker's API, so pointing
`FILE_FOR_GROUP` at some other unix socket still works.

Set `ANGIE_HEALTHCHECK_URL` to add an HTTP probe of one of your own
locations; the image ships no opinionated vhost, so there's no sane default.
A `healthcheck:` in your compose file overrides all of this, as usual.

Mounting `/var/run` as a directory instead of the socket file avoids the
stale-inode problem altogether — the socket is then reopened by path on
every connect.

## Watchdogs

Both are off by default, both run alongside the master (as root, or as `$ANGIE_USER` when
`ANGIE_DROP_MASTER=true` or `user: "100:101"` is set; with `ANGIE_DROP_MASTER=true` they run `angie`
and `kill` as that user, so `--cap-drop ALL` is fine), and neither starts for one-shot commands
(`angie -t`, `-v`, `-s reload`).

**`ANGIE_SOCKET_WATCH=true`** — probes the socket every
`ANGIE_SOCKET_WATCH_INTERVAL` seconds and, after `ANGIE_SOCKET_WATCH_RETRIES`
consecutive failures, sends `SIGQUIT` to the master so the container exits
gracefully and the restart policy re-binds a live socket. A failure is a socket
that is gone or refuses the connection; a slow answer is not one. Angie exits 0 on a
graceful shutdown, so this needs `restart: always` or `unless-stopped` —
`on-failure` will not restart it. It is meant for a single-file socket mount; with the
directory mounted the socket is reopened by path and needs no restart.

With dockerd's `live-restore`, containers keep running while the daemon is down. There this
watchdog stops Angie after the threshold, and nothing restarts it until dockerd is back: leave it
off and mount the directory.

**`ANGIE_WATCH_CONFIG=true`** — hashes `ANGIE_WATCH_CONFIG_PATH` every
`ANGIE_WATCH_CONFIG_INTERVAL` seconds and on any change runs `angie -t`
first: it reloads only if the config parses, and otherwise logs the parse
error and keeps serving the running config. That turns a config deploy into
a graceful reload instead of a container recreate (which re-issues ACME certs
and drops discovered upstreams), and it contains the classic crash loop where
a literal hostname in `proxy_pass` fails to resolve at parse time and the
master refuses to start.

A change that did not load is retried after 1, 2, 4 and so on up to 32 intervals, so a cause
outside the watched tree (a name that did not resolve, a certificate not yet written) clears by
itself. It counts as loaded only once the master has started new workers, so a reload the master
rejects (a port already taken) is retried too.

While the Docker socket is missing, refuses connections or does not answer within
`ANGIE_SOCKET_TIMEOUT`, the reload waits, with a warning at once and every 32 checks: it would drop
the discovered upstreams. A socket the watchdog has no permission to open does not hold it.

Contents are hashed, not mtimes — an `rsync -a` deploy preserves mtimes.

## Usage

```yaml
services:
  angie:
    image: lotuswebagency/angie:latest
    ports: ["80:80", "443:443", "443:443/udp"]
    environment:
      FILE_FOR_GROUP: /host/run/docker.sock
    volumes:
      - /var/run:/host/run:ro          # see "Docker socket access"; leave out without discovery
      - ./http.d:/etc/angie/http.d:ro  # hides the catch-all: copy examples/http.d/default.conf in, then add [::] listens
      - ./certs:/etc/angie/certs:ro
      - angie-acme:/var/lib/angie/acme # ACME account key and certificates
volumes:
  angie-acme:
```

Drop your vhosts into `/etc/angie/http.d/*.conf` and you keep the tuned
`angie.conf` above. `load_module` is main-level, so the bundled modules go
into `/etc/angie/main.d/*.conf` instead:

```nginx
load_module modules/ngx_http_brotli_filter_module.so;
load_module modules/ngx_http_brotli_static_module.so;
load_module modules/ngx_http_zstd_filter_module.so;
load_module modules/ngx_http_zstd_static_module.so;
load_module modules/ngx_http_cache_purge_module.so;
```

`/etc/angie/modules` points at `/usr/lib/angie/modules`, so the relative `modules/<file>.so`
form resolves, as it did with the Debian packages.

| Module | Files |
|---|---|
| brotli | `ngx_http_brotli_filter_module.so`, `ngx_http_brotli_static_module.so` |
| zstd | `ngx_http_zstd_filter_module.so`, `ngx_http_zstd_static_module.so` |
| cache-purge | `ngx_http_cache_purge_module.so` |

Mount your own `/etc/angie/angie.conf` if you'd rather own the whole thing:
you then own `worker_processes` and the `load_module` lines too.

Sample vhosts in [`examples/http.d`](examples/http.d):

| File | Shows |
|---|---|
| [`default.conf`](examples/http.d/default.conf) | A `default_server` catch-all on 80 and 443 for your own `http.d`. |
| [`docker.conf`](examples/http.d/docker.conf) | `docker_endpoint` discovery of containers by label. |
| [`http3.conf`](examples/http.d/http3.conf) | HTTP/3 next to HTTP/2. |
| [`acme.conf`](examples/http.d/acme.conf) | Certificates from Let's Encrypt with the built-in ACME client. |

## Ports

| Port      | Use                                |
|-----------|------------------------------------|
| `80/tcp`  | HTTP                               |
| `443/tcp` | HTTPS (HTTP/2 over TLS)            |
| `443/udp` | HTTP/3 (QUIC)                      |

`EXPOSE` is declarative: publish only what you actually use.

## Signals

`STOPSIGNAL SIGQUIT`: `docker stop` triggers a graceful Angie
shutdown (workers drain before exiting).

## Tests

`IMAGE=lotuswebagency/angie:latest ./tests.sh` layers a fixture on top of an image you already
built (it never builds one) and asserts the behavior this image promises: version and Wolfi
base, user 100:101, no setuid files, every `angie -V` argument of the Debian build, the
`load_module` line of each of the five modules, a real reverse-proxy round trip to an upstream
container, TLS 1.2 and 1.3 handshakes with the shipped settings, brotli/zstd on the fly and as `.br`/`.zst` siblings (and Range on a sibling), cache
purge, forwarded headers, MIME types, post-quantum key exchange, the catch-all, `ANGIE_WORKER_PROCESSES`, the docker socket GID alignment against a fake
socket file (create, renumber on restart, join an existing group, a GID beyond 256000, GID 0
refused), the workers' access to a real unix socket in each documented setup, the healthcheck
variants, `ANGIE_DROP_MASTER`, the three read-only runs with `--cap-drop ALL`, both watchdogs
(a config change reloads in the hardened drop-master setup, a bad config is refused and retried, a
dead socket holds the reload and stops the container), and the sample vhosts in `examples/`
(`docker_endpoint` discovery through the filtering socket proxy above, IPv6, HTTP/3, ACME config
load; this needs the Docker socket on the test host). The kit's ELF audit (`kit/elf-audit.sh`) and microarchitecture gate
(`kit/uarch.sh`: a `-v3` image must refuse an emulated Nehalem CPU, a baseline image must run)
are separate CI steps, not part of `tests.sh`. `TESTS=smoke` runs the subset that CI repeats for
arm64 under QEMU.

## CI

`.github/workflows/ci.yml` calls the shared reusable workflow in
[LotusWebAgency/docker-images-workflows](https://github.com/LotusWebAgency/docker-images-workflows), once for
`baseline` and once for `v3`. A PR builds `linux/amd64`, runs `tests.sh`, the ELF audit, the
microarchitecture check and a Trivy gate (fails on fixable CRITICAL/HIGH, on anything in CISA's KEV
catalog and on AGPL licenses) without publishing, plus a
`linux/arm64` build that runs the smoke subset under QEMU; merging to `main` publishes the
`linux/amd64` + `linux/arm64` manifests to Docker Hub as `lotuswebagency/angie` with the version tags
derived from the built image, SBOM, max-mode provenance and Cosign keyless signing. A weekly cron
rebuilds to pick up base-image and package updates.

## Versioning

Angie, the three modules and the Wolfi base are pinned in the `Dockerfile` (source tarballs
by sha256, the base by digest) and bumped by hand in release passes. Wolfi runtime libraries
(OpenSSL, PCRE2, zlib, brotli, zstd, curl) float: the weekly rebuild runs `apk upgrade`, and a
build publishes only after `tests.sh` and the Trivy gate pass.

To pin this image, pin its digest; every digest is Cosign-signed and carries an SBOM:

```dockerfile
FROM lotuswebagency/angie:1.12@sha256:...
```

## Migrating from `dementev/angie`

`dementev/angie` stays available as it is; new work happens in `lotuswebagency/angie`. Change the
image name; the contract (the entrypoint variables, the healthcheck, `ANGIE_DROP_MASTER`, the
catch-all `return 444`, `http.d/` and `main.d/`, the modules, ports 80/443/443-udp) is the same.
What differs:

| | `dementev/angie` | `lotuswebagency/angie` |
|---|---|---|
| Base | Debian 13 slim (glibc, apt) | Wolfi (glibc, apk, busybox) |
| Angie | the vendor's apt package | compiled from source with the family kit's hardening flags |
| OpenSSL | 3.5 | 4.0 |
| User | `angie` 999:999 | `angie` 100:101, as in the official `docker.angie.software/angie` image |
| Binary | `/usr/sbin/angie` | `/usr/bin/angie` (Wolfi merges `/usr/sbin`); `/usr/sbin/angie` and `PATH` still work |
| Modules | vendor packages | built from source: ngx_brotli (master, plus a Range patch), zstd-nginx-module 0.1.1, ngx_cache_purge 4.0.5; same five files, same directory |
| Tools in the image | bash, coreutils, `getent`, `groupadd`, `usermod`, apt | busybox only; no bash, apt or `getent` |
| Size | ~123 MB unpacked | ~42 MB unpacked |
| Tags | `1.12.8`, `1.12`, `latest` | the same, plus `-v3` |
| Signature | `vdementev/docker-workflows`, `vdementev/angie-docker` | `LotusWebAgency/docker-images-workflows`, `LotusWebAgency/docker-images-angie` |
| `X-Forwarded-For`, `X-Real-IP` sent upstream | whatever the client sent | the connecting address (see [Client addresses](#client-addresses)) |
| `worker_connections` | 65536 | 8192 |

Things to check on the way over:

- **UID/GID 999:999 became 100:101.** Files that a bind mount or volume gives to 999 must be
  chowned to 100:101, or made readable by it. The paths that matter are `/var/cache/angie` (proxy
  cache), `/var/lib/angie/acme` (ACME account key and certificates) and any mounted certificate
  or key readable only by the worker user. For a named volume:

  ```sh
  docker run --rm -v <volume>:/d busybox chown -R 100:101 /d
  ```

  For a bind mount, `chown -R 100:101 <host-dir>` on the host. The official `-debian` images use
  999:999 and the official default (Alpine) image uses 100:101; this image follows the latter.
- Paths are unchanged: `/etc/angie`, `/etc/angie/http.d`, `/etc/angie/main.d`,
  `/usr/lib/angie/modules`, `/var/cache/angie/*_temp`, `/var/log/angie/*.log` (symlinks to
  stdout and stderr), `/var/lib/angie/acme`, `/run/angie.pid`. The unused `/var/run/angie`
  directory is gone; `/var/run` is a link to `/run`, so the socket default still works.
- The entrypoint now joins the docker socket's group with busybox `addgroup`; the behavior
  is the same, down to renumbering `docker` on a restart and refusing GID 0.
- A downstream image that ran `apt-get` needs the Wolfi package names (`apk add`), and
  anything that relied on bash, `getent` or GNU tools inside the container needs a rewrite or
  an extra package.
- The healthcheck checks the master through `/proc` rather than `kill -0`, so it works for a
  non-root master without extra capabilities.
- A custom `angie.conf` keeps working unchanged, including `load_module "modules/…"` lines.
  The TLS settings in the shipped `angie.conf` are exercised against OpenSSL 4.0 by `tests.sh`;
  check your own.

## Security and provenance

Every published digest is built by the shared pipeline in
[LotusWebAgency/docker-images-workflows](https://github.com/LotusWebAgency/docker-images-workflows).
Pull requests build, test and scan without publishing; `main` is
branch-protected, so nothing reaches Docker Hub without a green check behind it.
A Trivy gate fails the build on any *fixable* CRITICAL or HIGH finding, and each
published digest carries an SBOM, max-mode SLSA provenance and a keyless Cosign
signature.

Verify what you pulled:

```sh
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/LotusWebAgency/docker-images-workflows/\.github/workflows/build-image\.yml@' \
  --certificate-github-workflow-repository LotusWebAgency/docker-images-angie \
  --certificate-github-workflow-ref refs/heads/main \
  lotuswebagency/angie:latest
```

[SECURITY.md](SECURITY.md) is the reporting channel and the response
targets; [SUPPORT.md](SUPPORT.md) covers tag lifecycle, pinning and
patch cadence.

Issues and pull requests:
[github.com/LotusWebAgency/docker-images-angie](https://github.com/LotusWebAgency/docker-images-angie).
Need this kind of infrastructure built or maintained for your own stack?
[lotuswebagency.com](https://lotuswebagency.com).

Packaging in this repository is MIT licensed, see [LICENSE](LICENSE). Angie, ngx_brotli,
zstd-nginx-module, ngx_cache_purge and the Wolfi packages keep their own upstream licenses; the
image ships their notices under `/usr/share/licenses/`, and this repository's own license as
`/usr/share/licenses/lotuswebagency-angie/LICENSE`.

## Related images

The Lotus Web Agency image family on Docker Hub:

| Image | What it does |
|---|---|
| [`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) — [source](https://github.com/LotusWebAgency/docker-images-php) | PHP 7.0 to 8.5 compiled from source on Wolfi, hardened and signed |
| [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona) — [source](https://github.com/LotusWebAgency/docker-images-mysql-percona) | Percona Server for MySQL 8.4 and 9.7 LTS with XtraBackup, compiled from source with PGO and hardened |
| [`lotuswebagency/nginx-nodejs`](https://hub.docker.com/r/lotuswebagency/nginx-nodejs) — [source](https://github.com/LotusWebAgency/docker-images-nginx-nodejs) | Rootless Node.js runtime behind Nginx, with sanitized logs and optional Loki delivery |
| [`lotuswebagency/angie`](https://hub.docker.com/r/lotuswebagency/angie) — [source](https://github.com/LotusWebAgency/docker-images-angie) | Public-facing reverse proxy and TLS terminator: Angie, the nginx fork, with brotli, zstd and cache-purge |
| [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx) — [source](https://github.com/LotusWebAgency/docker-images-nginx) | nginx mainline for static sites and SPAs behind that proxy |
| [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer) — [source](https://github.com/LotusWebAgency/docker-images-adminer) | Adminer 6 with ten database drivers and native dumps and restores, for reaching the databases above |
| [`lotuswebagency/deploy`](https://hub.docker.com/r/lotuswebagency/deploy) — [source](https://github.com/LotusWebAgency/docker-images-deploy) | Docker CLI, buildx, compose, ssh, rsync and friends for CI and deploy jobs, with an sshd sidecar mode |
| [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres) — [source](https://github.com/LotusWebAgency/docker-images-postgres) | Percona Server for PostgreSQL 19 compiled from source on Wolfi, with pgvector, pg_cron and pg_tde, a drop-in for the official image |

Built by [Lotus Web Agency](https://lotuswebagency.com) and [Vasilii Dementev](https://vasiliidementev.com).
