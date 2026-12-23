use std::env;
use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::process::{Command, ExitCode, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const VERSION: &str = "0.2.0";
const DEFAULT_ORIGIN: &str = "https://oops.weship.work";
const DEFAULT_TIMEOUT_MS: u64 = 5000;
const DEFAULT_INTERVAL_MS: u64 = 250;
const DEFAULT_DEADLINE_MS: u64 = 60000;
const MAX_MSG_LEN: usize = 512;
const MAX_STDERR_TAIL_BYTES: usize = 2048;
const STDERR_GRACE_MS: u64 = 200;
const MAX_RESPONSE_DRAIN: u64 = 4096;

static CHILD_PID: AtomicI32 = AtomicI32::new(0);

#[cfg(unix)]
mod sig {
    unsafe extern "C" {
        fn signal(signum: i32, handler: usize) -> usize;
        fn kill(pid: i32, sig: i32) -> i32;
    }
    pub const FORWARDED: [i32; 4] = [1, 2, 3, 15];
    extern "C" fn forward(signum: i32) {
        let pid = super::CHILD_PID.load(std::sync::atomic::Ordering::SeqCst);
        if pid > 0 {
            unsafe {
                kill(pid, signum);
            }
        }
    }
    pub fn install() {
        for s in FORWARDED {
            unsafe {
                signal(s, forward as *const () as usize);
            }
        }
    }
}

fn floor_char_boundary(s: &str, mut i: usize) -> usize {
    if i >= s.len() {
        return s.len();
    }
    while !s.is_char_boundary(i) {
        i -= 1;
    }
    i
}

fn ceil_char_boundary(s: &str, mut i: usize) -> usize {
    while i < s.len() && !s.is_char_boundary(i) {
        i += 1;
    }
    i
}

fn collapse_ws(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn cap_head(raw: &str) -> String {
    let s = collapse_ws(raw);
    let end = floor_char_boundary(&s, MAX_MSG_LEN);
    s[..end].to_string()
}

fn cap_with_tail(prefix: &str, tail: &str) -> String {
    let tail = collapse_ws(tail);
    if tail.is_empty() {
        return prefix.to_string();
    }
    if prefix.len() + 2 + tail.len() <= MAX_MSG_LEN {
        return format!("{prefix}: {tail}");
    }
    let budget = MAX_MSG_LEN.saturating_sub(prefix.len() + 5);
    let start = ceil_char_boundary(&tail, tail.len().saturating_sub(budget));
    format!("{prefix}: ...{}", &tail[start..])
}

fn json_escape_into(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 || c as u32 == 0x7f => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn build_payload(status: &str, msg: Option<&str>, ping_ms: Option<u64>) -> String {
    let mut body = String::with_capacity(96);
    body.push_str("{\"status\":");
    json_escape_into(&mut body, status);
    if let Some(m) = msg.filter(|m| !m.is_empty()) {
        body.push_str(",\"msg\":");
        json_escape_into(&mut body, m);
    }
    if let Some(p) = ping_ms {
        body.push_str(",\"ping\":");
        body.push_str(&p.to_string());
    }
    body.push('}');
    body
}

fn percent_encode_segment(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(out, "%{:02X}", b);
        }
    }
    out
}

fn resolve_url(
    url: Option<String>,
    token: Option<String>,
    origin: Option<String>,
) -> Result<String, String> {
    if let Some(u) = url.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
        return Ok(u.to_string());
    }
    if let Some(t) = token.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
        let base = origin
            .or_else(|| env::var("OOPS_ORIGIN").ok())
            .unwrap_or_else(|| DEFAULT_ORIGIN.to_string());
        let base = base.trim().trim_end_matches('/');
        return Ok(format!("{base}/ping/{}", percent_encode_segment(t)));
    }
    if let Ok(env_url) = env::var("OOPS_HEARTBEAT_URL") {
        let t = env_url.trim();
        if !t.is_empty() {
            return Ok(t.to_string());
        }
    }
    Err("provide --url <push-url>, --token <hb_token>, or OOPS_HEARTBEAT_URL".to_string())
}

