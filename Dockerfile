# Multi-stage Dockerfile for Prospero
# Stage 1: Build with Swift 6.4 on Ubuntu 24.04 (Noble)
# Stage 2: Slim runtime with just the binary and resource bundles
#
# Modeled on Life Balance's Dockerfile.

# ── Build stage ──────────────────────────────────────────────────────────────

# Pinned to a patch release: 6.4.0's static stdlib fails to link Foundation's
# ICU symbols, and a local swift:6.4-noble can be a stale 6.4.0 download.
FROM swift:6.4.2-noble AS builder

# TARGETARCH is automatically provided by BuildKit when using --platform.
# We use it for architecture-specific cache IDs so AMD64 and ARM64 builds
# don't step on each other's cache.
ARG TARGETARCH

# SKIP_TESTS can be "true" for multi-platform production builds where the
# test pass has already happened on the dev machine (tests aren't native
# to every platform we emit).
ARG SKIP_TESTS=false

# APP_VERSION is passed by scripts/build-production-image.sh from the
# newTag field in k8s/overlays/prod/kustomization.yaml, so the built
# binary is stamped with the version it ships as.
ARG APP_VERSION=dev

WORKDIR /app

# Resolve dependencies first — this layer only rebuilds when manifests change.
COPY Package.swift Package.resolved ./
RUN --mount=type=cache,target=/root/.swiftpm,id=prospero-swiftpm-${TARGETARCH} \
    --mount=type=cache,target=/app/.build,id=prospero-build-${TARGETARCH} \
    swift package resolve

# Copy sources and tests.
COPY Sources/ ./Sources/
COPY Tests/ ./Tests/

# Run tests in debug on the build platform only. All Prospero tests are
# hermetic (no external services) so this catches Linux-specific issues.
RUN --mount=type=cache,target=/root/.swiftpm,id=prospero-swiftpm-${TARGETARCH} \
    --mount=type=cache,target=/app/.build,id=prospero-build-${TARGETARCH} \
    if [ "$SKIP_TESTS" != "true" ]; then swift test; fi

# Release build with static stdlib linking. Binary + resource bundles are
# copied out of the cache mount into /tmp so they survive into the runtime
# stage (cache mounts are not part of the layer).
#
# Ask SwiftPM for the products directory rather than searching for it: Swift
# 6.4's swift-build moved it to .build/out/Products/Release-linux-<arch>.
# Resource bundles are *.bundle under 6.4 and *.resources before it; match
# both, and fail the build if none are found, because a missing bundle
# otherwise builds fine and ships an image without its static files.
RUN --mount=type=cache,target=/root/.swiftpm,id=prospero-swiftpm-${TARGETARCH} \
    --mount=type=cache,target=/app/.build,id=prospero-build-${TARGETARCH} \
    set -e && \
    swift build -c release --product Prospero --static-swift-stdlib && \
    RELEASE_DIR=$(swift build -c release --static-swift-stdlib --show-bin-path) && \
    if [ ! -f "$RELEASE_DIR/Prospero" ]; then \
        echo "ERROR: Release binary not found in $RELEASE_DIR" && exit 1; \
    fi && \
    mkdir -p /tmp/build-output /tmp/resources && \
    cp "$RELEASE_DIR/Prospero" /tmp/build-output/Prospero && \
    find "$RELEASE_DIR" -maxdepth 1 -type d \( -name "*.bundle" -o -name "*.resources" \) \
        -exec cp -r {} /tmp/resources/ \; && \
    if [ -z "$(ls -A /tmp/resources)" ]; then \
        echo "ERROR: no resource bundles found in $RELEASE_DIR" && exit 1; \
    fi && \
    echo "Binary:" && ls -l /tmp/build-output/Prospero && \
    echo "Resources:" && ls /tmp/resources/

# ── Runtime stage ────────────────────────────────────────────────────────────

# Named so the build scripts can pass --no-cache-filter runtime: otherwise a
# rebuild reuses the cached apt layer below and ships the same vulnerable
# packages it was meant to replace.
FROM ubuntu:24.04 AS runtime

ARG APP_VERSION=dev
ENV APP_VERSION=$APP_VERSION

LABEL org.opencontainers.image.vendor="Llamagraphics, Inc."
LABEL org.opencontainers.image.title="Prospero"
LABEL org.opencontainers.image.description="Reverse weather forecaster"

# Upgrade first: packages already in the base image (libzstd1, libc6, ...)
# aren't touched by install, so they'd otherwise stay at the base image's
# versions however new the security pocket is.
RUN apt-get update && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
    ca-certificates \
    libcurl4 \
    libxml2 \
    tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/America/New_York /etc/localtime \
    && echo "America/New_York" > /etc/timezone

ENV TZ=America/New_York

# Copy Swift runtime libraries from the build stage so we don't need the
# full Swift image at runtime.
COPY --from=builder /usr/lib/swift/linux/ /usr/lib/swift/linux/

COPY --from=builder /tmp/build-output/Prospero /app/Prospero

# On Linux, Swift looks for resource bundles (.bundle in 6.4, .resources
# before) next to the executable.
COPY --from=builder /tmp/resources/ /app/

RUN useradd --create-home --shell /bin/bash app
WORKDIR /app
USER app

EXPOSE 8080

ENTRYPOINT ["./Prospero"]
CMD ["serve", "--hostname", "0.0.0.0", "--port", "8080"]
