// WebSocket server side (RFC 6455 subset) for the E1 UI:
// strict HTTP/1.1 upgrade validation, server->client text frames, Ping/Pong,
// Close echo, and explicit rejection of unsupported/opaque client frames.

use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::http::Request;
use crate::util::{base64, sha1};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const WS_QUEUE_LIMIT: usize = 64;
const WS_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const WS_MAX_PAYLOAD: u64 = 64 * 1024;
const WS_CONTROL_MAX: u64 = 125;
const WS_PING_INTERVAL: Duration = Duration::from_secs(15);

#[derive(Clone)]
pub enum Outgoing {
    Text(String),
    Pong(Vec<u8>),
    Close(Vec<u8>),
}

struct Client {
    id: u64,
    tx: SyncSender<Outgoing>,
}

/// Fan-out channel: every MIDI event / state change goes to each subscriber.
pub struct Hub {
    clients: Mutex<Vec<Client>>,
    next: AtomicU64,
    pub sent: AtomicU64,
}

impl Hub {
    pub fn new() -> Arc<Hub> {
        Arc::new(Hub {
            clients: Mutex::new(Vec::new()),
            next: AtomicU64::new(1),
            sent: AtomicU64::new(0),
        })
    }

    pub fn subscribe(self: &Arc<Self>) -> (u64, SyncSender<Outgoing>, Receiver<Outgoing>) {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::sync_channel(WS_QUEUE_LIMIT);
        self.clients.lock().unwrap().push(Client { id, tx: tx.clone() });
        (id, tx, rx)
    }

    pub fn unsubscribe(&self, id: u64) {
        self.clients.lock().unwrap().retain(|c| c.id != id);
    }

