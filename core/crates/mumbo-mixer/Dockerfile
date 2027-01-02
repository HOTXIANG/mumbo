# syntax=docker/dockerfile:1

# Build context is the repository root (matching server/Dockerfile):
#   docker build -f core/crates/mumbo-mixer/Dockerfile -t mumbo-mixer:dev .
#
# Pinned Rust toolchain tag (satisfies core/Cargo.lock MSRV >= 1.89; never use :latest).
FROM rust:1.92-bookworm AS builder

# Install clang-21 (required by core/vendor/webrtc-sys/build.rs for Chromium's
# hermetic libc++ on Linux, matching .github/workflows/release.yml) plus GLib
# headers and pkg-config.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        gnupg \
        libglib2.0-dev \
        pkg-config \
    && install -m 0755 -d /usr/share/keyrings \
    && curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key \
        | gpg --dearmor --yes -o /usr/share/keyrings/llvm-archive-keyring.gpg \
    && chmod a+r /usr/share/keyrings/llvm-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/llvm-archive-keyring.gpg] https://apt.llvm.org/bookworm/ llvm-toolchain-bookworm-21 main" \
        > /etc/apt/sources.list.d/llvm-21.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends clang-21 \
    && clang-21 --version \
    && clang++-21 --version \
    && rm -rf /var/lib/apt/lists/*

ENV CC=clang-21 \
    CXX=clang++-21

WORKDIR /src

# Copy the full Rust workspace including core/vendor/ (required by
# [patch.crates-io] webrtc-sys = { path = "vendor/webrtc-sys" }).
COPY core/ ./core/

WORKDIR /src/core
RUN cargo build --release --locked -p mumbo-mixer --features livekit --bin mumbo-mixer

# Slim Debian runtime stage with CA roots and non-root execution.
# No secrets, tokens, or credentials are baked into this image.
FROM debian:bookworm-slim AS runtime

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin mumbo

COPY --from=builder /src/core/target/release/mumbo-mixer /usr/local/bin/mumbo-mixer

USER 10001:10001
ENTRYPOINT ["/usr/local/bin/mumbo-mixer"]
