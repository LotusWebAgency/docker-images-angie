# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# Reusable Angie base image — designed to live IN FRONT of other services
# (acts as the public-facing reverse proxy / TLS terminator on a docker host).
#
# Angie compiled from source with the family kit (kit/nginx-build.sh), plus
# brotli, cache-purge and zstd dynamic modules, and an entrypoint that aligns
# the worker user with the mounted /var/run/docker.sock group so Angie's
# docker_endpoint upstream resolver can talk to the daemon for service
# discovery. The healthcheck then keeps watching that socket, and two opt-in
# watchdogs handle a socket that dies mid-flight (ANGIE_SOCKET_WATCH) and
# config reloads (ANGIE_WATCH_CONFIG).
#
# Consumers (a compose stack, an orchestrator): mount your own
# /etc/angie/angie.conf (and http.d/*.conf) plus TLS certs. The shipped
# angie.conf is the stock one with latency tuning applied; the only vhost is a
# catch-all that drops requests for unknown hosts.

# The family Wolfi base (kit/wolfi-base.digest). Refreshed by hand in release passes; CI verifies
# its Chainguard signature before building on it. `apk upgrade` below still refreshes packages on
# every rebuild.
ARG WOLFI_IMAGE=cgr.dev/chainguard/wolfi-base:latest@sha256:dc17cfca41dcfd5aad6efab3e3c74708112ceef2f53f08fb09c9e5db8cb55127

# Sources compiled here. Each sha256 is of the tarball at the URL below; update both in one commit.
# Angie: https://download.angie.software/files/ (the .asc signature was verified with the signing key
# at https://angie.software/keys/angie-signing.gpg, sha256 06ef4d35...3ebfe7).
ARG ANGIE_VERSION=1.12.8
ARG ANGIE_SHA256=bc20cd6dcb0c30a72b25e98161bc4d9680a1ddb4db224c0d3062eb008428c6cc
# ngx_brotli has no release since 1.0.0rc; this is its current master. patches/ngx_brotli-ranges.patch
# fixes the Range handling of .br siblings and of a 416 response.
ARG NGX_BROTLI_COMMIT=53e0fb55f250f48fe80c0ddbf6c0f7103cdbaae1
ARG NGX_BROTLI_SHA256=27a4352dae4ba4922f9f013f3f0d02359aceeef2701872efa42849c3ba05457a
# zstd-nginx-module 0.1.1, the latest tag.
ARG ZSTD_MODULE_VERSION=0.1.1
ARG ZSTD_MODULE_SHA256=707d534f8ca4263ff043066db15eac284632aea875f9fe98c96cea9529e15f41
# ngx_cache_purge 4.0.5, the latest tag of the maintained fork (nginx-modules/ngx_cache_purge).
ARG CACHE_PURGE_VERSION=4.0.5
ARG CACHE_PURGE_SHA256=ee08c4bd98c1c677514b34eff0d707f9e11d145a4e1a8f49289af2f20ace6df6
# baseline or v3 (x86-64-v3 / armv9-a); CI passes it per matrix leg.
ARG UARCH=baseline

FROM ${WOLFI_IMAGE} AS build
ARG ANGIE_VERSION
ARG ANGIE_SHA256
ARG NGX_BROTLI_COMMIT
ARG NGX_BROTLI_SHA256
ARG ZSTD_MODULE_VERSION
ARG ZSTD_MODULE_SHA256
ARG CACHE_PURGE_VERSION
ARG CACHE_PURGE_SHA256
ARG UARCH
# GCC_SPEC_FILE switches off Wolfi's default hardening so kit/cflags.sh decides every flag.
ENV GCC_SPEC_FILE=no-hardening.spec COMPILER=gcc
RUN apk upgrade --no-cache \
    && apk add --no-cache build-base bash curl patch pcre2-dev openssl-4.0-dev zlib-dev brotli-dev zstd-dev
