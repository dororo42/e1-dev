// WebSocket server side (RFC 6455) trimmed to what the E1 UI needs:
// handshake by hand, server->client text frames, ping keepalive, close
// detection.  Clients do not send payloads; incoming ping/pong/close are
// parsed and otherwise ignored.

use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::util::{base64, sha1};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const WS_QUEUE_LIMIT: usize = 64;
const WS_WRITE_TIMEOUT: Duration = Duration::from_secs(5);

struct Client {
    id: u64,
    tx: SyncSender<String>,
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

    pub fn subscribe(self: &Arc<Self>) -> (u64, Receiver<String>) {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::sync_channel(WS_QUEUE_LIMIT);
        self.clients.lock().unwrap().push(Client { id, tx });
        (id, rx)
    }

    pub fn unsubscribe(&self, id: u64) {
        self.clients.lock().unwrap().retain(|c| c.id != id);
    }

    pub fn broadcast(&self, text: &str) {
        let mut list = self.clients.lock().unwrap();
        list.retain(|c| match c.tx.try_send(text.to_string()) {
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

/// Complete the upgrade.  Returns false when the request is not a valid
/// WebSocket handshake (caller then answers 400).
pub fn handshake(stream: &mut TcpStream, req: &crate::http::Request) -> io::Result<bool> {
    let key = match req.header("sec-websocket-key") {
        Some(k) => k,
        None => return Ok(false),
    };
    let upgraded = req
        .header("upgrade")
        .map(|v| v.eq_ignore_ascii_case("websocket"))
        .unwrap_or(false);
    if !upgraded {
        return Ok(false);
    }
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
    rx: Receiver<String>,
    touch: bool,
) -> io::Result<()> {
    stream.set_nodelay(true).ok();
    // Clear the HTTP request read timeout before long-lived WS frame reads.
    // A dedicated reader thread blocks on the socket.  When the browser
    // goes away (or sends Close) it shuts the socket down, which also
    // unblocks the writer below.  Frame reads rely on socket shutdown, not
    // on the HTTP parsing timeout.
    stream.set_read_timeout(None)?;
    stream.set_write_timeout(Some(WS_WRITE_TIMEOUT))?;
    let mut rd = stream.try_clone()?;
    let killer = stream.try_clone()?;
    // crate::util::spawn, not std::thread::spawn: this thread exists once per
    // live WebSocket, so it is the one that multiplies against MAX_CONN.
    let reader = crate::util::spawn(move || loop {
        match read_frame(&mut rd) {
            Ok(Frame::Close) => break,
            Ok(_) => {
                // The browser answers the 15 s server ping with a Pong, so
                // every frame doubles as a heartbeat for the idle timer.
                if touch {
                    crate::util::touch_activity();
                }
            }
            Err(_) => break,
        }
    });

    loop {
        match rx.recv_timeout(Duration::from_secs(15)) {
            Ok(msg) => {
                if write_frame(&mut stream, 0x1, msg.as_bytes()).is_err() {
                    break;
                }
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

enum Frame {
    Text,
    Ping,
    Pong,
    Close,
    Other,
}

fn read_frame(stream: &mut TcpStream) -> io::Result<Frame> {
    let mut h = [0u8; 2];
    stream.read_exact(&mut h)?;
    let opcode = h[0] & 0x0f;
    let masked = h[1] & 0x80 != 0;
    let mut len = u64::from(h[1] & 0x7f);
    if len == 126 {
        let mut b = [0u8; 2];
        stream.read_exact(&mut b)?;
        len = u64::from(u16::from_be_bytes(b));
    } else if len == 127 {
        let mut b = [0u8; 8];
        stream.read_exact(&mut b)?;
        len = u64::from_be_bytes(b);
    }
    if len > 1024 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "frame too large",
        ));
    }
    let mut mask = [0u8; 4];
    if masked {
        stream.read_exact(&mut mask)?;
    }
    let mut payload = vec![0u8; len as usize];
    stream.read_exact(&mut payload)?;
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i & 3];
        }
    }
    Ok(match opcode {
        0x1 => Frame::Text,
        0x8 => Frame::Close,
        0x9 => Frame::Ping,
        0xA => Frame::Pong,
        _ => Frame::Other,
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