fn build_tls_config() -> ureq::tls::TlsConfig {
    #[cfg(feature = "awslc")]
    let provider = rustls::crypto::aws_lc_rs::default_provider();
    #[cfg(all(feature = "ring", not(feature = "awslc")))]
    let provider = rustls::crypto::ring::default_provider();

    #[cfg(feature = "platform-verifier")]
    let roots = ureq::tls::RootCerts::PlatformVerifier;
    #[cfg(not(feature = "platform-verifier"))]
    let roots = ureq::tls::RootCerts::WebPki;

    ureq::tls::TlsConfig::builder()
        .root_certs(roots)
        .unversioned_rustls_crypto_provider(Arc::new(provider))
        .build()
}

fn make_agent(timeout_ms: u64, max_redirects: u32) -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_millis(timeout_ms.max(1))))
        .http_status_as_error(false)
        .max_redirects(max_redirects)
        .tls_config(build_tls_config())
        .build()
        .into()
}

fn drain_bounded(resp: ureq::http::Response<ureq::Body>) {
    let mut reader = resp.into_body().into_reader().take(MAX_RESPONSE_DRAIN);
    let _ = io::copy(&mut reader, &mut io::sink());
}

fn send_heartbeat(
    url: &str,
    status: &str,
    msg: Option<&str>,
    ping_ms: Option<u64>,
    timeout_ms: u64,
) -> Result<(), String> {
    let agent = make_agent(timeout_ms, 0);
    let body = build_payload(status, msg, ping_ms);
    let resp = agent
        .post(url)
        .header("content-type", "application/json")
        .header("user-agent", &format!("oops-monitor/{VERSION} (rust)"))
        .send(body.as_bytes())
        .map_err(|e| e.to_string())?;
    let code = resp.status().as_u16();
    drain_bounded(resp);
    if (200..300).contains(&code) {
        Ok(())
    } else {
        Err(format!("heartbeat endpoint returned HTTP {code}"))
    }
}

struct Flags {
    url: Option<String>,
    token: Option<String>,
    origin: Option<String>,
    msg: Option<String>,
    status: String,
    ping_ms: Option<u64>,
    check_http: Option<String>,
    interval_ms: u64,
    deadline_ms: u64,
    timeout_ms: u64,
    command: Vec<OsString>,
}

fn parse_flags(args: &[OsString], allow: &[&str], wants_command: bool) -> Result<Flags, String> {
    let mut f = Flags {
        url: None,
        token: None,
        origin: None,
        msg: None,
        status: "up".into(),
        ping_ms: None,
        check_http: None,
        interval_ms: DEFAULT_INTERVAL_MS,
        deadline_ms: DEFAULT_DEADLINE_MS,
        timeout_ms: DEFAULT_TIMEOUT_MS,
        command: Vec::new(),
    };
    let mut i = 0;
    while i < args.len() {
        let arg = args[i].to_string_lossy().into_owned();
        if wants_command && arg == "--" {
            f.command = args[i + 1..].to_vec();
            break;
        }
        if wants_command && !arg.starts_with('-') {
            f.command = args[i..].to_vec();
            break;
        }
        let (name, inline) = match arg.split_once('=') {
            Some((n, v)) if n.starts_with("--") => (n.to_string(), Some(v.to_string())),
            _ => (arg.clone(), None),
        };
        if !allow.contains(&name.as_str()) {
            return Err(format!("unknown flag: {name}"));
        }
        let value = match inline {
            Some(v) => v,
            None => {
                i += 1;
                args.get(i)
                    .map(|v| v.to_string_lossy().into_owned())
                    .ok_or_else(|| format!("missing value for {name}"))?
            }
        };
        let pos = |v: &str| {
            v.parse::<u64>()
                .ok()
                .filter(|n| *n > 0)
                .ok_or_else(|| format!("{name} must be a positive integer"))
        };
        match name.as_str() {
            "--url" => f.url = Some(value),
            "--token" => f.token = Some(value),
            "--origin" => f.origin = Some(value),
            "--msg" => f.msg = Some(value),
            "--status" => {
                if value != "up" && value != "down" {
                    return Err("--status must be up or down".into());
                }
                f.status = value;
            }
            "--ping" => {
                f.ping_ms = Some(
                    value
                        .parse()
                        .map_err(|_| "--ping must be a non-negative integer".to_string())?,
                )
            }
            "--check-http" => f.check_http = Some(value),
            "--interval" => f.interval_ms = pos(&value)?,
            "--deadline" => f.deadline_ms = pos(&value)?,
            "--timeout" => f.timeout_ms = pos(&value)?,
            _ => return Err(format!("unknown flag: {name}")),
        }
        i += 1;
    }
    Ok(f)
}

