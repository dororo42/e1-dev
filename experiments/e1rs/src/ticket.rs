// One-time QR tickets.  The ticket file is a single line:
//     <48 lowercase hex chars> <unix-expiry-seconds>
// It is written atomically by shufflectl.sh ticket (control port) or by
// POST /api/ticket on 18090.  A successful /t/<ticket>/ entry consumes it by
// removing the file under a lock directory, so the same URL cannot be used
// twice.  The session cookie set after consumption is the normal 18090 auth
// cookie; the ticket itself never becomes a long-lived credential.

use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub struct Ticket {
    pub code: String,
    pub exp: u64,
}

pub enum Consume {
    Ok(()),
    Expired,
    Invalid,
    Busy,
}

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn lock_path(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_os_string();
    s.push(".lock");
    PathBuf::from(s)
}

pub fn read(path: &Path) -> Option<Ticket> {
    let text = fs::read_to_string(path).ok()?;
    let mut it = text.split_whitespace();
    let code = it.next()?.to_string();
    let exp: u64 = it.next()?.parse().ok()?;
    if code.len() != 48 || !code.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    Some(Ticket { code, exp })
}

/// Generate 24 random bytes as 48 lowercase hex chars.
fn random_code() -> Option<String> {
    let mut buf = [0u8; 24];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .ok()?;
    let mut out = String::with_capacity(48);
    for b in buf {
        out.push_str(&format!("{:02x}", b));
    }
    Some(out)
}

/// Write a fresh ticket, replacing any previous one.  Temp+rename keeps a
/// reader from seeing a half-written line.
pub fn mint(path: &Path, ttl: u64) -> Option<Ticket> {
    let code = random_code()?;
    let exp = now().saturating_add(ttl.max(30));
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).ok()?;
    }
    let mut tmp = path.as_os_str().to_os_string();
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    tmp.push(format!(".tmp.{}.{}", std::process::id(), nonce));
    let tmp = PathBuf::from(tmp);
    {
        let mut f = fs::File::create(&tmp).ok()?;
        writeln!(f, "{} {}", code, exp).ok()?;
        f.sync_all().ok()?;
    }
    let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    if fs::rename(&tmp, path).is_err() {
        let _ = fs::remove_file(&tmp);
        return None;
    }
    Some(Ticket { code, exp })
}

/// Consume `code` at most once.  The lock directory is the atomic gate: two
/// simultaneous requests cannot both pass the re-read + remove sequence.
pub fn consume(path: &Path, code: &str) -> Consume {
    let lock = lock_path(path);
    if fs::create_dir(&lock).is_err() {
        return Consume::Busy;
    }
    let out = match read(path) {
        Some(t) if t.exp < now() => {
            let _ = fs::remove_file(path);
            Consume::Expired
        }
        Some(t) if t.code == code => {
            let _ = fs::remove_file(path);
            Consume::Ok(())
        }
        Some(_) => Consume::Invalid,
        None => Consume::Invalid,
    };
    let _ = fs::remove_dir(&lock);
    out
}