COPY kit/arch.sh kit/cflags.sh kit/isa-gate-x86-64-v3.c kit/nginx-build.sh /kit/
COPY patches/ /patches/
RUN set -eux; \
    VERSION="$ANGIE_VERSION" UARCH="$UARCH" ISA_GATE_IMAGE=angie \
    TARBALL_URL="https://download.angie.software/files/angie-${ANGIE_VERSION}.tar.gz" TARBALL_SHA256="$ANGIE_SHA256" \
    MODULES="$(printf '%s\n' \
      "brotli=https://codeload.github.com/google/ngx_brotli/tar.gz/${NGX_BROTLI_COMMIT}@${NGX_BROTLI_SHA256}" \
      "zstd=https://codeload.github.com/tokers/zstd-nginx-module/tar.gz/refs/tags/${ZSTD_MODULE_VERSION}@${ZSTD_MODULE_SHA256}" \
      "cache-purge=https://codeload.github.com/nginx-modules/ngx_cache_purge/tar.gz/refs/tags/${CACHE_PURGE_VERSION}@${CACHE_PURGE_SHA256}")" \
    MODULE_PATCHES="brotli=/patches/ngx_brotli-ranges.patch" \
    /kit/nginx-build.sh angie

FROM ${WOLFI_IMAGE}
ARG WOLFI_IMAGE
ARG ANGIE_VERSION
ARG NGX_BROTLI_COMMIT
ARG ZSTD_MODULE_VERSION
ARG CACHE_PURGE_VERSION
ARG UARCH
LABEL org.opencontainers.image.title="angie" \
      org.opencontainers.image.description="Reusable Angie base on Wolfi: built from source with brotli + cache-purge + zstd, with Docker-socket group integration for service discovery." \
      org.opencontainers.image.url="https://hub.docker.com/r/lotuswebagency/angie" \
      org.opencontainers.image.documentation="https://github.com/LotusWebAgency/docker-images-angie#readme" \
      org.opencontainers.image.source="https://github.com/LotusWebAgency/docker-images-angie" \
      org.opencontainers.image.vendor="Lotus Web Agency" \
      org.opencontainers.image.authors="Vasilii Dementev https://vasiliidementev.com" \
      org.opencontainers.image.licenses="MIT AND BSD-2-Clause" \
      org.opencontainers.image.base.name="${WOLFI_IMAGE%%@*}" \
      org.opencontainers.image.base.digest="${WOLFI_IMAGE##*@}" \
      com.lotuswebagency.uarch="${UARCH}" \
      com.lotuswebagency.angie.version="${ANGIE_VERSION}" \
      com.lotuswebagency.ngx-brotli.commit="${NGX_BROTLI_COMMIT}" \
      com.lotuswebagency.zstd-nginx-module.version="${ZSTD_MODULE_VERSION}" \
      com.lotuswebagency.ngx-cache-purge.version="${CACHE_PURGE_VERSION}"

# Entrypoint env defaults. Override at runtime to point at a different
# socket, target group, or worker user.
ENV FILE_FOR_GROUP=/var/run/docker.sock \
    DOCKER_GROUP_NAME=docker \
    ANGIE_USER=angie \
    ANGIE_WORKER_PROCESSES=auto

# Runtime libraries come from Wolfi packages, resolved from what the binary and the modules link
# against (so: names), so a CVE fix in any of them arrives with the weekly rebuild.
# - setpriv (util-linux) is the ANGIE_DROP_MASTER hand-off.
# - curl is the healthcheck's probe tool: it speaks both unix sockets and HTTP(S).
# - ca-certificates-bundle and tzdata stay: Angie may proxy_pass over HTTPS, its ACME client talks
#   TLS, and operators expect non-UTC logs.
RUN --mount=from=build,source=/out/runtime-dependencies,target=/tmp/runtime-dependencies \
    set -eux; \
    apk upgrade --no-cache; \
    apk add --no-cache setpriv curl ca-certificates-bundle tzdata $(cat /tmp/runtime-dependencies); \
    # 100:101, as the official docker.angie.software/angie image. Home /var/cache/angie, no login shell.
    addgroup -g 101 angie; \
    adduser -D -H -u 100 -G angie -h /var/cache/angie -s /sbin/nologin -g Angie angie

