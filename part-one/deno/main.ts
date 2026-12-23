const VERSION = "0.1.0";
const DEFAULT_ORIGIN = "https://oops.weship.work";
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_INTERVAL_MS = 250;
const DEFAULT_DEADLINE_MS = 60000;
const MAX_MESSAGE = 512;
const TAIL_BYTES = 2048;
const DRAIN_MS = 40;

type Status = "up" | "down";

function messageHead(raw: string): string {
  const text = raw.trim().replaceAll(/\s+/gu, " ");
  if (text.length * 3 <= MAX_MESSAGE) return text;
  const bytes = new TextEncoder().encode(text);
  if (bytes.length <= MAX_MESSAGE) return text;
  let end = MAX_MESSAGE;
  while (((bytes[end] ?? 0) & 0xc0) === 0x80) end--;
  return new TextDecoder().decode(bytes.subarray(0, end));
}

class ErrorTail {
  private readonly data = new Uint8Array(TAIL_BYTES);
  private length = 0;
  private cursor = 0;

  append(chunk: Uint8Array): void {
    const length = chunk.length;
    if (length >= TAIL_BYTES) {
      this.data.set(chunk.subarray(-TAIL_BYTES));
      this.length = TAIL_BYTES;
      this.cursor = 0;
      return;
    }
    const space = TAIL_BYTES - this.cursor;
    if (length <= space) {
      this.data.set(chunk, this.cursor);
    } else {
      this.data.set(chunk.subarray(0, space), this.cursor);
      this.data.set(chunk.subarray(space));
    }
    this.cursor = (this.cursor + length) % TAIL_BYTES;
    this.length = Math.min(TAIL_BYTES, this.length + length);
  }

  message(code: number): string {
    const prefix = `exit ${code}`;
    if (!this.length) return prefix;
    const first = this.length === TAIL_BYTES ? this.cursor : 0;
    const bytes = first ? new Uint8Array(this.length) : this.data.subarray(0, this.length);
    if (first) {
      bytes.set(this.data.subarray(first));
      bytes.set(this.data.subarray(0, first), this.length - first);
    }
    const decoder = new TextDecoder();
    const text = decoder.decode(bytes).trim().replaceAll(/\s+/gu, " ");
    if (!text) return prefix;
    if (prefix.length + 2 + text.length * 3 <= MAX_MESSAGE) return `${prefix}: ${text}`;
    const encoded = new TextEncoder().encode(text);
    if (prefix.length + 2 + encoded.length <= MAX_MESSAGE) return `${prefix}: ${text}`;
    const truncated = `${prefix}: ...`;
    let start = encoded.length + truncated.length - MAX_MESSAGE;
    while (((encoded[start] ?? 0) & 0xc0) === 0x80) start++;
    return truncated + decoder.decode(encoded.subarray(start));
  }
}

function resolveTarget(url: string, token: string, origin: string): string {
  if (url) return url;
  if (!token) {
    const fromEnv = Deno.env.get("OOPS_HEARTBEAT_URL")?.trim();
    if (fromEnv) return fromEnv;
    token = Deno.env.get("OOPS_TOKEN")?.trim() || "";
  }
  if (!token) return "";
  const base = (origin || Deno.env.get("OOPS_ORIGIN")?.trim() || DEFAULT_ORIGIN).replace(/\/+$/u, "");
  return `${base}/ping/${encodeURIComponent(token)}`;
}

async function request(url: string, timeoutMs: number, body?: string): Promise<boolean> {
  try {
    const response = await fetch(url, {
      method: body ? "POST" : "GET",
      body,
      headers: body ? {
        "content-type": "application/json",
        "user-agent": `oops-monitor/${VERSION} (deno)`,
      } : undefined,
      redirect: body ? "manual" : "follow",
      signal: AbortSignal.timeout(Math.ceil(timeoutMs)),
    });
    await response.body?.cancel();
    return response.ok;
  } catch {
    return false;
  }
}

function report(url: string, timeout: number, status: Status, msg?: string, ping?: number): Promise<boolean> {
  const body = JSON.stringify({ status, msg: msg || undefined, ping: ping === undefined ? undefined : Math.round(ping) });
  return request(url, timeout, body);
}

