use std::env;
use std::io::{self, Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::{Arc, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use rustls::pki_types::ServerName;
#[cfg(any(target_os = "linux", not(feature = "platform-verifier")))]
use rustls::RootCertStore;
use rustls::{ClientConfig, ClientConnection, StreamOwned};

const MAX_HEAD: usize = 64 * 1024;
const READ_STEP: usize = 4096;

pub struct Url {
    secure: bool,
    host: String,
    port: u16,
    target: String,
}

pub struct Reply {
    pub status: u16,
    location: Option<String>,
}

#[derive(Default)]
pub struct Client {
    tls: Option<Arc<ClientConfig>>,
}

struct Head {
    reply: Reply,
    body_at: usize,
}

impl Url {
    pub fn parse(text: &str) -> Result<Url, String> {
        let bad = || format!("not a usable http or https URL: {text}");
        if text.bytes().any(|b| b <= 32 || b == 127 || b == b'\\') {
            return Err(bad());
        }
        let (scheme, rest) = text.split_once("://").ok_or_else(bad)?;
        let secure = scheme.eq_ignore_ascii_case("https");
        if !secure && !scheme.eq_ignore_ascii_case("http") {
            return Err(bad());
        }
        let (authority, tail) = rest.split_at(rest.find(['/', '?', '#']).unwrap_or(rest.len()));
        if authority.contains('@') {
            return Err(bad());
        }
        let (host, after) = match authority.strip_prefix('[') {
            Some(inner) => inner.split_once(']').ok_or_else(bad)?,
            None => authority.split_at(authority.find(':').unwrap_or(authority.len())),
        };
        let port = match after.strip_prefix(':') {
            None if !after.is_empty() => return Err(bad()),
            None | Some("") => default_port(secure),
            Some(p) => p.parse().ok().filter(|p| *p > 0).ok_or_else(bad)?,
        };
        if host.is_empty() {
            return Err(bad());
        }
        let kept = tail.split('#').next().unwrap_or("");
        let slash = if kept.starts_with('/') { "" } else { "/" };
        Ok(Url { secure, host: host.into(), port, target: format!("{slash}{kept}") })
    }

    fn bracketed(&self) -> String {
        if self.host.contains(':') { format!("[{}]", self.host) } else { self.host.clone() }
    }

    fn endpoint(&self) -> String {
        format!("{}:{}", self.bracketed(), self.port)
    }

    fn authority(&self) -> String {
        if self.port == default_port(self.secure) { self.bracketed() } else { self.endpoint() }
    }

    fn site(&self) -> String {
        format!("{}://{}", if self.secure { "https" } else { "http" }, self.authority())
    }

    fn follow(&self, location: &str) -> Result<Url, String> {
        let mark = location.find([':', '/', '?', '#']).unwrap_or(location.len());
        if location[mark..].starts_with(':') {
            return Url::parse(location);
        }
        if location.starts_with("//") {
            return Url::parse(&format!("{}:{location}", if self.secure { "https" } else { "http" }));
        }
        let path = self.target.split('?').next().unwrap_or("/");
        let base = match location.chars().next() {
            Some('/') => "",
            Some('?') => path,
            Some('#') => &self.target,
            _ => &path[..path.rfind('/').map_or(0, |i| i + 1)],
        };
        let mut next = Url::parse(&format!("{}{base}{location}", self.site()))?;
        next.target = without_dots(&next.target);
        Ok(next)
    }
}

/// The target with its `.` and `..` segments resolved.
fn without_dots(target: &str) -> String {
    let (path, query) = target.split_at(target.find('?').unwrap_or(target.len()));
    let mut kept: Vec<&str> = Vec::new();
    let mut parts = path.split('/').skip(1).peekable();
    while let Some(part) = parts.next() {
        if part == ".." {
            kept.pop();
        } else if part != "." {
            kept.push(part);
        }
        if matches!(part, "." | "..") && parts.peek().is_none() {
            kept.push("");
        }
    }
    format!("/{}{query}", kept.join("/"))
}

fn default_port(secure: bool) -> u16 {
    if secure { 443 } else { 80 }
}

fn setting(upper: &str, lower: &str) -> Option<String> {
    [lower, upper]
        .iter()
        .filter_map(|name| env::var(name).ok())
        .map(|v| v.trim().to_string())
        .find(|v| !v.is_empty())
}

fn exempt(list: &str, url: &Url) -> bool {
    list.split(',').map(str::trim).any(|entry| {
        if entry == "*" {
            return true;
        }
        let (name, port) = match entry.rsplit_once(':').and_then(|(n, p)| Some((n, p.parse::<u16>().ok()?))) {
            Some((n, p)) if !n.contains(':') || n.ends_with(']') => (n, Some(p)),
            _ => (entry, None),
        };
        let name = name.trim_start_matches('[').trim_end_matches(']').trim_start_matches("*.").trim_start_matches('.');
        if name.is_empty() || port.is_some_and(|p| p != url.port) {
            return false;
        }
        let host = url.host.to_ascii_lowercase();
        let name = name.to_ascii_lowercase();
        host == name || host.strip_suffix(&name).is_some_and(|rest| rest.ends_with('.'))
    })
}

fn proxy_for(url: &Url) -> Result<Option<Url>, String> {
    let chosen = if url.secure { setting("HTTPS_PROXY", "https_proxy") } else { setting("HTTP_PROXY", "http_proxy") };
    let Some(text) = chosen.or_else(|| setting("ALL_PROXY", "all_proxy")) else { return Ok(None) };
    let loopback = url.host.eq_ignore_ascii_case("localhost") || url.host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback());
    if loopback || setting("NO_PROXY", "no_proxy").is_some_and(|list| exempt(&list, url)) {
        return Ok(None);
    }
    let proxy = Url::parse(&if text.contains("://") { text } else { format!("http://{text}") })?;
    if proxy.secure { Err("an https proxy is not supported".into()) } else { Ok(Some(proxy)) }
}

fn left(deadline: Instant) -> Result<Duration, String> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|d| !d.is_zero())
        .ok_or_else(|| "request timed out".into())
}

