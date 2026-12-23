from hashlib import sha256
from pathlib import Path
import argparse
import gzip
import io
import json
import struct
import tarfile
import zlib

NODE_ARCHIVE = "node-v26.10.0-linux-arm64.tar.xz"
NODE_SHA256 = "7a6353f63eb3d04765004b4adf172616243e4522434635cb1d26288658b04ab5"


def inspect_elf(data, static):
    assert data[:6] == b"\x7fELF\x02\x01" and struct.unpack_from("<H", data, 18)[0] == 183
    start = struct.unpack_from("<Q", data, 32)[0]
    stride, count = struct.unpack_from("<HH", data, 54)
    interp, needed = False, 0
    for i in range(count):
        offset = start + stride * i
        kind, _, pos, _, _, size = struct.unpack_from("<IIQQQQ", data, offset)
        if kind == 3:
            interp = True
        if kind == 2:
            for entry in range(pos, pos + size, 16):
                tag = struct.unpack_from("<Q", data, entry)[0]
                if tag == 0:
                    break
                needed += int(tag == 1)
    assert static == (not interp and not needed)
    return {"bytes": len(data), "sha256": sha256(data).hexdigest(), "interpreter": interp, "needed": needed}


def layer(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode='w', format=tarfile.USTAR_FORMAT) as tar:
        for name, payload in files:
            item = tarfile.TarInfo("usr/local/bin/" + name)
            item.size, item.mode = len(payload), 0o755
            tar.addfile(item, io.BytesIO(payload))
    packed = gzip.compress(output.getvalue(), compresslevel=6, mtime=0)
    assert gzip.decompress(packed) == output.getvalue()
    return {"gzipBytes": len(packed), "tarBytes": output.tell(), "sha256": sha256(packed).hexdigest()}


def summarize(source, archive):
    assert sha256(archive.read_bytes()).hexdigest() == NODE_SHA256, "Wrong Node archive"
    with tarfile.open(archive, mode="r:xz") as tar:
        node = tar.extractfile("node-v26.10.0-linux-arm64/bin/node").read()
    script = (source / "oops-monitor.mjs").read_bytes()
    files = {
        "zig": ("oops-monitor-zig", True),
        "rust": ("oops-monitor-rust-ring-platform", True),
        "go": ("oops-monitor-go", True),
        "bun": ("oops-monitor-bun", False),
        "bun-aot": ("oops-monitor-bun-aot", False),
        "deno": ("oops-monitor-deno", False),
    }
    builds = {}
    for lang, (name, is_static) in files.items():
        binary = (source / name).read_bytes()
        builds[lang] = {"file": name, "elf": inspect_elf(binary, is_static),
                        "layer": layer([("oops-monitor", binary)])}
    builds["node"] = {"archive": NODE_ARCHIVE, "archiveSha256": NODE_SHA256, "elf": inspect_elf(node, False),
                      "scriptSha256": sha256(script).hexdigest(),
                      "layer": layer([("node", node), ("oops-monitor", script)]),
                      "scriptOnly": layer([("oops-monitor", script)])}
    return {"platform": "linux/arm64", "format": "USTAR", "level": 6, "zlib": zlib.ZLIB_RUNTIME_VERSION, "builds": builds}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    data = summarize(args.source, args.archive)
    args.output.write_text(json.dumps(data, indent=2) + "\n")
    print({k: v["layer"]["gzipBytes"] for k, v in data["builds"].items()})