fn run_ping(args: &[OsString]) -> Result<u8, String> {
    let f = parse_flags(
        args,
        &[
            "--url",
            "--token",
            "--origin",
            "--status",
            "--msg",
            "--ping",
            "--timeout",
        ],
        false,
    )?;
    let target = resolve_url(f.url, f.token, f.origin)?;
    let msg = f.msg.as_deref().map(cap_head);
    match send_heartbeat(&target, &f.status, msg.as_deref(), f.ping_ms, f.timeout_ms) {
        Ok(()) => Ok(0),
        Err(e) => {
            eprintln!("{e}");
            Ok(1)
        }
    }
}

fn run_until(args: &[OsString]) -> Result<u8, String> {
    let f = parse_flags(
        args,
        &[
            "--url",
            "--token",
            "--origin",
            "--check-http",
            "--interval",
            "--deadline",
            "--timeout",
            "--msg",
        ],
        false,
    )?;
    let target = resolve_url(f.url, f.token, f.origin)?;
    let check = f
        .check_http
        .filter(|s| !s.trim().is_empty())
        .ok_or("provide --check-http <url>")?;
    let start = Instant::now();
    let deadline = Duration::from_millis(f.deadline_ms);
    let interval = Duration::from_millis(f.interval_ms);
    let mut last_err = String::from("not ready");
    let msg = f.msg.as_deref().map(cap_head);

    let base_agent = make_agent(f.timeout_ms, 5);
    loop {
        let elapsed_before = start.elapsed();
        if elapsed_before >= deadline {
            let text = cap_with_tail("until deadline exceeded", &last_err);
            let _ = send_heartbeat(
                &target,
                "down",
                Some(&text),
                Some(elapsed_before.as_millis() as u64),
                f.timeout_ms,
            );
            return Ok(1);
        }
        let remaining = deadline - elapsed_before;
        let attempt_timeout = Duration::from_millis(f.timeout_ms).min(remaining);

        let call_res = base_agent
            .get(&check)
            .config()
            .timeout_global(Some(attempt_timeout))
            .build()
            .call();

        match call_res {
            Ok(resp) => {
                let code = resp.status().as_u16();
                drain_bounded(resp);
                let elapsed_after = start.elapsed();
                if (200..300).contains(&code) && elapsed_after <= deadline {
                    return match send_heartbeat(
                        &target,
                        "up",
                        msg.as_deref(),
                        Some(elapsed_after.as_millis() as u64),
                        f.timeout_ms,
                    ) {
                        Ok(()) => Ok(0),
                        Err(e) => {
                            eprintln!("{e}");
                            Ok(1)
                        }
                    };
                }
                last_err = if (200..300).contains(&code) {
                    "response arrived after deadline".to_string()
                } else {
                    format!("HTTP {code}")
                };
            }
            Err(e) => last_err = e.to_string(),
        }

        let elapsed = start.elapsed();
        if elapsed >= deadline {
            let text = cap_with_tail("until deadline exceeded", &last_err);
            let _ = send_heartbeat(
                &target,
                "down",
                Some(&text),
                Some(elapsed.as_millis() as u64),
                f.timeout_ms,
            );
            return Ok(1);
        }
        thread::sleep(interval.min(deadline - elapsed));
    }
}

fn exit_code_of(status: std::process::ExitStatus) -> i32 {
    if let Some(c) = status.code() {
        return c;
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(s) = status.signal() {
            return 128 + s;
        }
    }
    1
}