fn addresses(url: &Url, deadline: Instant) -> Result<Vec<SocketAddr>, String> {
    if let Ok(ip) = url.host.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, url.port)]);
    }
    let (tx, rx) = mpsc::channel();
    let name = (url.host.clone(), url.port);
    thread::Builder::new()
        .stack_size(256 * 1024)
        .spawn(move || tx.send(name.to_socket_addrs().map(|found| found.collect())))
        .map_err(|e| e.to_string())?;
    match rx.recv_timeout(left(deadline)?) {
        Ok(found) => found.map_err(|e| format!("cannot resolve {}: {e}", url.host)),
        Err(_) => Err("request timed out".into()),
    }
}

struct Wire {
    socket: TcpStream,
    deadline: Instant,
}

fn late(e: io::Error) -> io::Error {
    match e.kind() {
        io::ErrorKind::WouldBlock => io::Error::new(io::ErrorKind::TimedOut, "request timed out"),
        _ => e,
    }
}

impl Read for Wire {
    fn read(&mut self, into: &mut [u8]) -> io::Result<usize> {
        self.socket.set_read_timeout(Some(left(self.deadline).map_err(io::Error::other)?))?;
        self.socket.read(into).map_err(late)
    }
}

impl Write for Wire {
    fn write(&mut self, from: &[u8]) -> io::Result<usize> {
        self.socket.set_write_timeout(Some(left(self.deadline).map_err(io::Error::other)?))?;
        self.socket.write(from).map_err(late)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn dial(url: &Url, deadline: Instant) -> Result<Wire, String> {
    let mut last = format!("no address for {}", url.host);
    for address in addresses(url, deadline)? {
        match TcpStream::connect_timeout(&address, left(deadline)?) {
            Ok(socket) => {
                let _ = socket.set_nodelay(true);
                return Ok(Wire { socket, deadline });
            }
            Err(e) => last = e.to_string(),
        }
    }
    Err(last)
}

fn parse_status(line: &str) -> Option<u16> {
    let rest = line.strip_prefix("HTTP/1.1 ").or_else(|| line.strip_prefix("HTTP/1.0 "))?;
    let code = rest.split(' ').next()?;
    let digits = code.len() == 3 && code.bytes().all(|b| b.is_ascii_digit());
    code.parse().ok().filter(|status| digits && (100..600).contains(status) && *status != 101)
}

fn parse_head(raw: &[u8]) -> Result<Option<Head>, String> {
    let Some(end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
        return if raw.len() > MAX_HEAD { Err("response head is too large".into()) } else { Ok(None) };
    };
    let text = String::from_utf8_lossy(&raw[..end]);
    let mut lines = text.split("\r\n");
    let status = lines.next().and_then(parse_status).ok_or("response is not HTTP/1")?;
    let location = lines
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("location"))
        .map(|(_, value)| value.trim().into());
    Ok(Some(Head { reply: Reply { status, location }, body_at: end + 4 }))
}

fn exchange(wire: &mut (impl Read + Write), request: &[u8], tunnel: bool) -> Result<Reply, String> {
    wire.write_all(request).and_then(|()| wire.flush()).map_err(|e| e.to_string())?;
    let mut inbox = Vec::with_capacity(READ_STEP);
    let mut chunk = [0u8; READ_STEP];
    let step = if tunnel { 1 } else { READ_STEP };
    loop {
        while let Some(head) = parse_head(&inbox)? {
            if head.reply.status >= 200 {
                return Ok(head.reply);
            }
            inbox.drain(..head.body_at);
        }
        match wire.read(&mut chunk[..step]) {
            Ok(0) => return Err("connection closed before a response".into()),
            Ok(n) => inbox.extend_from_slice(&chunk[..n]),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e.to_string()),
        }
    }
}