async function until(url: string, check: string, timeout: number, interval: number, deadline: number, msg: string): Promise<number> {
  const start = performance.now();
  for (;;) {
    const remaining = deadline - (performance.now() - start);
    if (remaining <= 0) break;
    const ready = await request(check, Math.min(remaining, timeout));
    const elapsed = performance.now() - start;
    if (ready && elapsed <= deadline) return await report(url, timeout, "up", msg, elapsed) ? 0 : 1;
    if (elapsed >= deadline) break;
    await sleep(Math.min(interval, deadline - elapsed));
  }
  await report(url, timeout, "down", "until deadline exceeded", performance.now() - start);
  return 1;
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function writeAll(output: typeof Deno.stdout | typeof Deno.stderr, bytes: Uint8Array): void {
  let offset = 0;
  while (offset < bytes.length) {
    const n = output.writeSync(offset ? bytes.subarray(offset) : bytes);
    if (n === 0) throw new Error("Output stream closed");
    offset += n;
  }
}

function spawnJob(command: string[]) {
  const env = Deno.env.toObject();
  delete env.OOPS_HEARTBEAT_URL;
  delete env.OOPS_TOKEN;
  const executable = command[0];
  if (!executable) throw new Error("Missing command");
  return new Deno.Command(executable, {
    args: command.slice(1),
    clearEnv: true,
    env,
    stdin: "inherit",
    stdout: "inherit",
    stderr: "piped",
  }).spawn();
}

async function wrap(url: string, timeout: number, msg: string, command: string[]): Promise<number> {
  const start = performance.now();
  let child: ReturnType<typeof spawnJob>;
  try {
    child = spawnJob(command);
  } catch (error) {
    const reason = error instanceof Error ? error.message : String(error);
    await report(url, timeout, "down", messageHead(`spawn failed: ${reason}`), performance.now() - start);
    return 127;
  }

  const signals: Deno.Signal[] = ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM"];
  for (const signal of signals) {
    Deno.addSignalListener(signal, () => {
      try {
        child.kill(signal);
      } catch {
        return;
      }
    });
  }

  const tail = new ErrorTail();
  const reader = child.stderr.getReader({ mode: "byob" });
  const pump = (async () => {
    let buffer = new Uint8Array(65536);
    let forwarding = true;
    for (;;) {
      const { done, value } = await reader.read(buffer);
      if (done) break;
      buffer = new Uint8Array(value.buffer);
      tail.append(value);
      if (forwarding) {
        try {
          writeAll(Deno.stderr, value);
        } catch {
          forwarding = false;
        }
      }
    }
  })().catch(() => undefined);

  const code = (await child.status).code;
  await Promise.race([pump, sleep(DRAIN_MS)]);
  void reader.cancel().catch(() => undefined);
  const elapsed = performance.now() - start;
  await report(url, timeout, code === 0 ? "up" : "down", code === 0 ? msg : tail.message(code), elapsed);
  return code;
}

function integer(value: string, minimum = 1, maximum = 2147483647): number {
  const n = Number(value);
  if (!/^\d+$/u.test(value) || !Number.isSafeInteger(n) || n < minimum || n > maximum) Deno.exit(2);
  return n;
}

async function main(args: string[]): Promise<number> {
  const command = args[0];
  if (command === "--version" || command === "-v") {
    writeAll(Deno.stdout, new TextEncoder().encode(`oops-monitor ${VERSION} (deno)\n`));
    return 0;
  }
  if (command !== "ping" && command !== "until" && command !== "wrap") {
    writeAll(Deno.stdout, new TextEncoder().encode(`oops-monitor - heartbeat reporter

Usage:
  oops-monitor ping --url <url> [--status up|down] [--msg <text>] [--ping <ms>] [--timeout <ms>]
  oops-monitor until --url <url> --check-http <url> [--interval <ms>] [--deadline <ms>] [--timeout <ms>] [--msg <text>]
  oops-monitor wrap --url <url> [--timeout <ms>] [--msg <text>] -- <command...>
`));
    return command === "--help" || command === "-h" ? 0 : 2;
  }
  let url = "";
  let token = "";
  let origin = "";
  let check = "";
  let msg = "";
  let status: Status = "up";
  let ping: number | undefined;
  let timeout = DEFAULT_TIMEOUT_MS;
  let interval = DEFAULT_INTERVAL_MS;
  let deadline = DEFAULT_DEADLINE_MS;
  let index = 1;
  while (index < args.length) {
    const arg = args[index];
    if (arg === undefined) return 2;
    if (command === "wrap" && (arg === "--" || !arg.startsWith("-"))) {
      if (arg === "--") index++;
      break;
    }
    index++;
    const equal = arg.indexOf("=");
    const name = equal < 0 ? arg : arg.slice(0, equal);
    const value = equal < 0 ? args[index] : arg.slice(equal + 1);
    if (equal < 0) index++;
    if (value === undefined) return 2;
    if (name === "--url") url = value.trim();
    else if (name === "--token") token = value.trim();
    else if (name === "--origin") origin = value.trim();
    else if (name === "--msg") msg = messageHead(value);
    else if (name === "--timeout") timeout = integer(value);
    else if (command === "ping" && name === "--ping") ping = integer(value, 0, Number.MAX_SAFE_INTEGER);
    else if (command === "ping" && name === "--status" && (value === "up" || value === "down")) status = value;
    else if (command === "until" && name === "--check-http") check = value.trim();
    else if (command === "until" && name === "--interval") interval = integer(value);
    else if (command === "until" && name === "--deadline") deadline = integer(value);
    else return 2;
  }

  const target = resolveTarget(url, token, origin);
  if (!/^https?:\/\//iu.test(target)) return 2;
  if (command === "ping") return await report(target, timeout, status, msg, ping) ? 0 : 1;
  if (command === "until") {
    if (!/^https?:\/\//iu.test(check)) return 2;
    return until(target, check, timeout, interval, deadline, msg);
  }
  if (index >= args.length) return 2;
  return wrap(target, timeout, msg, args.slice(index));
}

Deno.exit(await main(Deno.args));
