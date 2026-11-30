# syntax=docker/dockerfile:1

# =============================================================================
# Stage 0: official Silo image — used ONLY to source runtime assets that the
# patched binary needs (jellyfin-ffmpeg, web assets, shared libs). The silo
# binary from this image is NOT used; we compile our own patched one below.
# =============================================================================
FROM ghcr.io/silo-server/silo-server:latest AS silo-official

# =============================================================================
# Stage 1: compile Silo from official source with the Live TV bridge patch.
# The patch requires Silo built from source (the plugin's Jellyfin Live TV
# bridge). Build from the SAME source commit as the :latest image so everything
# else in the image matches. If the patch does not apply cleanly, `git am`
# fails and the whole build fails — we never publish an unpatched image.
# =============================================================================
# golang:1 follows the newest Go release, and GOTOOLCHAIN=auto lets Go fetch
# the exact toolchain Silo's go.mod asks for (1.27.4 at build-3211), so a Go
# bump upstream does not break this build. Bookworm matches the runtime stage
# below, so the CGO binary links against the same glibc and libvips.
FROM golang:1-bookworm AS silo-build

ARG SILO_REPO=https://github.com/Silo-Server/silo-server.git
# Source commit to build. Resolved and passed by the CI workflow to match the
# :latest image; falls back to the default branch if not provided.
ARG SILO_REF=main

ENV DEBIAN_FRONTEND=noninteractive
ENV CGO_ENABLED=1
# internal/apiv2 is memory-hungry; constrain parallelism and GC to avoid OOM.
ENV GOFLAGS=-p=1
ENV GOGC=25
ENV GOTOOLCHAIN=auto

# Build deps: libvips for CGO, node + pnpm for the web frontend, git for am.
RUN apt-get update && apt-get install -y --no-install-recommends \
        git ca-certificates build-essential pkg-config libvips-dev curl \
    && curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && npm install -g pnpm@10.32.1 \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

WORKDIR /src
# Clone and check out the exact ref, then apply the patch via git am.
RUN git clone "${SILO_REPO}" . \
    && git checkout "${SILO_REF}" \
    && git config user.email "build@localhost" \
    && git config user.name "silo-aio build"

COPY patches/silo-livetv-bridge.patch /tmp/silo-livetv-bridge.patch
# git am fails the build if the patch no longer applies to this commit.
# --3way lets it apply when upstream only moved the surrounding lines.
RUN git am --3way /tmp/silo-livetv-bridge.patch

# The bridge's own tests, including the check that every upstream route it
# extends still exists. A failure stops the build instead of publishing an
# image whose Live TV quietly lost a route.
RUN go test -count=1 -run 'LiveTV|Live' ./internal/jellycompat/

# Build the web frontend (official frontend stage uses pnpm in web/).
RUN if [ -f web/package.json ]; then \
        cd web && pnpm install --frozen-lockfile && pnpm run build; \
    fi

# Build the patched silo binary. revisionOverride stamps the source commit.
RUN REV="$(git rev-parse HEAD)" \
    && go build -ldflags "-X github.com/Silo-Server/silo-server/internal/buildinfo.revisionOverride=${REV}" \
        -o /silo ./cmd/silo/ \
    && /silo --version 2>/dev/null || true

# =============================================================================
# Stage 2: runtime image (AIO: Silo + PostgreSQL + Redis + Meilisearch + s6).
# =============================================================================
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive
ENV PATH="/usr/lib/postgresql/18/bin:/app:$PATH"
ENV PORT=8090
# NOTE: DATABASE_URL / MEILI / PG credentials are generated and exported at
# runtime by the init script (persisted under /var/lib/silo). They are NOT baked
# into the image so no secret ends up in a public image layer.
ENV REDIS_URL=redis://127.0.0.1:6379
ENV S6_BEHAVIOUR_IF_STAGE2_FAILS=2

# 1. Install PostgreSQL 18, Redis, FFmpeg, libvips, GPU drivers, git, Node.js 20, and xz-utils
RUN apt-get update && apt-get install -y --no-install-recommends curl gnupg ca-certificates \
    && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/postgresql.gpg \
    && echo "deb http://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
    && curl -fsSL https://deb.nodesource.com/setup_20.x | bash - \
    && apt-get update && apt-get install -y --no-install-recommends \
    postgresql-18 \
    postgresql-18-pgvector \
    redis-server \
    ffmpeg \
    libvips42 \
    libvips-tools \
    intel-media-va-driver \
    mesa-va-drivers \
    git \
    nodejs \
    findutils \
    tar \
    xz-utils \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /root/.npm

# 2. Install s6-overlay v3.2.0.0
ADD https://github.com/just-containers/s6-overlay/releases/download/v3.2.0.0/s6-overlay-noarch.tar.xz /tmp
RUN tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz && rm -f /tmp/s6-overlay-noarch.tar.xz
ADD https://github.com/just-containers/s6-overlay/releases/download/v3.2.0.0/s6-overlay-x86_64.tar.xz /tmp
RUN tar -C / -Jxpf /tmp/s6-overlay-x86_64.tar.xz && rm -f /tmp/s6-overlay-x86_64.tar.xz

# 3. Install Meilisearch static binary
RUN curl -sL https://github.com/meilisearch/meilisearch/releases/download/v1.13.0/meilisearch-linux-amd64 -o /usr/local/bin/meilisearch \
    && chmod +x /usr/local/bin/meilisearch

# 4. Assemble Silo: runtime assets + jellyfin-ffmpeg from the official image,
#    but the PATCHED binary compiled in stage 1. The Live TV plugin requires the
#    real jellyfin-ffmpeg at /usr/lib/jellyfin-ffmpeg/ffmpeg, so copy it from the
#    official image rather than symlinking system ffmpeg.
COPY --from=silo-official / /silo-src/
RUN mkdir -p /app /usr/lib/jellyfin-ffmpeg \
    && if [ -d "/silo-src/app" ]; then cp -rn /silo-src/app/* /app/ 2>/dev/null || true; fi \
    && if [ -d "/silo-src/web" ]; then cp -rn /silo-src/web /app/ 2>/dev/null || true; fi \
    && if [ -d "/silo-src/usr/local/lib" ]; then cp -rn /silo-src/usr/local/lib/* /usr/local/lib/ 2>/dev/null || true; fi \
    # Copy the real jellyfin-ffmpeg (and its libs) from the official image.
    && if [ -d "/silo-src/usr/lib/jellyfin-ffmpeg" ]; then \
         cp -rn /silo-src/usr/lib/jellyfin-ffmpeg/* /usr/lib/jellyfin-ffmpeg/ 2>/dev/null || true; \
       fi \
    && rm -rf /silo-src /root/.npm \
    && ldconfig

# Install the patched silo binary (overrides any binary from the official image).
COPY --from=silo-build /silo /app/silo
RUN chmod +x /app/silo

# 5. Copy s6 service definitions and scripts from rootfs/
COPY rootfs/ /
RUN chmod +x /etc/cont-init.d/* /etc/services.d/*/run /etc/services.d/*/finish 2>/dev/null || true

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD curl -f http://localhost:8090/ || exit 1

# 8090 = Silo web/API, 8096 = Jellyfin-compat (Live TV bridge for Jellyfin apps),
# 7700 = Meilisearch.
EXPOSE 8090 8096 7700
ENTRYPOINT ["/init"]
