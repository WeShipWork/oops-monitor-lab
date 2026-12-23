#!/bin/bash
# Builds the clients of one article into out/<set>.
#
#   ./build.sh part-two              every client
#   ./build.sh part-one zig go       only these clients
set -euo pipefail
cd "$(dirname "$0")"
root=$PWD
set_name=${1:-part-two}
[ $# -gt 0 ] && shift
[ "$set_name" = part-one ] || [ "$set_name" = part-two ] || { echo "Choose part-one or part-two." >&2; exit 2; }
clients=("$@")
[ ${#clients[@]} -gt 0 ] || clients=(zig rust-ring-webpki rust-ring-platform rust-awslc-platform go blood bun bun-aot deno sh-base node-base)
src=$root/$set_name
out=$root/out/$set_name
tools=$root/out/tools
mkdir -p "$out" "$tools"
work=$(mktemp -d /tmp/oops-lab.XXXXXX)
trap 'rm -rf "$work"' EXIT

os=$(uname -s)
arch=$(uname -m)
[ "$arch" = arm64 ] && arch=aarch64
musl=$arch-unknown-linux-musl
tuned() { [ "$set_name" = part-two ]; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# macOS stops a program whose signature no longer matches the file.
sign() { [ "$os" != Darwin ] || codesign -f -s - "$1"; }

build_tools() {
  [ "$tools/bench" -nt harness/bench/main.go ] && [ "$tools/runner" -nt harness/runner.c ] && return
  if [ "$os" = Linux ]; then
    zig cc -target "$arch-linux-musl" -O2 -static harness/runner.c -o "$tools/runner"
  else
    cc -O2 harness/runner.c -o "$tools/runner"
  fi
  (cd harness/bench && CGO_ENABLED=0 go build -buildvcs=false -o "$tools/bench" .)
}

build_zig() {
  local flags=(-O ReleaseSmall -fstrip --cache-dir "$work/zig" "-femit-bin=$out/oops-monitor-zig")
  [ "$os" = Linux ] && flags+=(-target "$arch-linux-musl")
  if tuned; then
    flags+=(-lc -fsingle-threaded)
    [ "$os" = Linux ] && flags+=(-static)
  fi
  (cd "$src/zig" && zig build-exe main.zig "${flags[@]}")
}

build_go() {
  if tuned && [ "$os" = Darwin ]; then
    (cd "$src/go" && MACOSX_DEPLOYMENT_TARGET=15.0 CGO_ENABLED=1 go build -tags osusergo -buildvcs=false -trimpath \
      -ldflags='-s -w -linkmode=external -extldflags "-Wl,-delay_framework,Security -Wl,-delay_framework,CoreFoundation -Wl,-dead_strip_dylibs"' \
      -o "$out/oops-monitor-go" .)
  else
    (cd "$src/go" && CGO_ENABLED=0 go build -buildvcs=false -trimpath -ldflags='-s -w' -o "$out/oops-monitor-go" .)
  fi
}

build_rust() {
  local id=$1 features=$2 dest=$work/$1 flags=""
  local args=(build -q --target-dir "$dest" --manifest-path "$src/rust/Cargo.toml" --locked --release --no-default-features --features "$features")
  if [ "$os" = Linux ]; then
    local name upper
    name=$(echo "$musl" | tr - _)
    upper=$(echo "$name" | tr '[:lower:]' '[:upper:]')
    flags="-Ctarget-feature=+crt-static"
    tuned && flags="$flags -Crelocation-model=static"
    env "CC_$name=musl-gcc" "CARGO_TARGET_${upper}_LINKER=musl-gcc" "CARGO_TARGET_${upper}_RUSTFLAGS=$flags" \
      cargo "${args[@]}" --target "$musl"
    cp "$dest/$musl/release/oops-monitor" "$out/oops-monitor-$id"
    return
  fi
  local minimum=11.0
  if tuned; then
    flags="-Clink-arg=-Wl,-dead_strip_dylibs"
    case $features in *platform*)
      minimum=15.0
      flags="$flags -Clink-arg=-Wl,-delay_framework,Security -Clink-arg=-Wl,-delay_framework,CoreFoundation" ;;
    esac
  fi
  MACOSX_DEPLOYMENT_TARGET=$minimum RUSTFLAGS=$flags DYLD_FALLBACK_LIBRARY_PATH="$(rustc --print sysroot)/lib" cargo "${args[@]}"
  cp "$dest/release/oops-monitor" "$out/oops-monitor-$id"
}

build_blood() {
  tuned || { echo "skip blood: part one has no Blood client"; return; }
  mkdir "$work/blood"
  cp "$src"/blood/* "$work/blood/"
  local flags=(--opt z --lto full -o om)
  [ "$os" = Linux ] && flags+=(--target "$musl")
  (cd "$work/blood" && blood pkg fetch && blood build "${flags[@]}" && strip om && sign om) >"$work/blood.log" 2>&1 || { cat "$work/blood.log" >&2; return 1; }
  cp "$work/blood/om" "$out/oops-monitor-blood"
}

build_bun() {
  mkdir -p "$work/bun"
  cp "$src"/bun/* "$work/bun/"
  (cd "$work/bun" && bun build main.ts --compile --minify --bytecode --no-compile-autoload-dotenv --no-compile-autoload-bunfig \
    --no-compile-autoload-tsconfig --no-compile-autoload-package-json --outfile "$out/oops-monitor-bun" >/dev/null)
}

build_bun_aot() {
  if [ -z "${BUN_CANARY:-}" ]; then
    echo "skip bun-aot: set BUN_CANARY to a Bun 1.5.0 canary (see README.md)"
    return
  fi
  local revision
  revision=$("$BUN_CANARY" --revision)
  [ "$revision" = "1.5.0-canary.1+e635d258c" ] || echo "note: BUN_CANARY is $revision, but the articles used e635d258c"
  mkdir -p "$work/bun-aot"
  cp "$src"/bun/* "$work/bun-aot/"
  (cd "$work/bun-aot" && "$BUN_CANARY" build-aot.ts "$out/oops-monitor-bun-aot") >"$work/aot.log" 2>&1 || { cat "$work/aot.log" >&2; return 1; }
}

build_deno() {
  local target digest
  case "$os-$arch" in
    Darwin-aarch64) target=aarch64-apple-darwin digest=34cc754f8a396547a648637046adb25cea9208bff7b27a311ad54a0e3373cadc ;;
    Linux-aarch64) target=aarch64-unknown-linux-gnu digest=a5c2152f902449e5beebb20f5175b7d8a40cd7a5d7e8d9fe23a488e380a281ae ;;
    Linux-x86_64) target=x86_64-unknown-linux-gnu digest=ee2f139cea2cbc496f5fcadf0b56319582a90b243313bbe20c0ecaa21bd3c579 ;;
  esac
  mkdir "$work/deno"
  cp "$src/deno/main.ts" "$work/deno/"
  local archive=${DENORT_ARCHIVE:-$work/denort.zip}
  [ -n "${DENORT_ARCHIVE:-}" ] || curl -fsSL --retry 3 "https://dl.deno.land/release/v2.9.9/denort-$target.zip" -o "$archive"
  [ "$(sha "$archive")" = "$digest" ] || { echo "The denort archive has the wrong SHA-256." >&2; return 1; }
  unzip -p "$archive" denort >"$work/denort"
  [ "$os" = Linux ] && strip --strip-all "$work/denort"
  (cd "$work/deno" && DENORT_BIN="$work/denort" deno compile -q --no-config --no-npm --no-check --no-remote --cached-only \
    --allow-env --allow-net --allow-run --v8-flags=--single-threaded,--lite-mode --output "$out/oops-monitor-deno" main.ts)
}

echo "tools"
build_tools
for id in "${clients[@]}"; do
  echo "$set_name $id"
  case $id in
    zig) build_zig ;;
    go) build_go ;;
    blood) build_blood ;;
    bun) build_bun ;;
    bun-aot) build_bun_aot ;;
    deno) build_deno ;;
    rust-ring-webpki) build_rust "$id" ring,webpki-roots ;;
    rust-ring-platform) build_rust "$id" ring,platform-verifier ;;
    rust-awslc-platform)
      if tuned; then export AWS_LC_SYS_NO_JITTER_ENTROPY=1; fi
      build_rust "$id" awslc,platform-verifier ;;
    sh-base) cp "$src/sh/oops-monitor-sh" "$out/" ;;
    node-base) cp "$src/node/oops-monitor.mjs" "$out/" ;;
    *) echo "Unknown client: $id" >&2; exit 2 ;;
  esac
done
ls -l "$out"
