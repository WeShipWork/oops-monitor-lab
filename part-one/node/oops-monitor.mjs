#!/usr/bin/env node
import { spawn } from "node:child_process";
import { once } from "node:events";

const VERSION = "0.1.0";
const DEFAULT_ORIGIN = "https://oops.weship.work";
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_INTERVAL_MS = 250;
const DEFAULT_DEADLINE_MS = 60000;
const MAX_MSG_LEN = 512;
const MAX_STDERR_TAIL = 2048;

const collapse = (raw) =>
  String(raw).trim().replaceAll(/\s+/gu, " ").slice(0, MAX_MSG_LEN);

const resolveUrl = (url, token, origin) => {
  if (url && url.trim()) return url.trim();
  if (token && token.trim()) {
    const base = (origin || process.env.OOPS_ORIGIN || DEFAULT_ORIGIN)
      .trim()
      .replace(/\/+$/u, "");
    return `${base}/ping/${encodeURIComponent(token.trim())}`;
  }
  if (process.env.OOPS_HEARTBEAT_URL?.trim()) {
    return process.env.OOPS_HEARTBEAT_URL.trim();
  }
  return null;
};

const sendHeartbeat = async (url, status, msg, pingMs, timeoutMs) => {
  const payload = { status };
  if (msg) {
    const clean = collapse(msg);
    if (clean) payload.msg = clean;
  }
  if (pingMs !== undefined) payload.ping = Math.round(pingMs);

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      body: JSON.stringify(payload),
      headers: {
        "content-type": "application/json",
        "user-agent": `oops-monitor/${VERSION} (node)`,
      },
      method: "POST",
      signal: controller.signal,
    });
    await res.body?.cancel();
    return res.ok;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
};

const readFlag = (args, i, name) => {
  if (args[i].startsWith(`${name}=`)) return [args[i].slice(name.length + 1), i];
  return [args[i + 1], i + 1];
};

const usage = () => {
  process.stdout.write(
    [
      "oops-monitor - ultra-lightweight heartbeat reporter",
      "",
      "Usage:",
      "  oops-monitor ping --url <url> [--status up|down] [--msg <text>] [--ping <ms>] [--timeout <ms>]",
      "  oops-monitor until --url <url> --check-http <url> [--interval <ms>] [--deadline <ms>] [--timeout <ms>] [--msg <text>]",
      "  oops-monitor wrap --url <url> [--timeout <ms>] [--msg <text>] -- <command...>",
      "",
    ].join("\n")
  );
};

const [, , sub, ...rest] = process.argv;
if (!sub) {
  usage();
  process.exit(2);
}

if (sub === "-v" || sub === "--version") {
  process.stdout.write(`oops-monitor ${VERSION} (node)\n`);
  process.exit(0);
}
if (sub === "-h" || sub === "--help") {
  usage();
  process.exit(0);
}

if (sub === "ping") {
  let url, token, origin, msg, pingMs;
  let status = "up";
  let timeoutMs = DEFAULT_TIMEOUT_MS;
  for (let i = 0; i < rest.length; i += 1) {
    const a = rest[i];
    if (a === "--url" || a.startsWith("--url=")) [url, i] = readFlag(rest, i, "--url");
    else if (a === "--token" || a.startsWith("--token=")) [token, i] = readFlag(rest, i, "--token");
    else if (a === "--origin" || a.startsWith("--origin=")) [origin, i] = readFlag(rest, i, "--origin");
    else if (a === "--status" || a.startsWith("--status=")) [status, i] = readFlag(rest, i, "--status");
    else if (a === "--msg" || a.startsWith("--msg=")) [msg, i] = readFlag(rest, i, "--msg");
    else if (a === "--ping" || a.startsWith("--ping=")) {
      let v;
      [v, i] = readFlag(rest, i, "--ping");
      pingMs = Number(v);
    } else if (a === "--timeout" || a.startsWith("--timeout=")) {
      let v;
      [v, i] = readFlag(rest, i, "--timeout");
      timeoutMs = Number(v);
    } else process.exit(2);
  }
  const target = resolveUrl(url, token, origin);
  if (!target) process.exit(2);
  const ok = await sendHeartbeat(target, status, msg, pingMs, timeoutMs);
  process.exit(ok ? 0 : 1);
}

