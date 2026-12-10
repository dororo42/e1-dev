// MIDI side: read the byte stream the picoloop bridge writes into
// /tmp/e1-picoloop-midi.fifo, run a running-status state machine, and push
// each complete channel message to the WebSocket hub as JSON.  This mirrors
// the behaviour of the awk/hex->octal bridge used today (it emits raw MIDI
// bytes with a two-byte "80 80" prefix which the engine strips); the wire
// path into the fifo is unchanged, the browser just gets the parsed event
// instead of waiting for the state.json poll.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use crate::ws::Hub;

const O_NONBLOCK: i32 = 0o4000;

pub struct Midi {
    pub hub: Arc<Hub>,
    pub seq: AtomicU64,
}

impl Midi {
    pub fn publish(&self, status: u8, d1: u8, d2: u8) {
        let seq = self.seq.fetch_add(1, Ordering::Relaxed) + 1;
        let json = format!(
            "{{\"type\":\"midi\",\"seq\":{},\"status\":{},\"ch\":{},\"d1\":{},\"d2\":{}}}",
            seq,
            status,
            status & 0x0f,
            d1,
            d2
        );
        self.hub.broadcast(&json);
    }
}

/// Start the reader thread.  `demo` synthesises events so the page and the
/// WebSocket path can be exercised on the design host without BLE hardware.
pub fn spawn(path: String, demo: bool, midi: Arc<Midi>) {
    // Long-lived single reader, but it shares the process budget with every
    // connection thread, so it gets the same cap (see util::STACK_BYTES).
    crate::util::spawn(move || {
        if demo {
            demo_loop(&midi);
        } else {
            fifo_loop(&path, &midi);
        }
    });
}

fn fifo_loop(path: &str, midi: &Midi) {
    let mut parser = Parser::default();
    loop {
        let mut f = match File::open(path) {
            Ok(f) => f,
            Err(_) => {
                std::thread::sleep(Duration::from_millis(500));
                continue;
            }
        };
        let mut buf = [0u8; 512];
        loop {
            match f.read(&mut buf) {
                Ok(0) => break, // writer closed; wait for the next one
                Ok(n) => {
                    for &b in &buf[..n] {
                        parser.push(b, midi);
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn demo_loop(midi: &Midi) {
    // A little scale so the browser has something to render.  Status 0x90
    // (note on, channel 0) and 0x80 (note off) with 90 ms gaps.
    let notes = [60u8, 62, 64, 65, 67, 69, 71, 72];
    let mut i = 0usize;
    loop {
        let n = notes[i % notes.len()];
        midi.publish(0x90, n, 100);
        std::thread::sleep(Duration::from_millis(120));
        midi.publish(0x80, n, 0);
        std::thread::sleep(Duration::from_millis(80));
        i += 1;
    }
}

/// Channel-message state machine with running status, matching the engine's
/// parser (two data bytes for 0x8n/0x9n/0xAn/0xBn/0xEn, one for 0xCn/0xDn,
/// system messages dropped, sysex skipped up to 0xF7).
#[derive(Default)]
struct Parser {
    status: u8,
    left: u8,
    have: u8,
    data: [u8; 2],
    sysex: bool,
}

impl Parser {
    fn reset(&mut self) {
        self.status = 0;
        self.left = 0;
        self.have = 0;
    }

    fn push(&mut self, b: u8, midi: &Midi) {
        if self.sysex {
            if b == 0xF7 {
                self.sysex = false;
            }
            return;
        }
        if b >= 0xF0 {
            // System common / realtime: sysex is skipped, clock etc. dropped.
            if b == 0xF0 {
                self.sysex = true;
            }
            self.reset();
            return;
        }
        if b & 0x80 != 0 {
            let hi = b & 0xF0;
            self.status = b;
            self.left = if hi == 0xC0 || hi == 0xD0 { 1 } else { 2 };
            self.have = 0;
            return;
        }

        if self.status != 0 {
            if self.have < self.left {
                self.data[self.have as usize] = b;
                self.have += 1;
                if self.have == self.left {
                    let d2 = if self.left == 2 { self.data[1] } else { 0 };
                    midi.publish(self.status, self.data[0], d2);
                    // running status: keep status and width, clear the data
                    self.have = 0;
                }
            }
        }
    }
}

/// Append one line to the engine command fifo.  Non-blocking open: when the
/// engine is not running the open fails with ENXIO instead of hanging the
/// HTTP worker.
pub fn write_cmd(path: &str, body: &str) -> io::Result<()> {
    let meta = fs::metadata(path)?;
    if !meta.file_type().is_fifo() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a fifo"));
    }
    let trimmed = body.trim_end_matches(['\n', '\r']);
    if trimmed.is_empty() || trimmed.len() >= 200 || trimmed.contains(['\n', '\r']) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "bad command"));
    }
    let line = format!("{}\n", trimmed);
    let mut f = OpenOptions::new()
        .write(true)
        .custom_flags(O_NONBLOCK)
        .open(path)?;
    f.write_all(line.as_bytes())?;
    Ok(())
}
