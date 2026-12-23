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

type Reply = { status: number; location: string };

interface Link {
  send(text: string): Promise<void>;
  receive(limit: number): Promise<string>;
}

const MAX_HEAD = 65536;
const MAX_DRAIN = 4096;
const REDIRECTS = [301, 302, 303, 307, 308];

function bareHost(url: URL): string {
  return url.hostname.startsWith("[") ? url.hostname.slice(1, -1) : url.hostname;
}

function portOf(url: URL): number {
  return Number(url.port) || (url.protocol === "https:" ? 443 : 80);
}

function parseTarget(text: string, base?: URL): URL {
  const url = new URL(text, base);
  if ((url.protocol !== "http:" && url.protocol !== "https:") || url.username || url.password) throw new Error("Unusable URL");
  return url;
}

function exempt(list: string, host: string, port: number): boolean {
  return list.toLowerCase().split(",").some((raw) => {
    let name = raw.trim();
    if (name === "*") return true;
    const colon = name.lastIndexOf(":");
    if (colon > 0 && name.indexOf(":") === colon) {
      if (Number(name.slice(colon + 1)) !== port) return false;
      name = name.slice(0, colon);
    }
    if (name.startsWith("*")) name = name.slice(1);
    if (name.startsWith(".")) name = name.slice(1);
    return name !== "" && (host === name || host.endsWith(`.${name}`));
  });
}

function proxyFor(url: URL): URL | undefined {
  const raw = setting(url.protocol === "https:" ? "https_proxy" : "http_proxy") || setting("all_proxy");
  if (!raw) return undefined;
  const host = bareHost(url);
  const parts = host.split(".");
  if (host === "localhost" || host === "::1" || (parts.length === 4 && parts[0] === "127")) return undefined;
  if (exempt(setting("no_proxy"), host, portOf(url))) return undefined;
  const proxy = parseTarget(raw.includes("://") ? raw : `http://${raw}`);
  if (proxy.protocol !== "http:") throw new Error("An https proxy is not supported");
  return proxy;
}

function parseHead(text: string): (Reply & { bodyAt: number; length: number; chunked: boolean }) | undefined {
  const end = text.indexOf("\r\n\r\n");
  if (end < 0) {
    if (text.length > MAX_HEAD) throw new Error("Response head is too large");
    return undefined;
  }
  const lines = text.slice(0, end).split("\r\n");
  const status = Number(lines[0]?.slice(9, 12));
  if (!text.startsWith("HTTP/1.") || !(status >= 100)) throw new Error("Response is not HTTP/1");
  const head = { status, location: "", bodyAt: end + 4, length: -1, chunked: false };
  for (const line of lines) {
    const colon = line.indexOf(":");
    const name = line.slice(0, colon).toLowerCase();
    if (name === "location") head.location = line.slice(colon + 1).trim();
    else if (name === "content-length") head.length = Number(line.slice(colon + 1));
    else if (name === "transfer-encoding") head.chunked = true;
  }
  return head;
}

async function exchange(link: Link, request: string, tunnel: boolean): Promise<Reply> {
  await link.send(request);
  let inbox = "";
  for (;;) {
    let head = parseHead(inbox);
    while (head && head.status < 200) {
      inbox = inbox.slice(head.bodyAt);
      head = parseHead(inbox);
    }
    if (head) {
      const size = inbox.length - head.bodyAt;
      if (tunnel || size >= MAX_DRAIN || head.status === 204 || head.status === 304) return head;
      if (head.chunked ? inbox.endsWith("0\r\n\r\n") : head.length >= 0 && size >= head.length) return head;
    }
    const chunk = await link.receive(tunnel ? 1 : MAX_DRAIN);
    if (chunk) inbox += chunk;
    else if (head) return head;
    else throw new Error("Connection closed before a response");
  }
}

