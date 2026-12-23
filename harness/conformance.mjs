import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const ROOT = fs.mkdtempSync(path.join(os.tmpdir(), "oops-monitor-checks-"));

const [id, output, cmd, ...pre] = process.argv.slice(2);
if (!cmd) {
  console.error("usage: node conformance.mjs <client id> <result file> <command> [script]");
  process.exit(2);
}
const CONTENDERS = [[id, { cmd: path.resolve(cmd), pre }]];

const pings = new Map();
const proxied = [];
const redirectedTargets = [];
const rawPaths = [];
const readyCountdown = new Map();

const server = http.createServer((req, res) => {
  if (req.url.startsWith("http://")) {
    proxied.push(`${req.method} ${req.url}`);
  }
  const key = req.url.replace(/^http:\/\/[^/]+/u, "");
  rawPaths.push(key);

  if (key.startsWith("/ready/")) {
    const left = readyCountdown.get(key) ?? 0;
    if (left > 0) {
      readyCountdown.set(key, left - 1);
      res.writeHead(503).end("warming");
      return;
    }
    res.writeHead(200).end("ok");
    return;
  }

  if (key.startsWith("/slow-ready/")) {
    setTimeout(() => {
      res.writeHead(200).end("late-ok");
    }, 220);
    return;
  }

  if (key.startsWith("/redir/")) {
    res.writeHead(307, { Location: `http://127.0.0.1:${REDIR_PORT}/stolen` }).end();
    return;
  }

  let body = "";
  req.setEncoding("utf8");
  req.on("data", (d) => (body += d));
  req.on("end", () => {
    let parsed = null;
    let jsonError = null;
    try {
      parsed = JSON.parse(body);
    } catch (e) {
      jsonError = e.message;
    }
    pings.set(key, { body, parsed, jsonError, at: performance.now() });
    res.writeHead(jsonError ? 400 : 200, { "content-type": "application/json" }).end("{}");
  });
});

server.on("connect", (req, sock, head) => {
  proxied.push(`CONNECT ${req.url}`);
  const up = net.connect(PORT, "127.0.0.1", () => {
    sock.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    up.write(head);
    up.pipe(sock);
    sock.pipe(up);
  });
  up.on("error", () => sock.destroy());
  sock.on("error", () => up.destroy());
});

await new Promise((r) => server.listen(0, "127.0.0.1", r));
const PORT = server.address().port;

const redirServer = http.createServer((req, res) => {
  redirectedTargets.push(req.url);
  res.writeHead(200).end("{}");
});
await new Promise((r) => redirServer.listen(0, "127.0.0.1", r));
const REDIR_PORT = redirServer.address().port;

const hangSockets = [];
const hang = net.createServer((s) => {
  s.on("error", () => {});
  hangSockets.push(s);
});
await new Promise((r) => hang.listen(0, "127.0.0.1", r));
const HANG = hang.address().port;

const base = `http://127.0.0.1:${PORT}`;

