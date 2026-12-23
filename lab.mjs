import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";

const HELP = `Usage: node lab.mjs <command> [part-one|part-two] [options]

Commands
  check     run the behavior checks on every built client
  bench     run the benchmarks and save the results
  compare   compare the part-one and part-two builds in one session

Options
  --public            also test HTTPS against https://oops.weship.work/healthz
  --only <list>       run only these workloads, for example startup,ping
  --clients <list>    use only these clients, for example zig,go

Build the clients first with ./build.sh. Results go to output/.`;

const CLIENTS = [
  ["zig", "Zig 0.17.1"],
  ["rust-ring-webpki", "Rust 1.100.1 (ring + webpki)"],
  ["rust-ring-platform", "Rust 1.100.1 (ring + platform CA)"],
  ["rust-awslc-platform", "Rust 1.100.1 (aws-lc + platform CA)"],
  ["go", "Go 1.27.5"],
  ["blood", "Blood 0.0.19"],
  ["bun", "Bun 1.4.5 (compile)"],
  ["bun-aot", "Bun 1.5.0-canary (AOT --trim)"],
  ["deno", "Deno 2.9.9 (compile)"],
  ["sh-base", "POSIX sh + curl"],
  ["node-base", `Node ${process.versions.node}`],
];

const ROOT = import.meta.dirname;
const TOOLS = path.join(ROOT, "out/tools");
const OUTPUT = path.join(ROOT, "output");
const HEALTH_URL = "https://oops.weship.work/healthz";

const fail = message => {
  console.error(message);
  process.exit(2);
};

const parse = args => {
  const options = { set: "part-two", public: false, only: "", clients: null };
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "part-one" || args[i] === "part-two") options.set = args[i];
    else if (args[i] === "--public") options.public = true;
    else if (args[i] === "--only") options.only = args[++i] ?? fail(HELP);
    else if (args[i] === "--clients") options.clients = (args[++i] ?? fail(HELP)).split(",");
    else fail(HELP);
  }
  return options;
};

const readClients = (set, wanted) => {
  const dir = path.join(ROOT, "out", set);
  const file = id => path.join(dir, { "sh-base": "oops-monitor-sh", "node-base": "oops-monitor.mjs" }[id] ?? `oops-monitor-${id}`);
  const found = CLIENTS.filter(([id]) => (!wanted || wanted.includes(id)) && fs.existsSync(file(id)));
  if (!found.length) fail(`No clients in out/${set}. Run ./build.sh ${set} first.`);
  return found.map(([id, label]) => {
    if (id === "sh-base") return { id, label, cmd: "/bin/sh", pre: [file(id)], sizePath: file(id) };
    if (id === "node-base") return { id, label, cmd: process.execPath, pre: [file(id)], sizePath: file(id) };
    return { id, label, cmd: file(id), pre: [] };
  });
};

const run = (cmd, args, env, log) =>
  new Promise(resolve => {
    const child = spawn(cmd, args, { cwd: OUTPUT, env: { ...process.env, ...env }, stdio: ["ignore", "pipe", "pipe"] });
    const out = [];
    const err = [];
    child.stdout.on("data", chunk => out.push(chunk));
    child.stderr.on("data", chunk => err.push(chunk));
    child.on("close", code => {
      fs.writeFileSync(log, Buffer.concat([...out, ...err]));
      resolve({ code, stdout: Buffer.concat(out).toString() });
    });
  });

const count = tests => {
  const all = Object.entries(tests);
  const failed = all.filter(([, test]) => !test.pass && !test.limit).map(([name]) => name);
  const limits = all.filter(([, test]) => test.limit).map(([name]) => name);
  return { text: `${all.length - failed.length - limits.length}/${all.length}`, failed, limits };
};

const checkOne = async (client, options, dir) => {
  const log = name => path.join(dir, `${name}-${client.id}.log`);
  const file = path.join(dir, `conformance-${client.id}.json`);
  const wrapper = path.join(dir, `oops-monitor-${client.id}`);
  let target = client.cmd;
  if (client.pre.length) {
    fs.writeFileSync(wrapper, `#!/bin/sh\nexec "${client.cmd}" "${client.pre[0]}" "$@"\n`, { mode: 0o755 });
    target = wrapper;
  }
  await run(process.execPath, [path.join(ROOT, "harness/conformance.mjs"), client.id, file, client.cmd, ...client.pre], {}, log("conformance"));
  const edge = await run(
    process.execPath,
    [path.join(ROOT, "harness/edge-cases.mjs"), target, ...(options.public ? ["--public"] : [])],
    {},
    log("edge")
  );
  const main = count(JSON.parse(fs.readFileSync(file, "utf8")).results[client.id]);
  if (!edge.stdout) return { id: client.id, main, edge: { text: "stopped", failed: ["the client sent invalid JSON"] } };
  fs.writeFileSync(path.join(dir, `edge-${client.id}.json`), edge.stdout);
  return { id: client.id, main, edge: count(Object.values(JSON.parse(edge.stdout).results)[0].tests) };
};

