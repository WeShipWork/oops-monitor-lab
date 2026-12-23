# syntax=docker/dockerfile:1
# Builds every client of both articles, then runs the checks and the benchmarks on Debian 12.
# Works on x86-64 and arm64. See README.md.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS build
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
RUN apt-get update -qq \
  && apt-get install -y -qq --no-install-recommends binutils ca-certificates clang-19 cmake curl g++ git lld-19 make musl-tools unzip xz-utils >/dev/null \
  && rm -rf /var/lib/apt/lists/*
COPY harness/toolchains.sh /tmp/toolchains.sh
RUN bash /tmp/toolchains.sh
ENV PATH=/root/.blood/default:/root/.cargo/bin:/opt/zig:/opt/go/bin:/opt/bun:/opt/deno:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  BLOOD_CC=clang-19 DENORT_ARCHIVE=/opt/denort.zip RUSTUP_TOOLCHAIN=1.100.1
WORKDIR /lab
COPY build.sh ./
COPY harness ./harness
COPY part-one ./part-one
COPY part-two ./part-two
# Pass --build-arg BUN_CANARY=1 to add the Bun AOT build. It downloads the current Bun canary.
ARG BUN_CANARY=
RUN if [ -n "$BUN_CANARY" ]; then \
    arch=$(uname -m); [ "$arch" = x86_64 ] && arch=x64; \
    curl -fsSL -o /tmp/canary.zip "https://github.com/oven-sh/bun/releases/download/canary/bun-linux-$arch.zip"; \
    unzip -q -j /tmp/canary.zip '*/bun' -d /opt/bun-canary; \
  fi
RUN [ -x /opt/bun-canary/bun ] && export BUN_CANARY=/opt/bun-canary/bun || unset BUN_CANARY; \
  ./build.sh part-two && ./build.sh part-one

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update -qq \
  && apt-get install -y -qq --no-install-recommends ca-certificates curl libatomic1 openssl >/dev/null \
  && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/node/bin/node /usr/local/bin/node
WORKDIR /lab
COPY lab.mjs ./
COPY harness ./harness
COPY --from=build /lab/out ./out
CMD ["bash", "-c", "node lab.mjs check && node lab.mjs bench"]
