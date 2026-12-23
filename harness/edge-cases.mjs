import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import { constants } from "node:os";
import { basename, resolve } from "node:path";
import { brotliCompressSync, gzipSync } from "node:zlib";

const temporary = mkdtempSync(resolve(".monitor-edges-"));
const digest = data => createHash("sha256").update(data).digest("hex");
const flags = new Set(process.argv.slice(2).filter(arg => arg.startsWith("--")));
const files = process.argv.slice(2).filter(arg => !arg.startsWith("--"));
if (!files.length) throw new Error("Pass one or more executable paths.");
const requests = [];
const sockets = new Set();
const track = socket => {
  sockets.add(socket);
  socket.on("error", () => socket.destroy());
  socket.on("close", () => sockets.delete(socket));
};
const serve = async server => {
  server.on("connection", track);
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return server.address().port;
};
const receiver = http.createServer(async (req, res) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const body = Buffer.concat(chunks).toString();
  const { url, method } = req;
  requests.push({ url, method, body: body && JSON.parse(body), encoding: req.headers["accept-encoding"] });
  if (url === "/to-ready") res.writeHead(302, { location: "/ready" }).end();
  else if (url === "/post307" || url === "/post308") res.writeHead(Number(url.slice(-3)), { location: "/unexpected" }).end();
  else if (url === "/brotli" || url === "/gzip") {
    const payload = Buffer.from("The health endpoint may send a compressed response. ".repeat(100));
    const br = url === "/brotli";
    res.writeHead(200, { "content-encoding": br ? "br" : "gzip" }).end(br ? brotliCompressSync(payload) : gzipSync(payload));
  }
  else if (url === "/fail") res.writeHead(502).end();
  else if (url === "/wait") return;
  else res.writeHead(200).end("{}");
});
const base = "http://127.0.0.1:" + await serve(receiver);
receiver.on("connect", (req, socket, head) => {
  const local = req.url === "heartbeat.invalid:80";
  if (!local && (!flags.has("--public") || req.url !== "oops.weship.work:443")) return socket.destroy();
  requests.push({ method: "CONNECT", url: req.url });
  const up = net.connect(local ? receiver.address().port : 443, local ? "127.0.0.1" : "oops.weship.work", () => {
    socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    if (head.length) up.write(head);
    up.pipe(socket);
    socket.pipe(up);
  });
  track(up);
  socket.on("close", () => up.destroy());
  up.on("error", () => socket.destroy());
});
const cert = temporary + "/cert.pem";
const key = temporary + "/key.pem";
const generation = spawnSync("openssl", [
  "req", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1", "-subj", "/CN=localhost", "-keyout", key, "-out", cert
]);
if (generation.status !== 0) throw new Error("Cannot prepare a local untrusted certificate");
const invalid = https.createServer({key: readFileSync(key), cert: readFileSync(cert)}, (_, res) => res.end("{}"));
const untrusted = "https://127.0.0.1:" + await serve(invalid);
const results = {};
for (const file of files) {
  const executable = resolve(file);
  const tests = {};
  const record = (name, pass, detail) => {
    tests[name] = { pass: Boolean(pass), detail };
    if (!pass) console.error(basename(file), name, JSON.stringify(detail).slice(0, 400));
  };
  const run = async (args, {env = {}, signal, redirect = false, limit = 5000} = {}) => {
    requests.length = 0;
    const out = [];
    const err = [];
    const path = temporary + "/captured.stderr";
    const fd = redirect ? openSync(path, "w") : null;
    const t0 = performance.now();
    const child = spawn(executable, args, {
      cwd: temporary, env: { PATH: "/usr/local/bin:/usr/bin:/bin", HOME: temporary, LC_ALL:"C", ...env },
      stdio:["ignore","pipe",fd ?? "pipe"]
    });
    if (fd !== null) closeSync(fd);
    const timer = setTimeout(() => child.kill("SIGKILL"), limit);
    let sent = false;
    let early;
    child.stdout.on("data", data => {
      out.push(data);
      if (signal && !sent && Buffer.concat(out).includes("ready")) {
        sent = true;
        setTimeout(() => child.kill(signal), 40);
      }
    });
    child.stderr?.on("data", data => {
      early ??= performance.now() - t0;
      err.push(data);
    });
    const [code, killed] = await once(child, "close");
    clearTimeout(timer);
    const ms = performance.now() - t0;
    const stdout = Buffer.concat(out).toString();
    const stderr = redirect ? readFileSync(path) : Buffer.concat(err);
    const posts = requests.filter(r => r.method === "POST");
    return {code, killed, ms, stdout, stderr, early, sent, body:posts[0]?.body, count:posts.length};
  };
  const wrap = (script, opts) => run(["wrap", "--url", base + "/report", "--", "/bin/sh", "-c", script], opts);
  const ping = (url, opts) => run(["ping", "--url", url, "--timeout", "1000"], opts);
  for (const name of ["HTTP_PROXY", "http_proxy"]) {
    const r = await ping("http://heartbeat.invalid/ping/probe", {env:{[name]:base}});
    const viaProxy = requests[0]?.url === "http://heartbeat.invalid/ping/probe" ||
      (requests[0]?.method === "CONNECT" && requests[0].url === "heartbeat.invalid:80" && requests[1]?.url === "/ping/probe");
    record(name, r.code === 0 && r.count === 1 && r.body?.status === "up" && viaProxy, {code:r.code, requests:requests.slice()});
  }
  for (const name of ["NO_PROXY", "no_proxy"]) {
    const r = await ping(base + "/bypass", { env:{HTTP_PROXY:"http://127.0.0.1:9", [name]:"127.0.0.1"} });
    record(name, r.code === 0 && r.count === 1, {code:r.code, received:r.count});
  }
  for (const status of [307, 308]) {
    const r = await ping(base + "/post" + status);
    record("post"+status, r.code === 1 && requests.length === 1 && r.count === 1, {code:r.code, received:requests.length});
  }
  {
    const r = await run(["until","--url",base+"/report","--check-http",base+"/to-ready","--deadline","900"]);
    record("getRedirect", r.code === 0 && r.body?.status === "up" && requests.map(r=>r.url).join() === "/to-ready,/ready,/report", {code:r.code, paths:requests.map(r=>r.url)});
  }
  {
    const r = await ping(untrusted);
    record("untrustedCertificate",r.code === 1 && !r.killed, {code:r.code});
  }
  for (const encoding of ["brotli", "gzip"]) {
    const r = await ping(base + "/" + encoding);
    record("response" + encoding, r.code === 0 && r.count === 1, {code:r.code, accepted:requests[0]?.encoding});
  }
  if (flags.has("--public")) {
    for (const viaProxy of [false, true]) {
      const r = await run(["until","--url",base+"/report","--check-http","https://oops.weship.work/healthz","--timeout","6000","--deadline","6500","--interval","6100"],{env: viaProxy ? {HTTPS_PROXY: base, NO_PROXY:"127.0.0.1"} : {}, limit:9000});
      const tunnels = requests.filter(r=>r.method==="CONNECT").length;
      record(viaProxy ? "publicConnect" : "publicDirect",r.code===0 && r.count===1 && r.body?.status === "up" && tunnels === Number(viaProxy), {code:r.code, tunnels, ms:r.ms, status:r.body?.status});
    }
  }
  if (!flags.has("--network-only")) {
    for (const [name, value] of [["--timeout","nan"],["--interval","-1"],["--deadline","0"],["--deadline","bad"]]) {
      const r = await run(["until","--url",base+"/report","--check-http",base+"/ready",name,value],{limit:1000});
      record("invalid"+name+value,r.code===2 && !requests.length,{code:r.code, received:requests.length});
    }
    {
      const r = await run(["until","--url",base+"/report","--check-http",base+"/wait","--timeout","2000","--deadline","130"]);
      record("hangingCheck", r.code===1 && r.body?.status==="down" && r.ms<850, {ms:r.ms, code:r.code, status:r.body?.status});
    }
    {
      const text="a".repeat(510)+"🌍"+"x".repeat(5);
      const r = await run(["ping","--url="+base+"/report","--msg",text,"--ping=0"]);
      record("messageHead", r.code===0 && r.body?.msg === "a".repeat(510) && r.body.ping===0, {size:Buffer.byteLength(r.body?.msg??""), ping:r.body?.ping});
    }
    {
      const r = await run(["wrap","--","/bin/sh","-c",'printf "%s|%s|%s" "$OOPS_HEARTBEAT_URL" "$OOPS_TOKEN" "$KEPT"'],{env:{OOPS_HEARTBEAT_URL:base+"/report",OOPS_TOKEN:"synthetic",KEPT:"visible"}});
      record("scrubbedEnv",r.code===0 && r.count===1 && r.stdout==="||visible",{code:r.code, scrubbed:r.stdout==="||visible"});
    }
    const huge = Buffer.concat([Buffer.alloc(5242880,120),Buffer.from("🌍".repeat(156)+" FINISH\n")]);
    for(const redirect of [false, true]) {
      const r = await wrap("dd if=/dev/zero bs=65536 count=80 2>/dev/null | tr '\\000' x >&2; printf '%s\\n' '"+"🌍".repeat(156)+" FINISH' >&2; exit 7",{redirect});
      const msg = r.body?.msg ?? "";
      const expected = "exit 7: ..."+"🌍".repeat(Math.floor((512-11-7)/4))+" FINISH";
      record(redirect?"fiveMiBFile":"fiveMiBPipe", r.code===7 && r.stderr.equals(huge) && msg===expected && r.body.status === "down", {code:r.code, stderrBytes:r.stderr.length, digest:digest(r.stderr), messageBytes:Buffer.byteLength(msg), end:msg.slice(-15)});
    }
    {
      const r = await wrap("printf '%2000s' ' ' >&2; sleep 0.03; printf 'left%800sright\\n' ' ' >&2; exit 5");
      record("rawWindow",r.body?.msg==="exit 5: left right" && r.stderr.length===2810,{code:r.code, stderr:r.stderr.length, message:r.body?.msg?.slice(-45)});
    }
    {
      const r = await wrap("printf '\\000\\001\\377\\n' >&2; sleep 0.25; printf end >&2; exit 4");
      record("liveBinary",r.code===4 && r.ms-r.early>140 && r.stderr.equals(Buffer.from([0,1,255,10,101,110,100])),{ms:r.ms, early:r.early, bytes:r.stderr.toString("hex")});
    }
    {
      const r = await wrap("sleep 0.8 >/dev/null & exit 4");
      record("inheritedPipe",r.code===4 && r.body?.status==="down" && r.ms<700, {ms:r.ms, reported:r.body?.ping, code:r.code});
    }
    {
      const r = await wrap("kill -USR1 $$");
      record("signalExit", r.code===128+constants.signals.SIGUSR1 && r.body?.status==="down",{code:r.code, expected:128+constants.signals.SIGUSR1});
    }
    for (const signal of ["SIGHUP","SIGINT","SIGQUIT","SIGTERM"]) {
      const r = await wrap("trap 'exit 7' "+signal.slice(3)+"; echo ready; i=0; while [ $i -lt 30 ]; do sleep 0.04; i=$((i+1)); done; exit 9",{signal});
      record("trap"+signal,r.sent && r.code===7 && r.body?.status==="down",{code:r.code, killed:r.killed, sent:r.sent, ms:r.ms});
    }
    {
      const r = await run(["wrap","--url",base+"/fail","--","/bin/sh","-c","exit 12"]);
      record("failedReportKeepsExit",r.code===12 && r.count===1,{code:r.code, received:r.count});
    }
  }
  results[basename(file)]={sha256:digest(readFileSync(executable)),tests};
  console.error(basename(file),Object.values(tests).filter(t=>t.pass).length+"/"+Object.keys(tests).length);
}
receiver.close();
invalid.close();
for(const socket of sockets) socket.destroy();
rmSync(temporary,{recursive:true,force:true});
console.log(JSON.stringify({platform:process.platform,arch:process.arch,node:process.version,results},null,2));
if (Object.values(results).some(r=>Object.values(r.tests).some(t=>!t.pass))) process.exitCode=1;
