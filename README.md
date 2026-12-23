# oops-monitor-lab

The same small heartbeat client in eight languages, with the checks and benchmarks that compare them. It has the code and results behind two articles:

1. [How small can a heartbeat be?](https://oops.weship.work/blog/how-small-can-a-heartbeat-be)
2. [Written in Blood](https://oops.weship.work/blog/written-in-blood)

The client that we develop for production is in [oops-monitor](https://github.com/WeShipWork/oops-monitor). **Use the clients here for tests only.**

## Run it

You need Docker, on x86-64 or arm64. The first build downloads the compilers and builds every client, so it takes a few minutes.

```sh
docker build -t oops-monitor-lab .
docker run --rm --cpus 4 -v "$PWD/output:/lab/output" oops-monitor-lab
```

This checks every tuned client, then runs the benchmarks. The results go to `output/`. All of it stays on your machine.

Run one part:

```sh
# The behavior checks for the clients of either article
docker run --rm oops-monitor-lab node lab.mjs check part-one

# Some clients and some tests
docker run --rm oops-monitor-lab node lab.mjs bench --clients zig,blood,rust-ring-platform --only startup,ping

# Before and after tuning, in one session
docker run --rm oops-monitor-lab node lab.mjs compare

# Which clients accept a forged certificate?
docker run --rm oops-monitor-lab bash harness/forged-certificate.sh
```

Add `--public` to `check` or `bench` to test HTTPS too. That sends requests to `https://oops.weship.work/healthz`. Please do not run it in a loop.

### Without Docker

Use this on macOS with Apple silicon. Install [mise](https://mise.jdx.dev), the Command Line Tools, CMake and [Blood 0.0.19](https://github.com/anomalyco/blood/releases/tag/v0.0.19).

```sh
mise install
mise exec -- ./build.sh part-two
mise exec -- node lab.mjs check
mise exec -- node lab.mjs bench
```

Name clients to build only those, for example `./build.sh part-two zig blood`.

## The clients

| Client | Compiler | Notes |
| --- | --- | --- |
| `zig` | Zig 0.17.1 | |
| `rust-ring-webpki` | Rust 1.100.1 | `ring`, included certificate list |
| `rust-ring-platform` | Rust 1.100.1 | `ring`, system certificates |
| `rust-awslc-platform` | Rust 1.100.1 | `aws-lc-rs`, system certificates |
| `go` | Go 1.27.5 | |
| `blood` | Blood 0.0.19 | Part two only |
| `bun` | Bun 1.4.5 | |
| `bun-aot` | Bun 1.5.0 canary, `e635d258c` | Optional, see below |
| `deno` | Deno 2.9.9 | |
| `sh-base` | POSIX shell and curl | |
| `node-base` | Node.js 26.10.0 | |

- `part-one/` has the clients as we first wrote them.
- `part-two/` has the same clients after tuning, plus Blood.

**Blood is pre-alpha.** Its README says that its crypto and TLS "are unaudited" and adds: "Do not use them in production."

**The Blood client has a shortcut for the benchmark.** On macOS, it reads the system certificate files directly, which saves about 100 ms in each new process. It uses them only when they have the exact layout that it knows, from the first byte to the last. If anything differs, or if a certificate is refused, it uses Blood's standard call, `tls.TrustStore.system()`. A real product should use the standard call from the start. The code is in `part-two/blood/roots.blood`.

**Bun canary:** its download changes often, and the exact build that we used is no longer there. The lab skips this client unless you ask for it. In Docker, add `--build-arg BUN_CANARY=1` to use the current canary. Without Docker, set `BUN_CANARY` to the path of a canary. A newer canary can give other numbers, or fail to build.

## The checks

- **18 shared checks:** exit codes, signals, timeouts, redirects, secrets, message limits and proxies.
- **48 extra cases:** proxy rules, damaged and unfinished replies, redirects, compressed answers, closed input and output, large and binary error output. Two of them need `--public`.

Every client in part two passes all of them, except the shell client. Two cases there depend on curl: the versions of curl that we tested resolve a redirect to `#part` differently, and curl does not read a port in `NO_PROXY`. The report lists them as limits of curl.

A client counts a reply as soon as its status line and headers are complete. It does not wait for the body. It refuses a reply with a status line that breaks the HTTP/1.1 format, such as `HTTP/1.1 2000`.

In part one, the shell and Node.js scripts fail many checks, as the article describes. The other part-one clients pass the 18 shared checks, but each fails between one and six of the extra cases that we added later.

## The benchmarks

| Test | What it measures | Runs kept |
| --- | --- | --- |
| `startup` | `--version` | 40 |
| `firstExec` | The first start of a fresh copy | 9 |
| `ping` | One heartbeat to a local server | 40 |
| `until` | A service that is ready on the fourth check | 15 |
| `wrapIdle` | A job that sleeps for 2 seconds | 4 |
| `wrapNoisy5m` | A job that writes 5 MiB of errors | 10 |
| `https` | One public HTTPS check, then a local heartbeat | 15 |

`harness/bench` runs the clients one at a time in a new random order each round. `harness/runner.c` starts each one and reads its time and memory from the kernel. Results have medians and 95% bootstrap intervals. We call two results a tie when their intervals overlap.

## Our results

| Folder | Machine |
| --- | --- |
| `results/part-two/linux-x64` | Debian 12 container, AMD Ryzen 7 9800X3D |
| `results/part-two/linux-arm64` | Debian 12 container on an Apple M5 Pro |
| `results/part-two/macos-arm64` | macOS 27.2.1, Apple M5 Pro |
| `results/part-two/first-run` | All clients before tuning, with our first Blood client |
| `results/part-one` | The first article |

- **HTTPS:** we ran it twice after the other tests, one machine at a time. The article uses `https-2.json`.
- **Before and after:** the `before-after` files compare the first clients with the current ones in one session.
- **Files:** `SHA256SUMS` has the hashes of the files that we measured. Paths and linkers change some of them, so your files can differ by a few kilobytes.
- **Paths:** we replaced the folder names of our machines in these files. We changed nothing else.
- **First Blood client:** we kept its results, but not its source.
- **Deno:** it keeps compiled code in a cache file that its first run makes. Before each session, the lab deletes that file and sends three pings, so that Deno can fill it.

Your numbers will differ. Compare clients within one session, not between machines.

## Corrections

Did we treat a language unfairly? Open an issue or a pull request. A change must pass every check in `part-two`. We keep `part-one` as it was.

## License

[MIT](LICENSE)
