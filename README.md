<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="https://assets.weship.work/oops-monitor/readme/lab-still-3d81f0e6.jpg">
    <img src="https://assets.weship.work/oops-monitor/readme/lab-81da778d.webp" width="100%" alt="A pixel-art lab at night. Eight small monitors stand on a shelf, named Zig, Rust, Blood, Go, Bun, Deno, Node and Shell. Each screen lights up when its heartbeat arrives, from 0.12 ms for Zig to 11.8 ms for Node. The Blood monitor drips blood. An inspector with a magnifying glass watches.">
  </picture>
</p>

<h1 align="center">oops-monitor-lab</h1>

<p align="center">
  <b>We wrote the same small program eight times.</b><br>
  Eight languages and runtimes, eleven builds, 66 checks for each, three machines, and every number we got.
</p>

<p align="center">
  <a href="#what-we-found">What we found</a> ·
  <a href="#run-it-yourself">Run it yourself</a> ·
  <a href="#the-checks">Checks</a> ·
  <a href="#the-clients">Clients</a> ·
  <a href="#our-results">Raw results</a> ·
  <a href="https://oops.weship.work/blog/written-in-blood">Written in Blood</a>
</p>

<p align="center"><sub>The screens above show real medians for one local ping on Linux x86. The scene is about 400 times slower than the clients.</sub></p>