if (sub === "until") {
  let url, token, origin, checkHttp, msg;
  let intervalMs = DEFAULT_INTERVAL_MS;
  let deadlineMs = DEFAULT_DEADLINE_MS;
  let timeoutMs = DEFAULT_TIMEOUT_MS;
  for (let i = 0; i < rest.length; i += 1) {
    const a = rest[i];
    if (a === "--url" || a.startsWith("--url=")) [url, i] = readFlag(rest, i, "--url");
    else if (a === "--token" || a.startsWith("--token=")) [token, i] = readFlag(rest, i, "--token");
    else if (a === "--origin" || a.startsWith("--origin=")) [origin, i] = readFlag(rest, i, "--origin");
    else if (a === "--check-http" || a.startsWith("--check-http=")) [checkHttp, i] = readFlag(rest, i, "--check-http");
    else if (a === "--msg" || a.startsWith("--msg=")) [msg, i] = readFlag(rest, i, "--msg");
    else if (a === "--interval" || a.startsWith("--interval=")) {
      let v;
      [v, i] = readFlag(rest, i, "--interval");
      intervalMs = Number(v);
    } else if (a === "--deadline" || a.startsWith("--deadline=")) {
      let v;
      [v, i] = readFlag(rest, i, "--deadline");
      deadlineMs = Number(v);
    } else if (a === "--timeout" || a.startsWith("--timeout=")) {
      let v;
      [v, i] = readFlag(rest, i, "--timeout");
      timeoutMs = Number(v);
    } else process.exit(2);
  }
  const target = resolveUrl(url, token, origin);
  if (!target || !checkHttp) process.exit(2);
  const start = performance.now();
  while (true) {
    try {
      const res = await fetch(checkHttp, { signal: AbortSignal.timeout(timeoutMs) });
      await res.body?.cancel();
      if (res.ok) {
        const ok = await sendHeartbeat(target, "up", msg, performance.now() - start, timeoutMs);
        process.exit(ok ? 0 : 1);
      }
    } catch {}
    if (performance.now() - start >= deadlineMs) {
      await sendHeartbeat(target, "down", "until deadline exceeded", performance.now() - start, timeoutMs);
      process.exit(1);
    }
    await new Promise((r) => setTimeout(r, intervalMs));
  }
}

if (sub === "wrap") {
  let url, token, origin, msg;
  let timeoutMs = DEFAULT_TIMEOUT_MS;
  let cmdArgs = [];
  for (let i = 0; i < rest.length; i += 1) {
    const a = rest[i];
    if (a === "--") {
      cmdArgs = rest.slice(i + 1);
      break;
    }
    if (!a.startsWith("-")) {
      cmdArgs = rest.slice(i);
      break;
    }
    if (a === "--url" || a.startsWith("--url=")) [url, i] = readFlag(rest, i, "--url");
    else if (a === "--token" || a.startsWith("--token=")) [token, i] = readFlag(rest, i, "--token");
    else if (a === "--origin" || a.startsWith("--origin=")) [origin, i] = readFlag(rest, i, "--origin");
    else if (a === "--msg" || a.startsWith("--msg=")) [msg, i] = readFlag(rest, i, "--msg");
    else if (a === "--timeout" || a.startsWith("--timeout=")) {
      let v;
      [v, i] = readFlag(rest, i, "--timeout");
      timeoutMs = Number(v);
    } else process.exit(2);
  }
  const target = resolveUrl(url, token, origin);
  if (!target || cmdArgs.length === 0) process.exit(2);
  const start = performance.now();
  const child = spawn(cmdArgs[0], cmdArgs.slice(1), { stdio: ["inherit", "inherit", "pipe"] });
  let tail = "";
  const stderrDone = (async () => {
    for await (const chunk of child.stderr) {
      const s = chunk.toString("utf-8");
      process.stderr.write(s);
      tail = (tail + s).slice(-MAX_STDERR_TAIL);
    }
  })();
  try {
    await once(child, "close");
    await stderrDone;
    const rc = child.exitCode ?? 1;
    const elapsed = performance.now() - start;
    if (rc === 0) {
      await sendHeartbeat(target, "up", msg, elapsed, timeoutMs);
    } else {
      const clean = collapse(tail);
      await sendHeartbeat(target, "down", clean ? `exit ${rc}: ${clean}` : `exit ${rc}`, elapsed, timeoutMs);
    }
    process.exit(rc);
  } catch (err) {
    await sendHeartbeat(target, "down", `spawn failed: ${err.message}`, performance.now() - start, timeoutMs);
    process.exit(127);
  }
}

usage();
process.exit(2);
