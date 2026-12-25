// e1rs — PoC server for the E1: static files with Range/cache headers,
// WebSocket channel fed by the picoloop BLE-MIDI fifo.  The LAN page is open
// by default (E1RS_AUTH=1 restores the access-code gate).
// std-only on purpose: the cross build must work on a host whose proxy
// blocks crates.io.

mod auth;
mod http;
mod log;
mod midi;
mod net;
mod ticket;
mod util;
mod ws;

use std::env;
use std::net::{Shutdown, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::SystemTime;

use http::Request;
use midi::Midi;
use ws::Hub;

const PAGE: &str = include_str!("../web/index.html");
const MANIFEST: &str = include_str!("../web/manifest.webmanifest");
const SERVICE_WORKER: &str = include_str!("../web/sw.js");
const PWA_JS: &str = include_str!("../web/e1-pwa.js");
const OFFLINE_HTML: &str = include_str!("../web/offline.html");
const ICON_192: &[u8] = include_bytes!("../web/icon-192.png");
const ICON_512: &[u8] = include_bytes!("../web/icon-512.png");
const MAX_CONN: usize = 64;
const TICKET_TTL: u64 = 300;
/// Unauthenticated mint refuses to replace a ticket valid for longer than
/// this many seconds; the caller gets 409 ticket_active instead.
const TICKET_ACTIVE_GUARD: u64 = 30;

/// In-process token bucket for POST /api/ticket (LAN mis-tap / light DoS,
/// not a defence against a real attacker).  Defaults: 2/s, burst 5, 30/min.
struct RateLimit {
    rate: f64,
    burst: f64,
    per_min: u32,
    tokens: f64,
    last: u64,
    minute: u64,
    count: u32,
}

impl RateLimit {
    fn from_env() -> RateLimit {
        let s = env::var("E1RS_TICKET_RATE").unwrap_or_else(|_| "2/5/30".into());
        let mut it = s.split('/');
        let rate: f64 = it.next().and_then(|v| v.trim().parse().ok()).unwrap_or(2.0);
        let burst: f64 = it.next().and_then(|v| v.trim().parse().ok()).unwrap_or(5.0);
        let per_min = it.next().and_then(|v| v.trim().parse().ok()).unwrap_or(30);
        let now = ticket::now();
        RateLimit {
            rate,
            burst: burst.max(1.0),
            per_min,
            tokens: burst.max(1.0),
            last: now,
            minute: now,
            count: 0,
        }
    }

    /// None = allowed; Some(retry_after_secs) = throttled.
    fn allow(&mut self) -> Option<u64> {
        if self.rate <= 0.0 && self.per_min == 0 {
            return None;
        }
        let now = ticket::now();
        let elapsed = now.saturating_sub(self.last) as f64;
        self.tokens = (self.tokens + elapsed * self.rate).min(self.burst);
        self.last = now;
        if self.tokens < 1.0 {
            let need = (1.0 - self.tokens) / self.rate.max(0.5);
            return Some(need.ceil().max(1.0) as u64);
        }
        if now.saturating_sub(self.minute) >= 60 {
            self.minute = now;
            self.count = 0;
        }
        if self.count >= self.per_min && self.per_min > 0 {
            return Some((60 - now.saturating_sub(self.minute)).max(1));
        }
        self.tokens -= 1.0;
        self.count += 1;
        None
    }
}

struct Config {
    bind: String,
    token: String,
    auth: bool,
    root: Option<PathBuf>,
    midi_fifo: String,
    cmd_fifo: String,
    ticket_file: Option<PathBuf>,
    ticket_ttl: u64,
    ticket_rate: std::sync::Mutex<RateLimit>,
    demo: bool,
}

fn main() {
    let cfg = Arc::new(Config {
        bind: env::var("E1RS_BIND").unwrap_or_else(|_| "0.0.0.0:18090".into()),
        token: token_from_env(),
        auth: auth_enabled(),
        root: env::var("E1RS_ROOT")
            .ok()
            .filter(|s| !s.is_empty())
            .map(PathBuf::from),
        midi_fifo: env::var("E1RS_MIDI_FIFO")
            .unwrap_or_else(|_| "/tmp/e1-picoloop-midi.fifo".into()),
        cmd_fifo: env::var("E1RS_CMD_FIFO").unwrap_or_else(|_| "/tmp/e1-cmd.fifo".into()),
        ticket_file: env::var("E1RS_TICKET_FILE")
            .ok()
            .filter(|s| !s.is_empty())
            .map(PathBuf::from),
        ticket_ttl: env::var("E1RS_TICKET_TTL")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
            .map(|v| v.clamp(30, 3600))
            .unwrap_or(TICKET_TTL),
        ticket_rate: std::sync::Mutex::new(RateLimit::from_env()),
        demo: env::var("E1RS_DEMO").map(|v| v == "1").unwrap_or(false),
    });

    if cfg.auth && cfg.token.is_empty() {
        log::line("E1RS_AUTH=1 but token is empty or unreadable; refusing to start");
        std::process::exit(2);
    }

    let hub = Hub::new();
    let midi = Arc::new(Midi {
        hub: hub.clone(),
        seq: 0.into(),
    });
    midi::spawn(cfg.midi_fifo.clone(), cfg.demo, midi.clone());

    let listener = match net::listen(&cfg.bind) {
        Ok(l) => l,
        Err(e) => {
            log::line(&format!("bind {} failed: {}", cfg.bind, e));
            std::process::exit(1);
        }
    };
    log::line(&format!(
        "listening on {} root={:?} auth={} token={} demo={}",
        cfg.bind,
        cfg.root,
        if cfg.auth { "on" } else { "off" },
        if cfg.token.is_empty() { "unset" } else { "set" },
        cfg.demo
    ));

    let start = SystemTime::now();
    let live = Arc::new(AtomicUsize::new(0));
    loop {
        let (stream, peer) = match listener.accept() {
            Ok(x) => x,
            Err(_) => continue,
        };
        if live
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| {
                if n < MAX_CONN {
                    Some(n + 1)
                } else {
                    None
                }
            })
            .is_err()
        {
            let _ = stream.shutdown(Shutdown::Both);
            continue;
        }
        let cfg = cfg.clone();
        let hub = hub.clone();
        let midi = midi.clone();
        let worker_live = live.clone();
        let worker = util::try_spawn(move || {
            handle(stream, peer, &cfg, hub, midi, start);
            worker_live.fetch_sub(1, Ordering::SeqCst);
        });
        if worker.is_err() {
            live.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

fn auth_config_ok(auth: bool, token: &str) -> bool {
    !auth || !token.is_empty()
}

fn token_from_env() -> String {
    let t = env::var("E1RS_TOKEN").unwrap_or_default();
    if !t.is_empty() {
        return t;
    }
    // The E1 launcher passes the e1web token by file so it never appears in
    // the process list.  First line, trimmed; empty on any error (auth off).
    match env::var("E1RS_TOKEN_FILE") {
        Ok(p) if !p.is_empty() => std::fs::read_to_string(p)
            .map(|s| s.lines().next().unwrap_or("").trim().to_string())
            .unwrap_or_default(),
        _ => String::new(),
    }
}

/// LAN-open by default: the ShuffleDrummer page is meant to be opened from a
/// phone on the station network without an access code.  Set E1RS_AUTH=1
/// (on/true/yes) to restore the token gate; /t/<token>/ keeps working in
/// either mode so old QR codes still land on the page.
fn auth_enabled() -> bool {
    match env::var("E1RS_AUTH") {
        Ok(v) => matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "on" | "true" | "yes"
        ),
        Err(_) => false,
    }
}

fn uptime(start: SystemTime) -> u64 {
    start.elapsed().map(|d| d.as_secs()).unwrap_or(0)
}

fn handle(
    mut stream: TcpStream,
    peer: std::net::SocketAddr,
    cfg: &Config,
    hub: Arc<Hub>,
    midi: Arc<Midi>,
    start: SystemTime,
) {
    // A preconnect or health probe may open the socket and send nothing;
    // read_request then hits EOF/timeout.  Close silently: answering such
    // idle sockets with 400 let a browser reuse a stale error as its
    // navigation response (Chromium does this with preconnected sockets).
    let req = match http::read_request(&mut stream) {
        Ok(Some(r)) => r,
        _ => return,
    };

    // LAN clients of the ShuffleDrummer page are live use of the device; the
    // launcher's own status polls arrive over loopback and never count.
    if !peer.ip().is_loopback() {
        util::touch_activity();
    }

    // Ticket minting must stay reachable from the expired-link page, which
    // has no credential yet.  It is a POST so a page prefetch cannot burn a
    // ticket.
    if req.path == "/api/ticket" {
        if req.method != "POST" {
            let _ = http::write_simple(
                &mut stream,
                405,
                "Method Not Allowed",
                "text/plain; charset=utf-8",
                b"POST only\n",
                &[
                    ("Allow", "POST"),
                    ("Cache-Control", "no-store"),
                    ("X-E1-Status", "denied"),
                ],
            );
            return;
        }
        if cfg.ticket_file.is_none() {
            let _ = http::write_simple(
                &mut stream,
                503,
                "Service Unavailable",
                "application/json; charset=utf-8",
                b"{\"ok\":false,\"status\":\"denied\",\"error\":\"ticket_unconfigured\"}\n",
                &[("Cache-Control", "no-store"), ("X-E1-Status", "denied")],
            );
            return;
        }
        let retry = cfg
            .ticket_rate
            .lock()
            .map(|mut rl| rl.allow())
            .unwrap_or(None);
        if let Some(secs) = retry {
            let body = format!(
                "{{\"ok\":false,\"status\":\"busy\",\"error\":\"rate_limited\",\"retry_after\":{}}}\n",
                secs
            );
            let retry_s = secs.to_string();
            let _ = http::write_simple(
                &mut stream,
                429,
                "Too Many Requests",
                "application/json; charset=utf-8",
                body.as_bytes(),
                &[
                    ("Cache-Control", "no-store"),
                    ("Retry-After", retry_s.as_str()),
                    ("X-E1-Status", "busy"),
                ],
            );
            log::line(&format!("{} /api/ticket 429 rate_limited", peer));
            return;
        }
        match &cfg.ticket_file {
            Some(p) => match ticket::mint_checked(p, cfg.ticket_ttl, TICKET_ACTIVE_GUARD) {
                Ok(t) => {
                    let body = format!(
                        "{{\"ok\":true,\"status\":\"ok\",\"ticket\":\"{}\",\"exp\":{},\"ttl\":{},\"url\":\"/t/{}/\"}}\n",
                        t.code, t.exp, cfg.ticket_ttl, t.code
                    );
                    let _ = http::write_simple(
                        &mut stream,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        body.as_bytes(),
                        &[("Cache-Control", "no-store"), ("X-E1-Status", "ok")],
                    );
                    log::line(&format!(
                        "{} /api/ticket 200 minted {}",
                        peer,
                        ticket::short(&t.code)
                    ));
                }
                Err(ticket::MintError::Active { exp }) => {
                    let wait = exp.saturating_sub(ticket::now()).max(1);
                    let body = format!(
                        "{{\"ok\":false,\"status\":\"busy\",\"error\":\"ticket_active\",\"exp\":{},\"retry_after\":{}}}\n",
                        exp, wait
                    );
                    let _ = http::write_simple(
                        &mut stream,
                        409,
                        "Conflict",
                        "application/json; charset=utf-8",
                        body.as_bytes(),
                        &[("Cache-Control", "no-store"), ("X-E1-Status", "busy")],
                    );
                    log::line(&format!("{} /api/ticket 409 ticket_active", peer));
                }
                Err(ticket::MintError::Busy) => {
                    let _ = http::write_simple(
                        &mut stream,
                        423,
                        "Locked",
                        "application/json; charset=utf-8",
                        b"{\"ok\":false,\"status\":\"busy\",\"error\":\"ticket_busy\",\"retry_after\":2}\n",
                        &[
                            ("Cache-Control", "no-store"),
                            ("Retry-After", "2"),
                            ("X-E1-Status", "busy"),
                        ],
                    );
                    log::line(&format!("{} /api/ticket 423 ticket_busy", peer));
                }
                Err(ticket::MintError::Io) => {
                    let _ = http::write_simple(
                        &mut stream,
                        500,
                        "Internal Server Error",
                        "application/json; charset=utf-8",
                        b"{\"ok\":false,\"status\":\"error\",\"error\":\"ticket_write_failed\"}\n",
                        &[("Cache-Control", "no-store"), ("X-E1-Status", "error")],
                    );
                    log::line(&format!("{} /api/ticket 500 ticket_write_failed", peer));
                }
            },
            None => {
                let _ = http::write_simple(
                    &mut stream,
                    503,
                    "Service Unavailable",
                    "application/json; charset=utf-8",
                    b"{\"ok\":false,\"status\":\"denied\",\"error\":\"ticket_unconfigured\"}\n",
                    &[("Cache-Control", "no-store"), ("X-E1-Status", "denied")],
                );
            }
        }
        return;
    }

    // /t/<ticket>/ is a one-time entry.  The ticket is consumed before the
    // redirect, so a copy of the URL on another phone gets the expired page.
    if let Some((code, dest)) = ticket_path(&req.path) {
        let result = match &cfg.ticket_file {
            Some(p) => ticket::consume(p, &code),
            None => ticket::Consume::Invalid,
        };
        match result {
            ticket::Consume::Ok(_) => {
                let mut headers = vec![
                    ("Location".to_string(), dest.clone()),
                    ("Cache-Control".to_string(), "no-store".to_string()),
                    ("X-E1-Status".to_string(), "ok".to_string()),
                ];
                if !cfg.token.is_empty() {
                    headers.push((
                        "Set-Cookie".to_string(),
                        format!("e1rs={}; Path=/; Max-Age=3600; SameSite=Lax", cfg.token),
                    ));
                }
                let _ = http::write_head_only(&mut stream, 302, "Found", &headers);
                log::line(&format!("{} /t/<ticket> 302 consumed", peer));
            }
            ticket::Consume::Io => {
                let _ = http::write_simple(
                    &mut stream,
                    500,
                    "Internal Server Error",
                    "application/json; charset=utf-8",
                    b"{\"ok\":false,\"status\":\"denied\",\"error\":\"ticket_io\"}\n",
                    &[("Cache-Control", "no-store"), ("X-E1-Status", "denied")],
                );
                log::line(&format!("{} /t/<ticket> 500 io", peer));
            }
            ticket::Consume::Busy => {
                write_ticket_page(
                    &mut stream,
                    409,
                    "链接正在使用",
                    "另一台设备正在打开这条链接，约 2 秒后重试；也可以点下面按钮生成一张新票据。",
                );
                log::line(&format!("{} /t/<ticket> 409 busy", peer));
            }
            ticket::Consume::Expired | ticket::Consume::Invalid => {
                let detail = if cfg.ticket_file.is_some() {
                    format!("这个二维码已使用或已过期（有效期 {} 秒）。", cfg.ticket_ttl)
                } else {
                    "此服务未配置一次性票据，请从启动器重新打开 ShuffleDrummer。".to_string()
                };
                write_ticket_page(&mut stream, 410, "链接已失效", &detail);
                log::line(&format!("{} /t/<ticket> 410 expired", peer));
            }
        }
        return;
    }

    // In ticket mode /t/<token>/ is deliberately no longer a long-lived
    // entry; old codes above get the expired page.  Without a ticket file
    // (manual test run) the legacy token path remains available.
    let (path, pre) = if cfg.ticket_file.is_some() {
        (req.path.clone(), false)
    } else {
        auth::strip_prefix(&cfg.token, &req.path)
    };
    if pre && !cfg.token.is_empty() {
        let cookie = format!("e1rs={}; Path=/; Max-Age=3600; SameSite=Lax", cfg.token);
        let headers = vec![
            ("Location".to_string(), safe_redirect(&path)),
            ("Set-Cookie".to_string(), cookie),
            ("Cache-Control".to_string(), "no-store".to_string()),
        ];
        let _ = http::write_head_only(&mut stream, 302, "Found", &headers);
        log::line(&format!("{} {} 302 token-entry", peer, req.path));
        return;
    }
    if !pre && cfg.auth && !auth::authorized(&cfg.token, &req) {
        log::line(&format!("{} {} 401", peer, req.path));
        let _ = http::write_simple(
            &mut stream,
            401,
            "Unauthorized",
            "text/plain; charset=utf-8",
            b"access code required\n",
            &[("Cache-Control", "no-store"), ("X-E1-Status", "denied")],
        );
        return;
    }

    let status = route(&mut stream, &req, &path, peer, cfg, &hub, &midi, start);
    log::line(&format!("{} {} {} {}", peer, req.method, path, status));
}

fn safe_redirect(path: &str) -> String {
    if path.starts_with('/')
        && !path.starts_with("//")
        && !path.contains('\\')
        && !path.contains('\r')
        && !path.contains('\n')
        && !path.contains('\0')
        && !path.split('/').any(|p| p == "..")
    {
        path.to_string()
    } else {
        "/".to_string()
    }
}

fn ticket_path(path: &str) -> Option<(String, String)> {
    let rest = path.strip_prefix("/t/")?;
    let code = rest.split('/').next().unwrap_or("");
    if code.len() != 48 || !code.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    // The QR entry always lands on the app root.  Never reflect user-controlled
    // tail bytes into Location, even after percent decoding in the parser.
    Some((code.to_string(), "/".to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ticket_path_accepts_only_48_hex_codes() {
        let good = "a".repeat(48);
        assert_eq!(
            ticket_path(&format!("/t/{}/", good)),
            Some((good.clone(), "/".to_string()))
        );
        assert_eq!(ticket_path("/t/short/"), None);
        assert_eq!(
            ticket_path(&format!("/t/{}/%0d%0aX:%20y", "a".repeat(48))),
            Some(("a".repeat(48), "/".to_string()))
        );
    }

    #[test]
    fn auth_config_fails_closed_when_explicit() {
        assert!(auth_config_ok(false, ""));
        assert!(!auth_config_ok(true, ""));
        assert!(auth_config_ok(true, "secret"));
    }

    #[test]
    fn redirect_targets_stay_local() {
        assert_eq!(safe_redirect("/index.html"), "/index.html");
        assert_eq!(safe_redirect("//evil.example"), "/");
        assert_eq!(safe_redirect("/x%0d%0aY: z"), "/x%0d%0aY: z");
        assert_eq!(safe_redirect("\\\\evil"), "/");
        assert_eq!(safe_redirect("/a/../b"), "/");
    }
}

fn write_ticket_page(stream: &mut TcpStream, status: u16, title: &str, detail: &str) {
    let body = format!(
        "<!doctype html><meta charset=\"utf-8\">\
<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\
<title>{title} - E1 ShuffleDrummer</title>\
<style>html,body{{margin:0;background:#0a0e12;color:#e6f0f6;font:16px/1.5 sans-serif}}\
main{{max-width:520px;margin:0 auto;padding:28px 18px}}h1{{font-size:22px;color:#ffb4b4}}\
p{{color:#9fb3c4}}button{{margin-top:18px;padding:12px 18px;border:0;border-radius:8px;\
background:#35e07a;color:#07110b;font-size:16px;font-weight:700}}\
code{{color:#35e07a}}#o{{color:#8fa3b5;font-size:13px;margin-top:12px;white-space:pre-wrap}}\
</style><main><h1>{title}</h1><p>{detail}</p>\
<p>点下面按钮生成一张新票据（数分钟内有效，只能用一次）；也可以回到 E1 启动器再点一次 ShuffleDrummer。</p>\
<button id=\"b\">重新生成链接</button><div id=\"o\"></div>\
<noscript><p>浏览器禁用了脚本：请回到 E1 启动器重新点一次 ShuffleDrummer。</p></noscript>\
<script>function msg(j){{if(!j)return'响应无法解析';if(j.error==='ticket_active'){{\
return'已有一张有效票据（约 '+(j.retry_after||2)+' 秒后可再生成），请用最新那张二维码。'}}\
if(j.error==='rate_limited')return'操作过于频繁，请 '+(j.retry_after||5)+' 秒后再试。';\
if(j.error==='ticket_busy')return'另一台设备正在生成票据，请约 2 秒后重试。';\
if(j.error==='ticket_unconfigured')return'服务未配置票据，请从启动器重新打开。';\
return'生成失败：'+(j.error||'unknown');}}\
document.getElementById('b').onclick=function(){{\
var b=this,o=document.getElementById('o');b.disabled=true;o.textContent='正在生成新链接…';\
fetch('/api/ticket',{{method:'POST',cache:'no-store'}}).then(function(r){{return r.json()}})\
.then(function(j){{if(j&&j.ok&&j.url){{location.href=j.url}}else{{b.disabled=false;o.textContent=msg(j)}}}})\
.catch(function(e){{b.disabled=false;o.textContent='无法连接服务：'+e}});}};\
</script></main>",
        title = title,
        detail = detail
    );
    let _ = http::write_simple(
        stream,
        status,
        if status == 410 { "Gone" } else { "Conflict" },
        "text/html; charset=utf-8",
        body.as_bytes(),
        &[
            ("Cache-Control", "no-store"),
            ("X-E1-Status", if status == 410 { "denied" } else { "busy" }),
        ],
    );
}

fn serve_bytes(
    stream: &mut TcpStream,
    req: &Request,
    content_type: &str,
    body: &[u8],
    extra: &[(&str, &str)],
) -> u16 {
    if req.method == "HEAD" {
        let mut headers: Vec<(String, String)> = vec![
            ("Content-Type".to_string(), content_type.to_string()),
            ("Content-Length".to_string(), body.len().to_string()),
        ];
        for (k, v) in extra {
            headers.push(((*k).to_string(), (*v).to_string()));
        }
        let _ = http::write_head_only(stream, 200, "OK", &headers);
    } else {
        let _ = http::write_simple(stream, 200, "OK", content_type, body, extra);
    }
    200
}

const PWA_TAGS: &str = concat!(
    "<meta name=\"theme-color\" content=\"#0a0e12\">",
    "<meta name=\"apple-mobile-web-app-capable\" content=\"yes\">",
    "<meta name=\"apple-mobile-web-app-status-bar-style\" content=\"black-translucent\">",
    "<meta name=\"apple-mobile-web-app-title\" content=\"ShuffleDrummer\">",
    "<link rel=\"manifest\" href=\"/manifest.webmanifest\">",
    "<link rel=\"apple-touch-icon\" href=\"/icon-192.png\">",
    "<link rel=\"icon\" type=\"image/png\" sizes=\"192x192\" href=\"/icon-192.png\">",
    "<script src=\"/e1-pwa.js\" defer></script>"
);

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() {
        return None;
    }
    hay.windows(needle.len()).position(|w| w == needle)
}

/// Inject the PWA links once, just before </head> (case-insensitive).  If the
/// page has no head, prepend the tags so the shell still installs.
fn inject_pwa(data: &[u8]) -> Vec<u8> {
    if find_bytes(data, b"manifest.webmanifest").is_some() {
        return data.to_vec();
    }
    let lower: Vec<u8> = data.iter().map(|b| b.to_ascii_lowercase()).collect();
    let at = find_bytes(&lower, b"</head>").unwrap_or(0);
    let mut out = Vec::with_capacity(data.len() + PWA_TAGS.len());
    out.extend_from_slice(&data[..at]);
    out.extend_from_slice(PWA_TAGS.as_bytes());
    out.extend_from_slice(&data[at..]);
    out
}

fn route(
    stream: &mut TcpStream,
    req: &Request,
    path: &str,
    peer: std::net::SocketAddr,
    cfg: &Config,
    hub: &Arc<Hub>,
    midi: &Arc<Midi>,
    start: SystemTime,
) -> u16 {
    match path {
        "/ws" => {
            match ws::handshake(stream, req) {
                Ok(true) => {
                    let (id, ctl_tx, rx) = hub.subscribe();
                    match stream.try_clone() {
                        Ok(s) => {
                            // Frames on the socket are the client heartbeat;
                            // keep the launcher awake for their lifetime.
                            let _ = ws::serve(s, hub.clone(), id, ctl_tx, rx, !peer.ip().is_loopback());
                            101
                        }
                        Err(_) => {
                            hub.unsubscribe(id);
                            500
                        }
                    }
                }
                _ => {
                    let _ = http::write_simple(
                        stream,
                        400,
                        "Bad Request",
                        "text/plain; charset=utf-8",
                        b"websocket handshake expected\n",
                        &[],
                    );
                    400
                }
            }
        }
        "/api/ping" => {
            let _ = http::write_simple(
                stream,
                200,
                "OK",
                "text/plain; charset=utf-8",
                b"pong\n",
                &[("Cache-Control", "no-store")],
            );
            200
        }
        "/api/state" => {
            let body = format!(
                "{{\"ok\":true,\"clients\":{},\"midi_seq\":{},\"uptime\":{},\"demo\":{}}}\n",
                hub.count(),
                midi.seq.load(Ordering::Relaxed),
                uptime(start),
                cfg.demo
            );
            let _ = http::write_simple(
                stream,
                200,
                "OK",
                "application/json",
                body.as_bytes(),
                &[("Cache-Control", "no-store")],
            );
            200
        }
        "/api/cmd" => {
            if req.method != "POST" {
                let _ = http::write_simple(
                    stream,
                    405,
                    "Method Not Allowed",
                    "text/plain; charset=utf-8",
                    b"POST only\n",
                    &[("Allow", "POST"), ("X-E1-Status", "denied")],
                );
                return 405;
            }
            let raw = String::from_utf8_lossy(&req.body).to_string();
            let trimmed = raw.trim_end_matches(['\n', '\r']);
            if trimmed.is_empty()
                || trimmed.len() >= 200
                || trimmed.chars().any(|c| c == '\n' || c == '\r')
            {
                let _ = http::write_simple(
                    stream,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"bad_command\n",
                    &[("Cache-Control", "no-store"), ("X-E1-Status", "denied")],
                );
                return 400;
            }
            let body = format!("{}\n", trimmed);
            match midi::write_cmd(&cfg.cmd_fifo, &body) {
                Ok(()) => {
                    let _ = http::write_simple(
                        stream,
                        200,
                        "OK",
                        "text/plain; charset=utf-8",
                        b"ok\n",
                        &[("Cache-Control", "no-store"), ("X-E1-Status", "ok")],
                    );
                    200
                }
                Err(_) => {
                    let _ = http::write_simple(
                        stream,
                        503,
                        "Service Unavailable",
                        "text/plain; charset=utf-8",
                        b"engine_not_running\n",
                        &[("Cache-Control", "no-store"), ("X-E1-Status", "busy")],
                    );
                    503
                }
            }
        }
        // Offline mirror parity: the original /tmp/review-sd server.py answers
        // these six endpoints with canned JSON for both GET and POST, and
        // /health.php with an empty 200.  Everything else stays static.
        "/save.php" | "/save_beat.php" | "/auth.php" | "/stats.php" | "/share.php"
        | "/_asset-check.php" => {
            if req.method != "GET" && req.method != "POST" {
                let _ = http::write_simple(
                    stream,
                    405,
                    "Method Not Allowed",
                    "text/plain; charset=utf-8",
                    b"GET or POST only\n",
                    &[("Allow", "GET, POST")],
                );
                return 405;
            }
            let body: &[u8] = match path {
                "/save_beat.php" => b"{\"ok\": false, \"error\": \"offline\"}",
                "/auth.php" => b"{\"ok\": false, \"logged\": false}",
                "/share.php" => b"{\"ok\": false}",
                _ => b"{}",
            };
            let _ = http::write_simple(
                stream,
                200,
                "OK",
                "application/json",
                body,
                &[("Cache-Control", "no-store")],
            );
            200
        }
        "/health.php" => {
            if req.method == "GET" {
                let _ =
                    http::write_simple(stream, 200, "OK", "text/plain; charset=utf-8", b"", &[]);
                200
            } else {
                let _ = http::write_simple(
                    stream,
                    404,
                    "Not Found",
                    "text/plain; charset=utf-8",
                    b"not found\n",
                    &[],
                );
                404
            }
        }
        "/" | "/index.html" => {
            // The deployed webroot may carry a real UI; the embedded page is
            // only the fallback.  The PWA tags are injected into the response
            // (not into the webroot file) so the original tree stays byte-
            // identical and can be replaced wholesale later.
            let body = if let Some(root) = &cfg.root {
                let idx = root.join("index.html");
                if idx.is_file() {
                    match std::fs::read(&idx) {
                        Ok(data) => inject_pwa(&data),
                        Err(_) => return 500,
                    }
                } else {
                    inject_pwa(PAGE.as_bytes())
                }
            } else {
                inject_pwa(PAGE.as_bytes())
            };
            serve_bytes(
                stream,
                req,
                "text/html; charset=utf-8",
                &body,
                &[("Cache-Control", "no-cache")],
            )
        }
        "/manifest.webmanifest" => serve_bytes(
            stream,
            req,
            "application/manifest+json",
            MANIFEST.as_bytes(),
            &[("Cache-Control", "no-cache")],
        ),
        "/sw.js" => serve_bytes(
            stream,
            req,
            "application/javascript; charset=utf-8",
            SERVICE_WORKER.as_bytes(),
            &[
                ("Cache-Control", "no-cache"),
                ("Service-Worker-Allowed", "/"),
            ],
        ),
        "/e1-pwa.js" => serve_bytes(
            stream,
            req,
            "application/javascript; charset=utf-8",
            PWA_JS.as_bytes(),
            &[("Cache-Control", "no-cache")],
        ),
        "/offline.html" => serve_bytes(
            stream,
            req,
            "text/html; charset=utf-8",
            OFFLINE_HTML.as_bytes(),
            &[("Cache-Control", "no-cache")],
        ),
        "/icon-192.png" => serve_bytes(
            stream,
            req,
            "image/png",
            ICON_192,
            &[("Cache-Control", "public, max-age=86400")],
        ),
        "/icon-512.png" => serve_bytes(
            stream,
            req,
            "image/png",
            ICON_512,
            &[("Cache-Control", "public, max-age=86400")],
        ),
        "/favicon.ico" => {
            // The mirror ships its own icon; keep the empty 204 only when the
            // webroot has none (the embedded fallback page has no asset).
            if let Some(root) = &cfg.root {
                let ico = root.join("favicon.ico");
                if ico.is_file() {
                    return match http::serve_file(stream, req, &ico) {
                        Ok(()) => 200,
                        Err(_) => 500,
                    };
                }
            }
            let _ = http::write_head_only(stream, 204, "No Content", &[]);
            204
        }
        _ => match &cfg.root {
            Some(root) => match http::safe_join(root, path) {
                Some(p) => {
                    // SimpleHTTPRequestHandler answered /dir/ with dir/index.html;
                    // keep that behaviour for the mirror's /guides/ link.
                    let p = if p.is_dir() { p.join("index.html") } else { p };
                    if p.is_file() {
                        match http::serve_file(stream, req, &p) {
                            Ok(()) => 200,
                            Err(_) => 500,
                        }
                    } else {
                        let _ = http::write_simple(
                            stream,
                            404,
                            "Not Found",
                            "text/plain; charset=utf-8",
                            b"not found\n",
                            &[],
                        );
                        404
                    }
                }
                None => {
                    let _ = http::write_simple(
                        stream,
                        404,
                        "Not Found",
                        "text/plain; charset=utf-8",
                        b"not found\n",
                        &[],
                    );
                    404
                }
            },
            None => {
                let _ = http::write_simple(
                    stream,
                    404,
                    "Not Found",
                    "text/plain; charset=utf-8",
                    b"not found\n",
                    &[],
                );
                404
            }
        },
    }
}
