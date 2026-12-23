#!/bin/bash
# Shows which clients accept a forged certificate. The owner of other.test signs a
# certificate for localhost, and a client must refuse it. The script changes the system
# certificate list, so it runs only inside a container:
#
#   docker run --rm oops-monitor-lab bash harness/forged-certificate.sh
set -eu
[ -e /.dockerenv ] || { echo "Run this script inside a container." >&2; exit 2; }
clients=$(realpath "${1:-out/part-two}")
work=$(mktemp -d)
cd "$work"
bundle=/etc/ssl/certs/ca-certificates.crt
cp "$bundle" system.crt

key() { openssl ecparam -name prime256v1 -genkey -noout -out "$1.key"; openssl req -new -key "$1.key" -subj "/CN=$2" -out "$1.csr"; }
sign() { openssl x509 -req -in "$1.csr" -CA "$2.pem" -CAkey "$2.key" -CAcreateserial -days 5 -extfile "$3" -out "$1.pem" 2>/dev/null; }
openssl ecparam -name prime256v1 -genkey -noout -out root.key
openssl req -x509 -new -key root.key -subj "/CN=Test Root" -days 5 -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" -out root.pem
key middle "Test Intermediate"; key good localhost; key leaf other.test; key forged localhost
printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n' > ca.ext
printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost\n' > local.ext
printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:other.test\n' > other.ext
sign middle root ca.ext; sign good middle local.ext; sign leaf root other.ext
sign forged leaf local.ext
cat good.pem middle.pem > good-chain.pem
cat forged.pem leaf.pem > forged-chain.pem

cat > server.mjs <<'J'
import fs from "node:fs";
import https from "node:https";
const answer = (req, res) => { req.resume(); req.on("end", () => res.end("ok")); };
for (const [port, name] of [[18443, "good"], [18444, "forged"]])
  https.createServer({ key: fs.readFileSync(`${name}.key`), cert: fs.readFileSync(`${name}-chain.pem`) }, answer).listen(port);
console.log("ready");
J
node server.mjs > server.log & server=$!
trap 'kill $server; cp "$work/system.crt" "$bundle"' EXIT
until grep -q ready server.log; do sleep 0.1; done

cat root.pem >> "$bundle"
export NODE_EXTRA_CA_CERTS=$work/root.pem DENO_CERT=$work/root.pem DENO_TLS_CA_STORE=system
answer() { if timeout 9 "$@" >/dev/null 2>&1; then echo accepts; else echo refuses; fi; }
printf '%-22s %-18s %s\n' client "good certificate" "forged certificate"
for id in zig rust-ring-webpki rust-ring-platform rust-awslc-platform go blood bun bun-aot deno sh-base node-base; do
  case $id in
    sh-base) run=(/bin/sh "$clients/oops-monitor-sh") ;;
    node-base) run=(node "$clients/oops-monitor.mjs") ;;
    *) run=("$clients/oops-monitor-$id"); [ -x "${run[0]}" ] || continue ;;
  esac
  good=$(answer "${run[@]}" ping --url https://localhost:18443/ping/test)
  forged=$(answer "${run[@]}" ping --url https://localhost:18444/ping/test)
  printf '%-22s %-18s %s\n' "$id" "$good" "$forged"
done
echo "rust-ring-webpki carries its own list, so it refuses both test certificates."