const run = (c, args, { env = {}, killAfterMs = 8000, signalAt = null, probe = null } = {}) =>
  new Promise((resolve) => {
    const t0 = performance.now();
    const child = spawn(c.cmd, [...c.pre, ...args], {
      env: { ...process.env, ...env },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    let firstStderrMs = null;
    child.stdout.on("data", (d) => (stdout += d.toString("utf8")));
    child.stderr.on("data", (d) => {
      if (firstStderrMs === null) firstStderrMs = performance.now() - t0;
      stderr += d.toString("utf8");
    });
    const killer = setTimeout(() => child.kill("SIGKILL"), killAfterMs);
    if (signalAt) setTimeout(() => child.kill(signalAt.signal), signalAt.ms);
    let probed = null;
    if (probe) setTimeout(() => (probed = probe.fn()), probe.ms);
    let exitMs = null;
    child.on("exit", () => (exitMs = performance.now() - t0));
    child.on("close", (code, signal) => {
      clearTimeout(killer);
      resolve({
        code,
        signal,
        wallMs: exitMs ?? performance.now() - t0,
        t0,
        stdout,
        stderr,
        firstStderrMs,
        probed,
      });
    });
  });

const alive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

const TESTS = [
  {
    id: "tailKeepsLastLine",
    async run(c, k) {
      const script =
        'i=0; while [ $i -lt 60 ]; do echo "noise line $i padding padding padding" >&2; i=$((i+1)); done; echo FINAL-ERROR-LINE >&2; exit 3';
      const r = await run(c, ["wrap", "--url", `${base}/ping/${k}`, "--", "/bin/sh", "-c", script]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 3 && Boolean(p?.parsed?.msg?.includes("FINAL-ERROR-LINE")) && Buffer.byteLength(p?.parsed?.msg ?? "", "utf8") <= 512,
        detail: `exit=${r.code} len=${Buffer.byteLength(p?.parsed?.msg ?? "", "utf8")} tail=${JSON.stringify(p?.parsed?.msg?.slice(-30) ?? null)}`,
      };
    },
  },
  {
    id: "utf8At512",
    async run(c, k) {
      const msg = `${"a".repeat(511)}🔥tail`;
      const r = await run(c, ["ping", "--url", `${base}/ping/${k}`, "--msg", msg]);
      const p = pings.get(`/ping/${k}`);
      const okUtf8 = p?.parsed?.msg && !p.parsed.msg.includes("\ufffd") && Buffer.byteLength(p.parsed.msg, "utf8") <= 512;
      return {
        pass: r.code === 0 && Boolean(okUtf8),
        detail: `exit=${r.code} sig=${r.signal} len=${Buffer.byteLength(p?.parsed?.msg ?? "", "utf8")}`,
      };
    },
  },
  {
    id: "grandchildHoldsStderr",
    async run(c, k) {
      const r = await run(c, ["wrap", "--url", `${base}/ping/${k}`, "--", "/bin/sh", "-c", "sleep 3 & exit 4"]);
      const p = pings.get(`/ping/${k}`);
      const reportMs = p ? p.at - r.t0 : null;
      return {
        pass: r.code === 4 && reportMs !== null && reportMs < 1500,
        detail: `exit=${r.code} wall=${Math.round(r.wallMs)}ms hb=${reportMs === null ? "never" : `${Math.round(reportMs)}ms`}`,
      };
    },
  },
  {
    id: "childSignalExitCode",
    async run(c, k) {
      const r = await run(c, ["wrap", "--url", `${base}/ping/${k}`, "--", "/bin/sh", "-c", "kill -TERM $$"]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 143 && p?.parsed?.status === "down",
        detail: `exit=${r.code} msg=${JSON.stringify(p?.parsed?.msg ?? null)}`,
      };
    },
  },
  {
    id: "sigtermForwarded",
    async run(c, k) {
      const pidFile = path.join(ROOT, `.pid-${k}`);
      fs.rmSync(pidFile, { force: true });
      const r = await run(
        c,
        ["wrap", "--url", `${base}/ping/${k}`, "--", "/bin/sh", "-c", `echo $$ > ${pidFile}; exec sleep 4`],
        {
          signalAt: { ms: 300, signal: "SIGTERM" },
          probe: {
            ms: 850,
            fn: () => {
              const childPid = Number(fs.existsSync(pidFile) ? fs.readFileSync(pidFile, "utf8") : 0);
              const orphan = childPid > 0 && alive(childPid);
              if (orphan) process.kill(childPid, "SIGKILL");
              return orphan;
            },
          },
        }
      );
      const orphan = r.probed === true;
      fs.rmSync(pidFile, { force: true });
      const p = pings.get(`/ping/${k}`);
      return {
        pass: !orphan && p?.parsed?.status === "down",
        detail: `exit=${r.code ?? r.signal} orphan=${orphan} hb=${p?.parsed?.status ?? "none"}`,
      };
    },
  },
  {
    id: "stderrStreamsLive",
    async run(c, k) {
      const r = await run(c, ["wrap", "--url", `${base}/ping/${k}`, "--", "/bin/sh", "-c", "echo early >&2; sleep 1; exit 0"]);
      return {
        pass: r.firstStderrMs !== null && r.firstStderrMs < 400,
        detail: `firstStderr=${r.firstStderrMs === null ? "never" : `${Math.round(r.firstStderrMs)}ms`}`,
      };
    },
  },
  {
    id: "secretEnvScrubbed",
    async run(c, k) {
      const secretUrl = `${base}/ping/${k}`;
      const r = await run(
        c,
        ["wrap", "--", "/bin/sh", "-c", 'printf "URL=%s|TOK=%s" "${OOPS_HEARTBEAT_URL:-}" "${OOPS_TOKEN:-}"'],
        { env: { OOPS_HEARTBEAT_URL: secretUrl, OOPS_TOKEN: "top-secret-tok" } }
      );
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 0 && r.stdout === "URL=|TOK=" && p?.parsed?.status === "up",
        detail: `stdout=${JSON.stringify(r.stdout)} hb=${p?.parsed?.status ?? "none"}`,
      };
    },
  },
  {
    id: "postNoRedirect",
    async run(c, k) {
      const before = redirectedTargets.length;
      const r = await run(c, ["ping", "--url", `${base}/redir/${k}`, "--timeout", "2000"]);
      const followed = redirectedTargets.length > before;
      return {
        pass: r.code !== 0 && !followed,
        detail: `exit=${r.code} followed=${followed}`,
      };
    },
  },
  {
    id: "tokenPercentEncoded",
    async run(c, k) {
      const before = rawPaths.length;
      await run(c, ["ping", "--origin", base, "--token", `${k}/../injected?x=1`]);
      const seen = rawPaths.slice(before);
      const ok = seen.some((p) => p.includes("%2F") && p.includes("%3F"));
      return {
        pass: ok,
        detail: `path=${JSON.stringify(seen[0] ?? null)}`,
      };
    },
  },
  {
    id: "hungCheckTimeout",
    async run(c, k) {
      const r = await run(c, [
        "until",
        "--url",
        `${base}/ping/${k}`,
        "--check-http",
        `http://127.0.0.1:${HANG}/healthz`,
        "--interval",
        "100",
        "--deadline",
        "800",
        "--timeout",
        "350",
      ]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.signal === null && r.code === 1 && r.wallMs < 2500 && p?.parsed?.status === "down",
        detail: `exit=${r.code} wall=${Math.round(r.wallMs)}ms hb=${p?.parsed?.status ?? "none"}`,
      };
    },
  },
  {
    id: "hungHeartbeatTimeout",
    async run(c, _k) {
      const r = await run(c, ["ping", "--url", `http://127.0.0.1:${HANG}/ping/x`, "--timeout", "400"]);
      return {
        pass: r.signal === null && r.code !== 0 && r.wallMs < 2000,
        detail: `exit=${r.code} wall=${Math.round(r.wallMs)}ms`,
      };
    },
  },
  {
    id: "lateReadinessRejected",
    async run(c, k) {
      const r = await run(c, [
        "until",
        "--url",
        `${base}/ping/${k}`,
        "--check-http",
        `${base}/slow-ready/${k}`,
        "--deadline",
        "80",
        "--timeout",
        "500",
        "--interval",
        "50",
      ]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 1 && p?.parsed?.status === "down",
        detail: `exit=${r.code} wall=${Math.round(r.wallMs)}ms hb=${p?.parsed?.status ?? "none"}`,
      };
    },
  },
  {
    id: "controlCharsJson",
    async run(c, k) {
      await run(c, ["ping", "--url", `${base}/ping/${k}`, "--msg", "color \u001b[31mred\u001b[0m bell\u0007"]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: Boolean(p?.parsed),
        detail: p ? (p.jsonError ? `invalid JSON: ${p.jsonError}` : "valid") : "no request",
      };
    },
  },
  {
    id: "quoteAt512",
    async run(c, k) {
      await run(c, ["ping", "--url", `${base}/ping/${k}`, "--msg", `${"a".repeat(511)}"${"b".repeat(10)}`]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: Boolean(p?.parsed) && Buffer.byteLength(p.parsed.msg, "utf8") <= 512,
        detail: p ? (p.jsonError ? `invalid JSON: ${p.jsonError}` : `valid len=${Buffer.byteLength(p.parsed.msg, "utf8")}`) : "no request",
      };
    },
  },
  {
    id: "statusValidation",
    async run(c, k) {
      const r = await run(c, ["ping", "--url", `${base}/ping/${k}`, "--status", 'up","injected":"yes']);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 2 && !p,
        detail: `exit=${r.code} sent=${Boolean(p)}`,
      };
    },
  },
  {
    id: "proxyEnvHonored",
    async run(c, k) {
      const before = proxied.length;
      await run(c, ["ping", "--url", `http://heartbeat.invalid/ping/${k}`, "--timeout", "2000"], {
        env: { http_proxy: base, HTTP_PROXY: base, NO_PROXY: "", no_proxy: "" },
      });
      const seen = proxied.slice(before);
      const got = seen.length > 0 && Boolean(pings.get(`/ping/${k}`));
      return {
        pass: got,
        detail: got ? `via proxy (${seen[0].split(" ")[0]})` : seen.length ? "reached proxy, failed" : "proxy ignored",
      };
    },
  },
  {
    id: "spawnMissing",
    async run(c, k) {
      const r = await run(c, ["wrap", "--url", `${base}/ping/${k}`, "--", "/nonexistent/oops-cmd"]);
      const p = pings.get(`/ping/${k}`);
      return {
        pass: r.code === 127 && p?.parsed?.status === "down",
        detail: `exit=${r.code} hb=${p?.parsed?.status ?? "none"}`,
      };
    },
  },
  {
    id: "untilElapsedPrecision",
    async run(c, k) {
      readyCountdown.set(`/ready/${k}`, 2);
      const r = await run(c, [
        "until",
        "--url",
        `${base}/ping/${k}`,
        "--check-http",
        `${base}/ready/${k}`,
        "--interval",
        "100",
        "--deadline",
        "5000",
      ]);
      const p = pings.get(`/ping/${k}`);
      const reported = p?.parsed?.ping;
      return {
        pass: r.code === 0 && typeof reported === "number" && Math.abs(r.wallMs - reported) < 100,
        detail: `reported=${reported}ms wall=${Math.round(r.wallMs)}ms`,
      };
    },
  },
];

let allPassed = true;
const results = {};
for (const [id, c] of CONTENDERS) {
  results[id] = {};
  let passed = 0;
  for (const t of TESTS) {
    const key = `${t.id}-${id}`;
    const out = await t.run(c, key);
    results[id][t.id] = out;
    if (out.pass) passed += 1;
    else allPassed = false;
    process.stdout.write(`${out.pass ? "PASS" : "FAIL"}  ${id.padEnd(20)} ${t.id.padEnd(22)} ${out.detail}\n`);
  }
  process.stdout.write(`=== ${id}: ${passed}/${TESTS.length} ===\n\n`);
}

for (const s of hangSockets) s.destroy();
hang.close();
redirServer.close();
server.close();

fs.writeFileSync(
  output,
  JSON.stringify({ totalTests: TESTS.length, results }, null, 2)
);

if (!allPassed) process.exit(1);