fn request(url: &Url, body: Option<&str>, absolute: bool, agent: &str) -> Vec<u8> {
    let mut out = String::with_capacity(512);
    out.push_str(if body.is_some() { "POST " } else { "GET " });
    if absolute {
        out.push_str(&url.site());
    }
    out.push_str(&url.target);
    out.push_str(" HTTP/1.1\r\nHost: ");
    out.push_str(&url.authority());
    out.push_str("\r\nUser-Agent: ");
    out.push_str(agent);
    out.push_str("\r\nAccept: */*\r\nConnection: close\r\n");
    if let Some(b) = body {
        out.push_str("Content-Type: application/json\r\nContent-Length: ");
        out.push_str(&b.len().to_string());
        out.push_str("\r\n\r\n");
        out.push_str(b);
    } else {
        out.push_str("\r\n");
    }
    out.into_bytes()
}

#[cfg(feature = "platform-verifier")]
fn configure() -> Result<ClientConfig, String> {
    let provider = Arc::new(crate::provider());
    let builder = ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?;
    #[cfg(target_os = "linux")]
    if let Some(roots) = bundle_roots() {
        return Ok(builder.with_root_certificates(roots).with_no_client_auth());
    }
    use rustls_platform_verifier::BuilderVerifierExt;
    Ok(builder.with_platform_verifier().map_err(|e| e.to_string())?.with_no_client_auth())
}

#[cfg(all(feature = "platform-verifier", target_os = "linux"))]
fn bundle_roots() -> Option<RootCertStore> {
    use rustls::pki_types::{CertificateDer, pem::PemObject};
    if env::var_os("SSL_CERT_FILE").is_some() || env::var_os("SSL_CERT_DIR").is_some() {
        return None;
    }
    let pem = ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem"]
        .iter()
        .find_map(|path| std::fs::read(path).ok())?;
    let mut roots = RootCertStore::empty();
    let (added, _) = roots.add_parsable_certificates(CertificateDer::pem_slice_iter(&pem).filter_map(Result::ok));
    (added > 0).then_some(roots)
}

#[cfg(not(feature = "platform-verifier"))]
fn configure() -> Result<ClientConfig, String> {
    let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    Ok(ClientConfig::builder_with_provider(Arc::new(crate::provider()))
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?
        .with_root_certificates(roots)
        .with_no_client_auth())
}

impl Client {
    fn tls(&mut self) -> Result<Arc<ClientConfig>, String> {
        if let Some(ready) = &self.tls {
            return Ok(Arc::clone(ready));
        }
        let fresh = Arc::new(configure()?);
        self.tls = Some(Arc::clone(&fresh));
        Ok(fresh)
    }

    fn once(&mut self, url: &Url, body: Option<&str>, deadline: Instant, agent: &str) -> Result<Reply, String> {
        let proxy = proxy_for(url)?;
        let mut wire = dial(proxy.as_ref().unwrap_or(url), deadline)?;
        if !url.secure {
            return exchange(&mut wire, &request(url, body, proxy.is_some(), agent), false);
        }
        if proxy.is_some() {
            let end = url.endpoint();
            let reply = exchange(&mut wire, format!("CONNECT {end} HTTP/1.1\r\nHost: {end}\r\n\r\n").as_bytes(), true)?;
            if !(200..300).contains(&reply.status) {
                return Err(format!("the proxy refused the tunnel (HTTP {})", reply.status));
            }
        }
        let name = ServerName::try_from(url.host.clone()).map_err(|e| e.to_string())?;
        let session = ClientConnection::new(self.tls()?, name).map_err(|e| e.to_string())?;
        exchange(&mut StreamOwned::new(session, wire), &request(url, body, false, agent), false)
    }

    pub fn post(&mut self, url: &str, body: &str, limit: Duration, agent: &str) -> Result<Reply, String> {
        self.once(&Url::parse(url)?, Some(body), Instant::now() + limit, agent)
    }

    pub fn check(&mut self, url: &str, limit: Duration, agent: &str) -> Result<Reply, String> {
        let deadline = Instant::now() + limit;
        let mut at = Url::parse(url)?;
        for _ in 0..=5 {
            let reply = self.once(&at, None, deadline, agent)?;
            match &reply.location {
                Some(place) if matches!(reply.status, 301 | 302 | 303 | 307 | 308) => at = at.follow(place)?,
                _ => return Ok(reply),
            }
        }
        Err("too many redirects".into())
    }
}