    pub fn broadcast(&self, text: &str) {
        let mut list = self.clients.lock().unwrap();
        list.retain(|c| match c.tx.try_send(Outgoing::Text(text.to_string())) {
            Ok(()) => true,
            Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => false,
        });
        if !list.is_empty() {
            self.sent.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn count(&self) -> usize {
        self.clients.lock().unwrap().len()
    }
}

fn invalid(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn has_token(header: &str, token: &str) -> bool {
    header
        .split(',')
        .any(|part| part.trim().eq_ignore_ascii_case(token))
}

/// RFC 6455 requires a 16-byte nonce encoded as base64 (24 chars, trailing ==).
fn valid_ws_key(key: &str) -> bool {
    let b = key.as_bytes();
    if b.len() != 24 || !key.ends_with("==") {
        return false;
    }
    let mut out = [0u8; 16];
    let mut acc = 0u32;
    let mut bits = 0u32;
    let mut o = 0usize;
    for &c in &b[..22] {
        let v = match c {
            b'A'..=b'Z' => (c - b'A') as u32,
            b'a'..=b'z' => (c - b'a') as u32 + 26,
            b'0'..=b'9' => (c - b'0') as u32 + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return false,
        };
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out[o] = (acc >> bits) as u8;
            o += 1;
        }
    }
    o == 16 && (acc & ((1u32 << bits) - 1)) == 0
}

pub fn handshake_valid(req: &Request) -> bool {
    if req.method != "GET" || req.version != "HTTP/1.1" {
        return false;
    }
    let key = match req.header("sec-websocket-key") {
        Some(k) if valid_ws_key(k) => k,
        _ => return false,
    };
    let upgrade = req
        .header("upgrade")
        .map(|v| has_token(v, "websocket"))
        .unwrap_or(false);
    let connection = req
        .header("connection")
        .map(|v| has_token(v, "upgrade"))
        .unwrap_or(false);
    let version = req
        .header("sec-websocket-version")
        .map(|v| v.trim() == "13")
        .unwrap_or(false);
    upgrade && connection && version
}

/// Complete the upgrade.  Returns false when the request is not a valid
/// WebSocket handshake (caller then answers 400).
pub fn handshake(stream: &mut TcpStream, req: &Request) -> io::Result<bool> {
    if !handshake_valid(req) {
        return Ok(false);
    }
    let key = req.header("sec-websocket-key").unwrap();
    let accept = base64(&sha1(format!("{}{}", key, WS_GUID).as_bytes()));
    let head = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n",
        accept
    );
    stream.write_all(head.as_bytes())?;
    stream.flush()?;
    Ok(true)
}

pub fn serve(
    mut stream: TcpStream,
    hub: Arc<Hub>,
    id: u64,
    ctl_tx: SyncSender<Outgoing>,
    rx: Receiver<Outgoing>,
    touch: bool,
) -> io::Result<()> {
    stream.set_nodelay(true).ok();
    // Clear the HTTP request read timeout before long-lived WS frame reads.
    // A dedicated reader thread blocks on the socket.  When the browser
    // goes away (or sends Close) it shuts the socket down, which also
    // unblocks the writer below.  Control frames share the subscriber queue
    // so Ping/Pong and Close wake the writer immediately without polling.
    stream.set_read_timeout(None)?;
    stream.set_write_timeout(Some(WS_WRITE_TIMEOUT))?;
    let mut rd = stream.try_clone()?;
    let killer = stream.try_clone()?;
    // crate::util::spawn, not std::thread::spawn: this thread exists once per
    // live WebSocket, so it is the one that multiplies against MAX_CONN.
    let reader = crate::util::spawn(move || loop {
        match read_frame(&mut rd) {
            Ok(Frame::Ping(payload)) => {
                if ctl_tx.send(Outgoing::Pong(payload)).is_err() {
                    break;
                }
                if touch {
                    crate::util::touch_activity();
                }
            }
            Ok(Frame::Close(payload)) => {
                let _ = ctl_tx.send(Outgoing::Close(payload));
                break;
            }
            Ok(Frame::Pong(_)) | Ok(Frame::Text(_)) => {
                // The browser answers the 15 s server ping with a Pong, so
                // every valid frame doubles as a heartbeat for the idle timer.
                if touch {
                    crate::util::touch_activity();
                }
            }
            Err(_) => {
                // Wake the writer immediately on a malformed/EOF frame; the
                // Hub still holds a tx clone, so channel disconnect alone
                // would otherwise wait for the 15 s ping interval.
                let _ = ctl_tx.send(Outgoing::Close(Vec::new()));
                break;
            }
        }
    });

    loop {
        match rx.recv_timeout(WS_PING_INTERVAL) {
            Ok(Outgoing::Text(msg)) => {
                if write_frame(&mut stream, 0x1, msg.as_bytes()).is_err() {
                    break;
                }
            }
            Ok(Outgoing::Pong(p)) => {
                if write_frame(&mut stream, 0xA, &p).is_err() {
                    break;
                }
            }
            Ok(Outgoing::Close(p)) => {
                let _ = write_frame(&mut stream, 0x8, &p);
                break;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if write_frame(&mut stream, 0x9, b"").is_err() {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }

    let _ = killer.shutdown(std::net::Shutdown::Both);
    let _ = reader.join();
    hub.unsubscribe(id);
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
enum Frame {
    Text(Vec<u8>),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close(Vec<u8>),
}

fn read_frame<R: Read>(stream: &mut R) -> io::Result<Frame> {
    let mut h = [0u8; 2];
    stream.read_exact(&mut h)?;
    let fin = h[0] & 0x80 != 0;
    if h[0] & 0x70 != 0 {
        return Err(invalid("reserved bits set"));
    }
    let opcode = h[0] & 0x0f;
    if h[1] & 0x80 == 0 {
        return Err(invalid("client frame must be masked"));
    }
    let is_control = opcode >= 0x8;
    if !matches!(opcode, 0x1 | 0x8 | 0x9 | 0xA) {
        return Err(invalid("unsupported opcode or continuation frame"));
    }
    if is_control && !fin {
        return Err(invalid("fragmented control frame"));
    }
    if !fin {
        return Err(invalid("fragmented data frame not supported"));
    }
    let len7 = u64::from(h[1] & 0x7f);
    let len = match len7 {
        0..=125 => len7,
        126 => {
            let mut b = [0u8; 2];
            stream.read_exact(&mut b)?;
            let n = u64::from(u16::from_be_bytes(b));
            if n < 126 {
                return Err(invalid("non-minimal frame length"));
            }
            n
        }
        127 => {
            let mut b = [0u8; 8];
            stream.read_exact(&mut b)?;
            let n = u64::from_be_bytes(b);
            if n < 65_536 {
                return Err(invalid("non-minimal frame length"));
            }
            n
        }
        _ => unreachable!(),
    };
    let max = if is_control { WS_CONTROL_MAX } else { WS_MAX_PAYLOAD };
    if len > max {
        return Err(invalid("frame too large"));
    }
    let mut mask = [0u8; 4];
    stream.read_exact(&mut mask)?;
    let mut payload = vec![0u8; len as usize];
    stream.read_exact(&mut payload)?;
    for (i, b) in payload.iter_mut().enumerate() {
        *b ^= mask[i & 3];
    }
    Ok(match opcode {
        0x1 => Frame::Text(payload),
        0x8 => Frame::Close(payload),
        0x9 => Frame::Ping(payload),
        0xA => Frame::Pong(payload),
        _ => unreachable!(),
    })
}

fn write_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) -> io::Result<()> {
    let mut head = Vec::with_capacity(10);
    head.push(0x80 | opcode);
    let len = payload.len();
    if len < 126 {
        head.push(len as u8);
    } else if len < 65_536 {
        head.push(126);
        head.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        head.push(127);
        head.extend_from_slice(&(len as u64).to_be_bytes());
    }
    stream.write_all(&head)?;
    stream.write_all(payload)?;
    stream.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(method: &str, version: &str) -> Request {
        Request {
            method: method.to_string(),
            version: version.to_string(),
            path: "/ws".to_string(),
            query: String::new(),
            headers: vec![
                ("Upgrade".into(), "websocket".into()),
                ("Connection".into(), "keep-alive, Upgrade".into()),
                ("Sec-WebSocket-Key".into(), "dGhlIHNhbXBsZSBub25jZQ==".into()),
                ("Sec-WebSocket-Version".into(), "13".into()),
            ],
            body: Vec::new(),
        }
    }

    #[test]
    fn handshake_requires_get_http11_and_version_13() {
        assert!(handshake_valid(&req("GET", "HTTP/1.1")));
        assert!(!handshake_valid(&req("POST", "HTTP/1.1")));
        assert!(!handshake_valid(&req("GET", "HTTP/1.0")));
        let mut r = req("GET", "HTTP/1.1");
        r.headers.retain(|(k, _)| k != "Sec-WebSocket-Version");
        assert!(!handshake_valid(&r));
        let mut r = req("GET", "HTTP/1.1");
        r.headers.retain(|(k, _)| k != "Connection");
        assert!(!handshake_valid(&r));
    }

    #[test]
    fn handshake_rejects_invalid_key() {
        let mut r = req("GET", "HTTP/1.1");
        for (_, v) in &mut r.headers {
            if v.eq_ignore_ascii_case("dGhlIHNhbXBsZSBub25jZQ==") {
                *v = "not-a-16-byte-nonce".into();
            }
        }
        assert!(!handshake_valid(&r));
    }

    #[test]
    fn masked_ping_pong_close_are_accepted() {
        let mut data = vec![0x89, 0x82, 1, 2, 3, 4];
        data.extend_from_slice(&[b'h' ^ 1, b'i' ^ 2]);
        assert_eq!(read_frame(&mut data.as_slice()).unwrap(), Frame::Ping(b"hi".to_vec()));
        let mut data = vec![0x8A, 0x80, 1, 2, 3, 4];
        assert_eq!(read_frame(&mut data.as_slice()).unwrap(), Frame::Pong(Vec::new()));
        let mut data = vec![0x88, 0x82, 1, 2, 3, 4, 0x03 ^ 1, 0xE8 ^ 2];
        assert_eq!(read_frame(&mut data.as_slice()).unwrap(), Frame::Close(vec![0x03, 0xE8]));
    }

    #[test]
    fn unsupported_and_malformed_frames_rejected() {
        let unmasked = [0x89, 0x00];
        assert!(read_frame(&mut unmasked.as_slice()).is_err());
        let rsv = [0xC9, 0x80, 1, 2, 3, 4];
        assert!(read_frame(&mut rsv.as_slice()).is_err());
        let fragmented = [0x01, 0x80, 1, 2, 3, 4];
        assert!(read_frame(&mut fragmented.as_slice()).is_err());
        let continuation = [0x80, 0x80, 1, 2, 3, 4];
        assert!(read_frame(&mut continuation.as_slice()).is_err());
        let binary = [0x82, 0x80, 1, 2, 3, 4];
        assert!(read_frame(&mut binary.as_slice()).is_err());
        let non_minimal = [0x81, 0xFE, 0x00, 0x7E, 1, 2, 3, 4];
        assert!(read_frame(&mut non_minimal.as_slice()).is_err());
        let big_ping = [0x89, 0xFE, 0x00, 0x7E, 1, 2, 3, 4];
        assert!(read_frame(&mut big_ping.as_slice()).is_err());
    }
}