function requestText(url: URL, body: string | undefined, absolute: boolean): string {
  const target = `${absolute ? url.origin : ""}${url.pathname}${url.search}`;
  const start = `${body === undefined ? "GET" : "POST"} ${target} HTTP/1.1\r\nHost: ${url.host}\r\nUser-Agent: ${AGENT}\r\nAccept: */*\r\nConnection: close\r\n`;
  if (body === undefined) return `${start}\r\n`;
  return `${start}Content-Type: application/json\r\nContent-Length: ${byteLength(body)}\r\n\r\n${body}`;
}

const AGENT = `oops-monitor/${VERSION} (deno)`;

function setting(name: string): string {
  return Deno.env.get(name)?.trim() || Deno.env.get(name.toUpperCase())?.trim() || "";
}

function byteLength(text: string): number {
  return new TextEncoder().encode(text).length;
}

class Wire implements Link {
  private socket: Deno.TcpConn | Deno.TlsConn | undefined;
  private readonly room = new Uint8Array(MAX_DRAIN);
  private closed = false;

  async dial(hostname: string, port: number): Promise<void> {
    const socket = await Deno.connect({ hostname, port });
    this.socket = socket;
    if (this.closed) {
      socket.close();
      throw new Error("Request timed out");
    }
    socket.setNoDelay(true);
  }

  async secure(hostname: string): Promise<void> {
    if (!this.socket || !("setNoDelay" in this.socket)) throw new Error("No connection");
    this.socket = await Deno.startTls(this.socket, { hostname, alpnProtocols: ["http/1.1"] });
  }

  async send(text: string): Promise<void> {
    const bytes = new TextEncoder().encode(text);
    let sent = 0;
    while (this.socket && sent < bytes.length) sent += await this.socket.write(bytes.subarray(sent));
  }

  async receive(limit: number): Promise<string> {
    const n = await this.socket?.read(this.room.subarray(0, limit)).catch(() => null);
    return n ? String.fromCharCode(...this.room.subarray(0, n)) : "";
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    try {
      this.socket?.close();
    } catch {
      return;
    }
  }
}

async function once(url: URL, body: string | undefined, socket: Wire): Promise<Reply> {
  const proxy = proxyFor(url);
  const first = proxy ?? url;
  await socket.dial(bareHost(first), portOf(first));
  if (url.protocol === "http:") return exchange(socket, requestText(url, body, proxy !== undefined), false);
  if (proxy) {
    const end = `${url.hostname}:${portOf(url)}`;
    const reply = await exchange(socket, `CONNECT ${end} HTTP/1.1\r\nHost: ${end}\r\n\r\n`, true);
    if (reply.status < 200 || reply.status > 299) throw new Error("The proxy refused the tunnel");
  }
  await socket.secure(bareHost(url));
  return exchange(socket, requestText(url, body, false), false);
}

async function follow(text: string, body: string | undefined, sockets: Wire[]): Promise<boolean> {
  let url = parseTarget(text);
  for (let hop = 0; hop < 11; hop++) {
    const socket = new Wire();
    sockets.push(socket);
    const reply = await once(url, body, socket);
    socket.close();
    if (body !== undefined || !reply.location || !REDIRECTS.includes(reply.status)) return reply.status >= 200 && reply.status < 300;
    url = parseTarget(reply.location, url);
  }
  return false;
}

async function request(url: string, timeoutMs: number, body?: string): Promise<boolean> {
  const sockets: Wire[] = [];
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<boolean>((resolve) => {
    timer = setTimeout(() => resolve(false), Math.ceil(timeoutMs));
  });
  const work = follow(url, body, sockets).catch(() => false);
  const ok = await Promise.race([work, late]);
  clearTimeout(timer);
  for (const socket of sockets) socket.close();
  return ok;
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

function isHttp(url: string): boolean {
  const head = url.slice(0, 8).toLowerCase();
  return head.startsWith("http://") || head === "https://";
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
  if (!isHttp(target)) return 2;
  if (command === "ping") return await report(target, timeout, status, msg, ping) ? 0 : 1;
  if (command === "until") {
    if (!isHttp(check)) return 2;
    return until(target, check, timeout, interval, deadline, msg);
  }
  if (index >= args.length) return 2;
  return wrap(target, timeout, msg, args.slice(index));
}

Deno.exit(await main(Deno.args));