The program is a heartbeat client: it runs a job and tells a server how the job ended. It is a good test for a language, because it is small but needs processes, signals, HTTP, TLS and careful error handling. The client that we develop for production is [oops-monitor](https://github.com/WeShipWork/oops-monitor). **Use the clients here for tests only.**

Two articles tell the story:

1. [How small can a heartbeat be?](https://oops.weship.work/blog/how-small-can-a-heartbeat-be)
2. [Written in Blood](https://oops.weship.work/blog/written-in-blood)

<img src=".github/readme/pulse-up.svg" width="100%" alt="">

## What we found

<!-- medians and 95% intervals from results/part-two/linux-x64: ping and wrapIdle in results.json, https in https-2.json -->
<picture>
  <source media="(max-width: 600px)" srcset=".github/readme/results-small.svg">
  <img src=".github/readme/results.svg" width="100%" alt="Median results on Linux x86. Local ping in ms: Zig 0.12, Rust 0.15, Blood 0.18, Go 0.59, Bun 1.48, Deno 10.1, Node 11.8, Shell 2.51. Public HTTPS check in ms: Zig 26.7, Rust 28.7, Blood 28.4, Go 39.2, Bun 35.6, Deno 62.2, Node 57.8, Shell 48.5. Memory while a job sleeps in MiB: Zig 0.38, Rust 0.75, Blood 0.89, Go 6.29, Bun 40.1, Deno 46.8, Node 46.8, Shell 1.82.">
</picture>

- **On your own machine, the language matters.** The slowest local ping takes 96 times as long as the fastest.
- **On the internet, it matters much less.** For a public HTTPS check, the slowest takes 2.3 times as long. The network takes most of the time.
- **While a job sleeps, memory is the cost.** A client can wait for hours, and it holds between 0.4 and 47 MiB.

<sub>Linux x86. The thin white lines are 95% intervals. Rust is our production pick, with `ring` and the system certificates. Your numbers will differ. Compare clients within one session, not between machines.</sub>

## Run it yourself

You need Docker, on x86-64 or arm64. The first build downloads the compilers and builds every client, so it takes a few minutes.

```sh
git clone https://github.com/WeShipWork/oops-monitor-lab
cd oops-monitor-lab
docker build -t oops-monitor-lab .
docker run --rm --cpus 4 -v "$PWD/output:/lab/output" oops-monitor-lab
```

This checks every tuned client, then runs the benchmarks. The results go to `output/`. All of it stays on your machine.

<details>
<summary><b>Run one part</b></summary>

<br>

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

</details>

<details>
<summary><b>Run it without Docker</b></summary>

<br>

Use this on macOS with Apple silicon. Install [mise](https://mise.jdx.dev), the Command Line Tools, CMake and [Blood 0.0.19](https://github.com/anomalyco/blood/releases/tag/v0.0.19).

```sh
mise install
mise exec -- ./build.sh part-two
mise exec -- node lab.mjs check
mise exec -- node lab.mjs bench
```

Name clients to build only those, for example `./build.sh part-two zig blood`.

</details>

<img src=".github/readme/pulse-down.svg" width="100%" alt="">

## The checks

A fast client that loses an error is useless. So each client must first survive this:

<!-- results/part-two/linux-x64/checks.json -->
<picture>
  <source media="(max-width: 600px)" srcset=".github/readme/checks-small.svg">
  <img src=".github/readme/checks.svg" width="100%" alt="66 squares for each of eleven clients. 724 of 726 are green. Two squares in the shell row are amber.">
</picture>

- **18 shared checks:** exit codes, signals, timeouts, redirects, secrets, message limits and proxies.
- **48 extra cases:** proxy rules, damaged and unfinished replies, redirects, compressed answers, closed input and output, large and binary error output. Two of them need `--public`.

**The two amber squares are curl.** Every other client in part two passes all of its checks. The shell client uses curl. The versions that we tested resolve a redirect to `#part` differently, and curl does not read a port in `NO_PROXY`. The report lists both as limits of curl.

<table>
<tr>
<td width="90"><img src=".github/readme/mono.png" width="68" alt="Mono, the inspector"></td>
<td><b>Mono, our inspector:</b> “Eleven clients told me that they were fine. I asked each of them 66 questions.”</td>
</tr>
</table>

<details>
<summary><b>What counts as a reply, and how part one did</b></summary>

<br>

A client counts a reply as soon as its status line and headers are complete. It does not wait for the body. It refuses a reply with a status line that breaks the HTTP/1.1 format, such as `HTTP/1.1 2000`.

In part one, the shell and Node.js scripts fail many checks, as the article describes. The other part-one clients pass the 18 shared checks, but each fails between one and six of the extra cases that we added later.

</details>

<img src=".github/readme/pulse-back.svg" width="100%" alt="">

## The clients

- `part-one/` has the clients as we first wrote them.
- `part-two/` has the same clients after tuning, plus Blood.

<!-- compiler versions from mise.toml and Dockerfile -->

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

> [!WARNING]
> **Blood is pre-alpha.** Its README says that its crypto and TLS "are unaudited" and adds: "Do not use them in production."

<details>
<summary><b>The certificate shortcut in the Blood client</b></summary>

<br>

**The Blood client has a shortcut for the benchmark.** On macOS, it reads the system certificate files directly, which saves about 100 ms in each new process. It uses them only when they have the exact layout that it knows, from the first byte to the last. If anything differs, or if a certificate is refused, it uses Blood's standard call, `tls.TrustStore.system()`. A real product should use the standard call from the start. The code is in `part-two/blood/roots.blood`.

</details>

<details>
<summary><b>The Bun canary</b></summary>

<br>

**Bun canary:** its download changes often, and the exact build that we used is no longer there. The lab skips this client unless you ask for it. In Docker, add `--build-arg BUN_CANARY=1` to use the current canary. Without Docker, set `BUN_CANARY` to the path of a canary. A newer canary can give other numbers, or fail to build.

</details>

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

<details>
<summary><b>Notes on these files</b></summary>

<br>

- **HTTPS:** we ran it twice after the other tests, one machine at a time. The article uses `https-2.json`.
- **Before and after:** the `before-after` files compare the first clients with the current ones in one session.
- **Files:** `SHA256SUMS` has the hashes of the files that we measured. Paths and linkers change some of them, so your files can differ by a few kilobytes.
- **Paths:** we replaced the folder names of our machines in these files. We changed nothing else.
- **First Blood client:** we kept its results, but not its source.
- **Deno:** it keeps compiled code in a cache file that its first run makes. Before each session, the lab deletes that file and sends three pings, so that Deno can fill it.

</details>

## Corrections

**Did we treat a language unfairly? Prove it, and we will change the numbers.** Open an issue or a pull request. A change must pass every check in `part-two`. We keep `part-one` as it was.

<p align="center"><sub>Made at night by <a href="https://oops.weship.work">WeShipWork</a>. <a href="LICENSE">MIT License</a>.</sub></p>
