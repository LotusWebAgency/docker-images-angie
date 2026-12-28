# angie: reverse proxy with Docker-socket service discovery

[Angie](https://angie.software/) on Wolfi, compiled from source with hardened flags and purpose-built
as the **public-facing reverse proxy / TLS terminator** in front of other containers on a docker
host. Brotli + cache-purge + zstd dynamic modules are bundled, `angie.conf` ships latency-tuned,
and an entrypoint aligns the worker user with the mounted `/var/run/docker.sock` group so Angie's
`docker_endpoint` upstream resolver can talk to the daemon for service discovery.

`FROM` it, drop a vhost into `/etc/angie/http.d/`, mount your certs, done.

## Tags

| Tag | Contents |
|---|---|
| `latest` | The newest build: every merge to `main`, plus a weekly rebuild for package updates. |
| `1.12.7` | The exact Angie version inside the image. |
| `1.12` | The newest patch of that Angie minor. |
| `latest-v3`, `1.12.7-v3`, `1.12-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). Newer CPUs only; amd64 refuses to start with exit code 127 on an older one. |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim a version the image does not run.

Multi-arch: `linux/amd64`, `linux/arm64`. SBOM, max-mode build provenance and a
keyless Cosign signature on every published digest.

## Quick start

```yaml
services:
  angie:
    image: lotuswebagency/angie:latest
    ports: ["80:80", "443:443", "443:443/udp"]
    volumes:
      - /var/run:/host/run:ro          # for discovery; leave out without it
      - ./http.d:/etc/angie/http.d:ro  # hides the catch-all: copy examples/http.d/default.conf in, then add [::] listens
      - ./certs:/etc/angie/certs:ro
      - angie-acme:/var/lib/angie/acme # ACME account key and certificates
    environment:
      FILE_FOR_GROUP: /host/run/docker.sock
volumes:
  angie-acme:
```

with `docker_endpoint unix:/host/run/docker.sock;` in your vhosts.

**Access to the Docker socket is root on the host**, and `:ro` does not limit the API. A filtering
socket proxy (`docker_endpoint http://socket-proxy:2375;`) can limit Angie to the reads discovery
needs (container environment variables stay readable); the
[README](https://github.com/LotusWebAgency/docker-images-angie#docker-socket-access) has the
compose file. Mount the directory, not the socket file, so a dockerd restart leaves no dead socket.

Mounting over `/etc/angie/http.d` hides the image's catch-all: keep your own, for example
[`examples/http.d/default.conf`](https://github.com/LotusWebAgency/docker-images-angie/blob/main/examples/http.d/default.conf).
It listens on `[::]` too, so **give every vhost of yours `[::]` listeners**, or its IPv6 traffic
hits the catch-all. The same directory has samples for discovery, HTTP/3 and ACME. On a host with many containers
raise `docker_max_object_size` (default 64k), or nothing is discovered.

The entrypoint reads the GID of `$FILE_FOR_GROUP` (default `/var/run/docker.sock`) and joins the
`angie` worker user to that group on every start, so Angie keeps
working when the host's `docker` group GID differs from the image's
default (which it usually does).

`load_module` is main-level, so the bundled dynamic modules go into
`/etc/angie/main.d/*.conf` (mount your own `angie.conf` instead if you want
to own the whole file):

```nginx
load_module modules/ngx_http_brotli_filter_module.so;
load_module modules/ngx_http_zstd_filter_module.so;
load_module modules/ngx_http_cache_purge_module.so;
```

## What's inside

- **Wolfi** base (glibc) pinned by digest, about 42 MB unpacked. **Angie** compiled from the
  sha256-pinned source with PIE, full RELRO, stack protector, `_FORTIFY_SOURCE=3` and CET / branch
  protection, against OpenSSL 4.0, with the same configure arguments as the vendor's Debian
  package (ACME, HTTP/3, stream, mail).
- **brotli** (with a patch for Range requests on `.br` siblings), **zstd** and **cache-purge**
  dynamic modules, built from pinned source into `/usr/lib/angie/modules`.
- `ca-certificates-bundle` + `tzdata` (Angie proxies upstream over HTTPS, its ACME client talks
  TLS, and operators expect local-time logs).
- `curl` for the healthcheck's Docker-socket and HTTP probes.
- `setpriv` (util-linux) for the optional master privilege drop.
- User `angie` is 100:101, as in the official `docker.angie.software/angie` image.

## Latency tuning

The shipped `angie.conf` carries main- and http-level tuning: `pcre_jit`,
`accept_mutex off`, `aio threads`, buffered access log, `open_file_cache`,
upstream keepalive (`proxy_http_version 1.1` + empty `Connection`),
`proxy_connect_timeout 5s`, gzip at level 5, TLS 1.2/1.3 with AES-GCM
first and X25519MLKEM768 key exchange, a shared session cache, `ssl_buffer_size 4k` and
`worker_connections 8192` per worker. The only vhost
of our own is a port-80 catch-all that closes the connection (`return 444`,
no `default_server`, so yours wins), and your `http.d/*.conf` still decides
everything user-visible. Anything that probes this image by IP or `localhost`
without a vhost of yours behind it gets no response.

Upstreams get `X-Forwarded-For` and `X-Real-IP` with the connecting address; a client's own
headers are dropped. A location with its own `proxy_set_header` needs
`include snippets/proxy-headers.conf;`. Behind a CDN
or load balancer, add `set_real_ip_from` + `real_ip_header`
([README](https://github.com/LotusWebAgency/docker-images-angie#client-addresses)).

`worker_processes` comes from **`ANGIE_WORKER_PROCESSES`**: `auto`
(default, Angie's own: one worker per host CPU), `cgroup` (derived from
this container's CPU limit, so `cpus: 2` gets 2 workers instead of one per
host core), or a literal count. The entrypoint writes it to
`/etc/angie/main.d/worker_processes.conf`, which the shipped `angie.conf`
includes; mount your own `angie.conf` and you own the directive instead.

## Hardening

- Angie, the modules and the base are pinned: source tarballs by sha256, the base by digest.
- An ELF audit gates the build: PIE, RELRO, BIND_NOW, NX, CET, no RPATH, no setuid/setgid files.
- Every setuid/setgid bit is stripped and the busybox network, login and namespace applets are
  removed. `apk upgrade` at build, no apk cache, no debug binary or modules.
- `server_tokens off`, TLS 1.1 and older not offered, slowloris client timeouts.
- `ANGIE_DROP_MASTER=true` drops all inheritable capabilities and sets `no_new_privs`.
- Runs with `--read-only --cap-drop ALL`: the root master needs only `CHOWN`, `SETUID` and
  `SETGID`, and `user: "100:101"` needs none. Details in the
  [README](https://github.com/LotusWebAgency/docker-images-angie#read-only-root-filesystem-no-capabilities).

## Default behavior

- **`:80`**, **`:443/tcp`**, **`:443/udp`** exposed (publish what you need).
- **Master runs as root** by default; workers drop privilege via the
  `user angie;` directive in your config, the stock nginx model.
  `ANGIE_DROP_MASTER=true` runs the whole master as `ANGIE_USER` instead;
  the entrypoint first hands that user the container's stdout/stderr pipes,
  `/run` and the ACME store, which Angie reopens by path and Docker leaves
  root-owned. A `/run` mounted from outside keeps its owner; if the user
  cannot write it, the container exits and says so. Drop the `user` directive from your config when you use it:
  a non-root master ignores it and warns.
- **`STOPSIGNAL SIGQUIT`** for clean worker drain on `docker stop`.
- **`HEALTHCHECK`** verifies the master is alive, the workers answer on a
  unix-socket listener *and*, when the socket is mounted, that it still accepts connections: a dockerd restart leaves the
  bind-mounted socket file pointing at a dead inode, which stays invisible
  until the next reload wipes the discovered upstreams and everything 502s.
  Set `ANGIE_HEALTHCHECK_URL` to add an HTTP probe of your own vhost.
- Logs symlinked to `/dev/stdout` / `/dev/stderr` so `docker logs`
  works without extra wiring.
- Cache dirs under `/var/cache/angie/*`, owned by `angie:angie`.

## Environment

| Variable             | Default                  | Purpose                                                                                                 |
|----------------------|--------------------------|---------------------------------------------------------------------------------------------------------|
| `FILE_FOR_GROUP`     | `/var/run/docker.sock`   | File whose GID is mirrored into the worker user's groups.                                               |
| `DOCKER_GROUP_NAME`  | `docker`                 | Name of the group created / renumbered to match that GID when no existing group already maps to it.     |
| `ANGIE_USER`         | `angie`                  | User added to the resolved group (the worker user from `angie.conf`).                                   |
| `ANGIE_DROP_MASTER`  | _(unset)_                | When `true`, runs the master process as `ANGIE_USER` via `setpriv` instead of root.                     |
| `ANGIE_WORKER_PROCESSES` | `auto`               | `auto`, `cgroup` (derive from the container's CPU limit), or a literal worker count.                |
| `ANGIE_SOCKET_CHECK`      | `true`       | Healthcheck probes the mounted socket. `false` skips it.                                           |
| `ANGIE_HEALTHCHECK_URL`   | _(unset)_    | Extra HTTP probe for the healthcheck, e.g. `http://127.0.0.1/ping`.                                |
| `ANGIE_SOCKET_WATCH`      | _(unset)_    | `true` stops the container when the socket is gone or refuses connections (8 checks, 15s apart), so the restart policy re-binds it (needs `restart: always`/`unless-stopped`; leave it off with `live-restore`). |
| `ANGIE_WATCH_CONFIG`      | _(unset)_    | `true` watches `/etc/angie` and reloads on change, only after `angie -t` passes; a failed change is retried with backoff, and waits while the Docker socket is dead or hung. |

## The docker.sock group

The entrypoint refuses to add the worker user to GID 0: a root-owned
`docker.sock` is a misconfiguration and joining root group would defeat
privilege separation. Use docker rootless, or ensure your socket has a
non-root group, if you hit that warning. The alignment edits `/etc/group`, so it needs a writable
root filesystem and a root start. With `read_only: true`, run `user: "100:101"` and
`group_add: ["<host docker GID>"]`: the workers then inherit the group. `group_add` alone does not
work with the default root master or with `ANGIE_DROP_MASTER=true`, because the workers rebuild
their groups from `/etc/group`; discovery then fails silently. The
[README](https://github.com/LotusWebAgency/docker-images-angie#what-it-does-at-startup) has the table.

## Migrating from `dementev/angie`

The contract is the same: entrypoint variables, healthcheck, `ANGIE_DROP_MASTER`, `http.d/` and `main.d/`, ports. Differences in defaults: `worker_connections` is 8192 and a client's `X-Forwarded-For` and `X-Real-IP` are not passed upstream. The base is now Wolfi, Angie is built from source, and the worker user is 100:101 instead of 999:999, so bind-mounted and volume files need a chown. The README lists every difference and what to check: [Migrating from `dementev/angie`](https://github.com/LotusWebAgency/docker-images-angie#migrating-from-dementevangie).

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

[SECURITY.md](https://github.com/LotusWebAgency/docker-images-angie/blob/main/SECURITY.md) is the reporting channel and the response
targets; [SUPPORT.md](https://github.com/LotusWebAgency/docker-images-angie/blob/main/SUPPORT.md) covers tag lifecycle, pinning and
patch cadence.

Issues and pull requests:
[github.com/LotusWebAgency/docker-images-angie](https://github.com/LotusWebAgency/docker-images-angie).
Need this kind of infrastructure built or maintained for your own stack?
[lotuswebagency.com](https://lotuswebagency.com).

Packaging in this repository is MIT licensed, see
[LICENSE](https://github.com/LotusWebAgency/docker-images-angie/blob/main/LICENSE). The software
inside the image keeps its own upstream licenses.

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