// The two scripts from part one fail many checks. That was a finding of the article, not a fault here.
const hasUnexpectedFailure = (client, set, result) => {
  if (set === "part-two") return result.main.failed.length + result.edge.failed.length > 0;
  return !client.pre.length && result.main.failed.length > 0;
};

const check = async options => {
  const dir = path.join(OUTPUT, `checks-${options.set}`);
  fs.mkdirSync(dir, { recursive: true });
  const queue = readClients(options.set, options.clients);
  let failures = 0;
  const worker = async () => {
    for (let client = queue.shift(); client; client = queue.shift()) {
      const result = await checkOne(client, options, dir);
      const failed = [...result.main.failed, ...result.edge.failed];
      const limits = result.edge.limits?.length ? `limits of curl: ${result.edge.limits.join(", ")}` : "";
      if (hasUnexpectedFailure(client, options.set, result)) failures += 1;
      console.log(`${result.id.padEnd(21)} checks ${result.main.text.padEnd(7)} extra ${result.edge.text.padEnd(7)} ${failed.join(", ")}${limits}`);
    }
  };
  await Promise.all([worker(), worker(), worker()]);
  if (failures) process.exitCode = 1;
};

// Deno keeps compiled code in a cache file that its first run makes. A failed first run leaves a poor
// cache, so each session starts with a new file and three pings that get a reply.
const warmDeno = async client => {
  fs.rmSync(path.join(os.tmpdir(), `deno-compile-${path.basename(client.cmd)}.cache`), { force: true });
  const server = http.createServer((request, reply) => request.resume().on("end", () => reply.end("ok")));
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  for (let i = 0; i < 3; i++) {
    const run = spawn(client.cmd, ["ping", "--url", `http://127.0.0.1:${server.address().port}/warm`], { stdio: "ignore" });
    const code = await new Promise(resolve => run.on("exit", resolve));
    if (code !== 0) fail(`${client.id} did not answer a warm-up ping.`);
  }
  server.close();
};

const measure = async (clients, options, name) => {
  fs.mkdirSync(OUTPUT, { recursive: true });
  const config = path.join(OUTPUT, `clients-${name}.json`);
  const results = path.join(OUTPUT, `results-${name}.json`);
  fs.writeFileSync(config, JSON.stringify(clients, null, 2));
  const args = ["-config", config, "-runner", path.join(TOOLS, "runner"), "-out", results, "-https", options.public ? HEALTH_URL : ""];
  if (options.only) args.push("-only", options.only);
  for (const client of clients.filter(row => row.id.startsWith("deno"))) await warmDeno(client);
  execFileSync(path.join(TOOLS, "bench"), args, { stdio: "inherit" });
  console.log(`Saved ${path.relative(ROOT, results)}`);
};

// Deno names its cache after the program, so the old and new builds need different names.
const renamed = (client, age) => {
  if (!client.id.startsWith("deno")) return client;
  const cmd = path.join(OUTPUT, `${path.basename(client.cmd)}-${age}`);
  fs.mkdirSync(OUTPUT, { recursive: true });
  fs.copyFileSync(client.cmd, cmd);
  return { ...client, cmd };
};

const compare = async options => {
  const pairs = ["part-one", "part-two"].map(set => readClients(set, options.clients));
  const rows = pairs[0].flatMap(before => {
    const after = pairs[1].find(row => row.id === before.id);
    if (!after) return [];
    return [
      { ...renamed(before, "old"), id: `${before.id}:old`, label: `${before.label}, part one` },
      { ...renamed(after, "new"), id: `${after.id}:new`, label: `${after.label}, part two` },
    ];
  });
  await measure(rows, { ...options, only: options.only || "ping" }, "before-after");
};

const [command, ...rest] = process.argv.slice(2);
const options = parse(rest);
if (command === "check") await check(options);
else if (command === "bench") await measure(readClients(options.set, options.clients), options, options.set);
else if (command === "compare") await compare(options);
else fail(HELP);
