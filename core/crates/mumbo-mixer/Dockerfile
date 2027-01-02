# syntax=docker/dockerfile:1

# Build context is the repository root (matching server/Dockerfile):
#   docker build -f core/crates/mumbo-mixer/Dockerfile -t mumbo-mixer:dev .
#
# Pinned Rust toolchain tag (satisfies core/Cargo.lock MSRV >= 1.89; never use :latest).
FROM rust:1.92-bookworm AS builder

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        clang \
        g++ \
        libglib2.0-dev \
        pkg-config \
    && rm -rf /var/lib/apt/lists/*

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