COPY --from=build /out/rootfs/ /
RUN set -eux; \
    ln -sf /dev/stdout /var/log/angie/access.log; \
    ln -sf /dev/stderr /var/log/angie/error.log; \
    mkdir -p /var/cache/angie/client_temp \
             /var/cache/angie/proxy_temp \
             /var/cache/angie/fastcgi_temp \
             /var/cache/angie/uwsgi_temp \
             /var/cache/angie/scgi_temp \
             /var/lib/angie/acme \
             /etc/angie/main.d \
             /etc/angie/http.d \
             /etc/angie/snippets \
             /etc/angie/stream.d; \
    # load_module "modules/x.so" resolves against the prefix, so users' existing lines keep working.
    ln -sfn /usr/lib/angie/modules /etc/angie/modules; \
    # Types the upstream mime.types lacks: files would go out as application/octet-stream. Added
    # here, not in angie.conf, which users replace while they still include mime.types.
    sed -i 's|^\( *application/javascript  *\)js;$|\1js mjs;\n    application/vnd.android.package-archive          apk;|' /etc/angie/mime.types; \
    grep -q ' js mjs;$' /etc/angie/mime.types; grep -q ' apk;$' /etc/angie/mime.types; \
    # Main-level include dir. The entrypoint rewrites worker_processes.conf
    # from ANGIE_WORKER_PROCESSES on every start; this baked default keeps
    # the old behavior if /etc/angie is mounted read-only (an empty include
    # would silently leave Angie on its built-in default of one worker).
    printf 'worker_processes  auto;\n' > /etc/angie/main.d/worker_processes.conf; \
    chown -R angie:angie /var/cache/angie /var/log/angie; \
    # Owned by the user, as the volume that first mounts here copies it: ACME then works for the
    # root master and for `user: "100:101"`, where nothing can.
    chown angie:angie /var/lib/angie/acme; \
    chmod 0700 /var/lib/angie/acme

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0755 angie-healthcheck.sh /usr/local/bin/angie-healthcheck
# Latency-tuned replacement for the stock angie.conf, and a catch-all vhost that drops unknown
# hosts in place of a welcome page.
COPY --chmod=0644 angie.conf /etc/angie/angie.conf
COPY --chmod=0644 http.d/default.conf /etc/angie/http.d/default.conf
# For locations that set their own proxy_set_header and so lose the inherited ones.
COPY --chmod=0644 snippets/proxy-headers.conf /etc/angie/snippets/proxy-headers.conf
COPY LICENSE /usr/share/licenses/lotuswebagency-angie/LICENSE

# Build-time gate: a typo in the baked config never ships.
#
# `angie -t` runs as root here and can leave root-owned droppings behind, such as the pid file,
# which a non-root master (ANGIE_DROP_MASTER=true) then cannot write.
RUN --mount=type=bind,source=kit/harden.sh,target=/mnt/harden.sh \
    set -eux; \
    angie -t; \
    rm -f /run/angie.pid /run/angie.lock; \
    # Final stage, last: strips setuid/setgid bits, removes the busybox applets with no job
    # here, and clears the apk cache, docs and /tmp.
    sh /mnt/harden.sh

WORKDIR /app

# The kit commit kit/ was vendored from; build-image passes it from kit/KIT_REF. Last, so a kit
# bump does not bust the package layers.
ARG KIT_REF
LABEL com.lotuswebagency.kit-ref="${KIT_REF}"

# 80  — HTTP (typically published)
# 443 — HTTPS / HTTP/3 (TCP + UDP for QUIC)
EXPOSE 80/tcp 443/tcp 443/udp

STOPSIGNAL SIGQUIT

# Master alive, workers answering + (when mounted) the Docker socket still answers, so a dead
# socket shows up before the next reload turns it into a sitewide 502.
# Set ANGIE_HEALTHCHECK_URL to add an HTTP probe of your own vhost.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD ["/usr/local/bin/angie-healthcheck"]

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["angie", "-g", "daemon off;"]
