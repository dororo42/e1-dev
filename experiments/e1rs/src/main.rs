// e1rs — PoC server for the E1: static files with Range/cache headers,
// access-code gate, WebSocket channel fed by the picoloop BLE-MIDI fifo.
// std-only on purpose: the cross build must work on a host whose proxy
// blocks crates.io.

mod auth;
mod http;
mod log;
mod midi;
mod net;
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
const MAX_CONN: usize = 64;

struct Config {
    bind: String,
    token: String,
    root: Option<PathBuf>,
    midi_fifo: String,
    cmd_fifo: String,
    demo: bool,
}

fn main() {
    let cfg = Arc::new(Config {
        bind: env::var("E1RS_BIND").unwrap_or_else(|_| "0.0.0.0:18090".into()),
        token: env::var("E1RS_TOKEN").unwrap_or_default(),
        root: env::var("E1RS_ROOT").ok().filter(|s| !s.is_empty()).map(PathBuf::from),
        midi_fifo: env::var("E1RS_MIDI_FIFO")
            .unwrap_or_else(|_| "/tmp/e1-picoloop-midi.fifo".into()),
        cmd_fifo: env::var("E1RS_CMD_FIFO").unwrap_or_else(|_| "/tmp/e1-cmd.fifo".into()),
        demo: env::var("E1RS_DEMO").map(|v| v == "1").unwrap_or(false),
    });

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
        "listening on {} root={:?} auth={} demo={}",
        cfg.bind,
        cfg.root,
        if cfg.token.is_empty() { "off" } else { "on" },
        cfg.demo
    ));

    let start = SystemTime::now();
    let live = Arc::new(AtomicUsize::new(0));
    loop {
        let (stream, peer) = match listener.accept() {
            Ok(x) => x,
            Err(_) => continue,
        };
        if live.load(Ordering::Relaxed) >= MAX_CONN {
            let _ = stream.shutdown(Shutdown::Both);
            continue;
        }
        live.fetch_add(1, Ordering::Relaxed);
        let cfg = cfg.clone();
        let hub = hub.clone();
        let midi = midi.clone();
        let live = live.clone();
        std::thread::spawn(move || {
            handle(stream, peer, &cfg, hub, midi, start);
            live.fetch_sub(1, Ordering::Relaxed);
        });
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
    let req = match http::read_request(&mut stream) {
        Ok(Some(r)) => r,
        _ => {
            let _ = http::write_simple(
                &mut stream,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"bad request\n",
                &[],
            );
            return;
        }
    };

    let (path, pre) = auth::strip_prefix(&cfg.token, &req.path);
    if !pre && !auth::authorized(&cfg.token, &req) {
        log::line(&format!("{} {} 401", peer, req.path));
        let _ = http::write_simple(
            &mut stream,
            401,
            "Unauthorized",
            "text/plain; charset=utf-8",
            b"access code required\n",
            &[("Cache-Control", "no-store")],
        );
        return;
    }

    let status = route(&mut stream, &req, &path, cfg, &hub, &midi, start);
    log::line(&format!("{} {} {} {}", peer, req.method, path, status));
}

fn route(
    stream: &mut TcpStream,
    req: &Request,
    path: &str,
    cfg: &Config,
    hub: &Arc<Hub>,
    midi: &Arc<Midi>,
    start: SystemTime,
) -> u16 {
    match path {
        "/ws" => {
            match ws::handshake(stream, req) {
                Ok(true) => {
                    let (id, rx) = hub.subscribe();
                    match stream.try_clone() {
                        Ok(s) => {
                            let _ = ws::serve(s, hub.clone(), id, rx);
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
                    &[("Allow", "POST")],
                );
                return 405;
            }
            let mut body = String::from_utf8_lossy(&req.body).to_string();
            if !body.ends_with('\n') {
                body.push('\n');
            }
            match midi::write_cmd(&cfg.cmd_fifo, &body) {
                Ok(()) => {
                    let _ = http::write_simple(
                        stream,
                        200,
                        "OK",
                        "text/plain; charset=utf-8",
                        b"ok\n",
                        &[("Cache-Control", "no-store")],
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
                        &[("Cache-Control", "no-store")],
                    );
                    503
                }
            }
        }
        "/" | "/index.html" => {
            let headers = [("Cache-Control", "no-cache"), ("ETag", "\"e1rs-poc-1\"")];
            if req
                .header("if-none-match")
                .map(|v| v.contains("e1rs-poc-1"))
                .unwrap_or(false)
            {
                let _ = http::write_head_only(
                    stream,
                    304,
                    "Not Modified",
                    &[("ETag".to_string(), "\"e1rs-poc-1\"".to_string())],
                );
                return 304;
            }
            if req.method == "HEAD" {
                let h: Vec<(String, String)> = vec![
                    ("Content-Type".into(), "text/html; charset=utf-8".into()),
                    ("Content-Length".into(), PAGE.len().to_string()),
                    ("Cache-Control".into(), "no-cache".into()),
                    ("ETag".into(), "\"e1rs-poc-1\"".into()),
                ];
                let _ = http::write_head_only(stream, 200, "OK", &h);
            } else {
                let _ = http::write_simple(
                    stream,
                    200,
                    "OK",
                    "text/html; charset=utf-8",
                    PAGE.as_bytes(),
                    &headers,
                );
            }
            200
        }
        "/favicon.ico" => {
            let _ = http::write_head_only(stream, 204, "No Content", &[]);
            204
        }
        _ => match &cfg.root {
            Some(root) => match http::safe_join(root, path) {
                Some(p) if p.is_file() => match http::serve_file(stream, req, &p) {
                    Ok(()) => 200,
                    Err(_) => 500,
                },
                _ => {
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
