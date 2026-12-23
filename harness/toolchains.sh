#!/bin/bash
# Installs the pinned compilers in the Docker build. Each download must match its SHA-256.
set -euo pipefail
case "$(uname -m)" in
  x86_64)
    zig=x86_64 zig_sum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
    go=amd64 go_sum=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
    node=x64 node_sum=ca70e9e349de048b9522abb3adc05b3bd6f43c5ffd3ec57916c7da292f59f022
    bun=x64 bun_sum=94559b3b528995a49452f9f2404cec74f2efd7d06e0a000a8cd214b02c3666eb
    deno_sum=96da89ab0779d69b8448930e5ec04b0313577a0efc6a7ed401e3fb01c5e8cf15
    denort_sum=ee2f139cea2cbc496f5fcadf0b56319582a90b243313bbe20c0ecaa21bd3c579
    rustup_sum=dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13
    blood=x86_64 blood_sum=1ed9c1a22f26a5de04901a0cd2ac4e5dc86fc74dc1151231d30cc01f88a1b9c8 ;;
  aarch64)
    zig=aarch64 zig_sum=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
    go=arm64 go_sum=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb
    node=arm64 node_sum=7a6353f63eb3d04765004b4adf172616243e4522434635cb1d26288658b04ab5
    bun=aarch64 bun_sum=18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84
    deno_sum=30dea419548c4eb5c361b4fe4476332f65a8213518af757a316d1e902b413f44
    denort_sum=a5c2152f902449e5beebb20f5175b7d8a40cd7a5d7e8d9fe23a488e380a281ae
    rustup_sum=62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125
    blood=arm64 blood_sum=248d179c4d42c238a05ab8508b5de2c9ee32782290532274e8056393e46d1e90 ;;
  *) echo "Use an x86-64 or arm64 machine." >&2; exit 2 ;;
esac
triple=$(uname -m)-unknown-linux
cd "$(mktemp -d)"
get() { curl -fsSL --retry 3 -o "$1" "$3"; echo "$2  $1" | sha256sum -c --quiet -; }

get zig.txz "$zig_sum" "https://ziglang.org/download/0.17.1/zig-$zig-linux-0.17.1.tar.xz" & jobs="$!"
get go.tgz "$go_sum" "https://go.dev/dl/go1.27.5.linux-$go.tar.gz" & jobs="$jobs $!"
get node.txz "$node_sum" "https://nodejs.org/dist/v26.10.0/node-v26.10.0-linux-$node.tar.xz" & jobs="$jobs $!"
get bun.zip "$bun_sum" "https://github.com/oven-sh/bun/releases/download/bun-v1.4.5/bun-linux-$bun.zip" & jobs="$jobs $!"
get deno.zip "$deno_sum" "https://dl.deno.land/release/v2.9.9/deno-$triple-gnu.zip" & jobs="$jobs $!"
get denort.zip "$denort_sum" "https://dl.deno.land/release/v2.9.9/denort-$triple-gnu.zip" & jobs="$jobs $!"
get rustup-init "$rustup_sum" "https://static.rust-lang.org/rustup/archive/1.29.4/$triple-gnu/rustup-init" & jobs="$jobs $!"
get blood.tgz "$blood_sum" "https://github.com/anomalyco/blood/releases/download/v0.0.19/blood-0.0.19-linux-$blood.tar.gz" & jobs="$jobs $!"
for job in $jobs; do wait "$job"; done

mkdir -p /opt/zig /opt/node /opt/bun /opt/deno /root/.blood/toolchains/v0.0.19
tar -xJf zig.txz -C /opt/zig --strip-components=1
tar -xzf go.tgz -C /opt
tar -xJf node.txz -C /opt/node --strip-components=1
unzip -q -j bun.zip '*/bun' -d /opt/bun
unzip -q deno.zip -d /opt/deno
mv denort.zip /opt/denort.zip
tar -xzf blood.tgz -C /root/.blood/toolchains/v0.0.19
ln -s toolchains/v0.0.19 /root/.blood/default
chmod +x rustup-init
./rustup-init -y -q --profile minimal --default-toolchain 1.100.1 -t "$triple-musl" >/dev/null 2>&1