fn run_wrap(args: &[OsString]) -> Result<u8, String> {
    let f = parse_flags(
        args,
        &["--url", "--token", "--origin", "--msg", "--timeout"],
        true,
    )?;
    let target = resolve_url(f.url, f.token, f.origin)?;
    let (cmd_name, cmd_args) = f.command.split_first().ok_or("provide a command after --")?;

    #[cfg(unix)]
    sig::install();

    let start = Instant::now();
    let spawned = Command::new(cmd_name)
        .args(cmd_args)
        .env_remove("OOPS_HEARTBEAT_URL")
        .env_remove("OOPS_TOKEN")
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::piped())
        .spawn();

    let (code, status, report) = match spawned {
        Ok(mut child) => {
            CHILD_PID.store(child.id() as i32, Ordering::SeqCst);
            let tail = Arc::new(Mutex::new(Vec::<u8>::with_capacity(MAX_STDERR_TAIL_BYTES)));
            let (done_tx, done_rx) = mpsc::channel::<()>();
            if let Some(mut stderr) = child.stderr.take() {
                let tail = Arc::clone(&tail);
                thread::Builder::new()
                    .stack_size(64 * 1024)
                    .spawn(move || {
                        let mut chunk = [0u8; 4096];
                        let mut parent = io::stderr();
                        loop {
                            match stderr.read(&mut chunk) {
                                Ok(0) => break,
                                Ok(n) => {
                                    let _ = parent.write_all(&chunk[..n]);
                                    let mut t = tail.lock().unwrap_or_else(|p| p.into_inner());
                                    if n >= MAX_STDERR_TAIL_BYTES {
                                        t.clear();
                                        t.extend_from_slice(&chunk[n - MAX_STDERR_TAIL_BYTES..n]);
                                    } else {
                                        t.extend_from_slice(&chunk[..n]);
                                        if t.len() > MAX_STDERR_TAIL_BYTES {
                                            let drop = t.len() - MAX_STDERR_TAIL_BYTES;
                                            t.drain(..drop);
                                        }
                                    }
                                }
                                Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
                                Err(_) => break,
                            }
                        }
                        let _ = done_tx.send(());
                    })
                    .map_err(|e| e.to_string())?;
            }
            let code = child.wait().map(exit_code_of).unwrap_or(1);
            CHILD_PID.store(0, Ordering::SeqCst);
            let _ = done_rx.recv_timeout(Duration::from_millis(STDERR_GRACE_MS));
            if code == 0 {
                (0, "up", f.msg.as_deref().map(cap_head))
            } else {
                let bytes = tail.lock().unwrap_or_else(|p| p.into_inner()).clone();
                let text =
                    cap_with_tail(&format!("exit {code}"), &String::from_utf8_lossy(&bytes));
                (code, "down", Some(text))
            }
        }
        Err(e) => (127, "down", Some(cap_head(&format!("spawn failed: {e}")))),
    };

    let elapsed = start.elapsed().as_millis() as u64;
    let _ = send_heartbeat(
        &target,
        status,
        report.as_deref(),
        Some(elapsed),
        f.timeout_ms,
    );
    Ok((code & 0xff) as u8)
}

fn usage() {
    println!(
        "oops-monitor - ultra-lightweight heartbeat reporter\n\n\
Usage:\n  \
oops-monitor ping --url <url> [--status up|down] [--msg <text>] [--ping <ms>] [--timeout <ms>]\n  \
oops-monitor until --url <url> --check-http <url> [--interval <ms>] [--deadline <ms>] [--timeout <ms>] [--msg <text>]\n  \
oops-monitor wrap --url <url> [--timeout <ms>] [--msg <text>] -- <command...>"
    );
}

fn main() -> ExitCode {
    let args: Vec<OsString> = env::args_os().collect();
    let Some(sub) = args.get(1).map(|s| s.to_string_lossy().into_owned()) else {
        usage();
        return ExitCode::from(2);
    };
    let rest = &args[2..];
    let res = match sub.as_str() {
        "-v" | "--version" => {
            println!("oops-monitor {VERSION} (rust)");
            Ok(0)
        }
        "-h" | "--help" => {
            usage();
            Ok(0)
        }
        "ping" => run_ping(rest),
        "until" => run_until(rest),
        "wrap" => run_wrap(rest),
        other => Err(format!("unknown subcommand: {other}")),
    };
    match res {
        Ok(code) => ExitCode::from(code),
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(2)
        }
    }
}
