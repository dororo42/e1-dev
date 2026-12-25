// One-time QR tickets.  The ticket file is a single line:
//     <48 lowercase hex chars> <unix-expiry-seconds>
// It is written atomically by shufflectl.sh ticket (control port) or by
// POST /api/ticket on 18090.  A successful /t/<ticket>/ entry consumes it by
// removing the file under a lock directory, so the same URL cannot be used
// twice.  The session cookie set after consumption is the normal 18090 auth
// cookie; the ticket itself never becomes a long-lived credential.
//
// Batch 1 additions (all backwards compatible with the one-line file):
//   * mint and consume share <file>.lock, so a re-issue can never delete a
//     ticket that another request is consuming;
//   * a stale lock (dead pid, or pid reused with a different /proc starttime)
//     older than LOCK_STALE_SECS is reclaimed once;
//   * re-issuing keeps the previous still-valid ticket in <file>.prev, which
//     consume() also accepts, so the QR already on screen keeps working for
//     the reuse window;
//   * read_checked() deletes an expired ticket when it is seen, so an expired
//     file does not linger on disk.

use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const LOCK_STALE_SECS: u64 = 10;
pub const DEFAULT_REUSE_WINDOW: u64 = 60;

pub struct Ticket {
    pub code: String,
    pub exp: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Consume {
    Ok(()),
    Expired,
    Invalid,
    Busy,
    Io,
}

#[derive(Debug, PartialEq, Eq)]
pub enum MintError {
    /// A still-valid ticket exists and the caller did not ask to force.
    Active { exp: u64 },
    /// Another request holds the mint/consume lock.
    Busy,
    /// Randomness or disk I/O failed.
    Io,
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

fn sidecar(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_os_string();
    s.push(".prev");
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

/// Read a ticket, deleting it when it has naturally expired.
pub fn read_checked(path: &Path) -> Option<Ticket> {
    let t = read(path)?;
    if t.exp <= now() {
        let _ = fs::remove_file(path);
        return None;
    }
    Some(t)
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

fn write_atomic(path: &Path, t: &Ticket) -> bool {
    if let Some(dir) = path.parent() {
        if fs::create_dir_all(dir).is_err() {
            return false;
        }
    }
    let mut tmp = path.as_os_str().to_os_string();
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    tmp.push(format!(".tmp.{}.{}", std::process::id(), nonce));
    let tmp = PathBuf::from(tmp);
    {
        let mut f = match fs::File::create(&tmp) {
            Ok(f) => f,
            Err(_) => return false,
        };
        if writeln!(f, "{} {}", t.code, t.exp).is_err() {
            let _ = fs::remove_file(&tmp);
            return false;
        }
        if f.sync_all().is_err() {
            let _ = fs::remove_file(&tmp);
            return false;
        }
    }
    let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    if fs::rename(&tmp, path).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

/// starttime field (22) of /proc/<pid>/stat, used to detect pid reuse.
fn starttime(pid: u32) -> Option<u64> {
    let s = fs::read_to_string(format!("/proc/{}/stat", pid)).ok()?;
    let rest = s.rsplit_once(')').map(|(_, r)| r)?;
    rest.split_whitespace().nth(19)?.parse().ok()
}

fn reclaim_enabled() -> bool {
    match std::env::var("E1RS_TICKET_LOCK_RECLAIM") {
        Ok(v) => v.trim() != "0",
        Err(_) => true,
    }
}

fn owner_text(nonce: u64) -> String {
    let pid = std::process::id();
    let start = starttime(pid).unwrap_or(0);
    format!(
        "pid {}\nstart {}\nowner {}\nnonce {}\n",
        pid,
        start,
        now(),
        nonce
    )
}

fn owner_field(text: &str, key: &str) -> u64 {
    text.lines()
        .find_map(|l| l.strip_prefix(key).and_then(|r| r.trim().parse().ok()))
        .unwrap_or(0)
}

fn random_nonce() -> u64 {
    let mut b = [0u8; 8];
    if fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .is_ok()
    {
        u64::from_ne_bytes(b) | 1
    } else {
        now() ^ (std::process::id() as u64).wrapping_mul(0x9e3779b97f4a7c15)
    }
}

struct LockGuard {
    path: PathBuf,
    nonce: u64,
}

impl Drop for LockGuard {
    fn drop(&mut self) {
        let text = fs::read_to_string(self.path.join("owner")).unwrap_or_default();
        if owner_field(&text, "nonce ") == self.nonce {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}

fn create_guard(lock: &Path) -> Option<LockGuard> {
    fs::create_dir(lock).ok()?;
    let nonce = random_nonce();
    let owner = lock.join("owner");
    let file = OpenOptions::new().write(true).create_new(true).open(&owner);
    match file {
        Ok(mut f) => {
            if writeln!(f, "{}", owner_text(nonce)).is_err() {
                let _ = fs::remove_dir_all(lock);
                return None;
            }
            let _ = f.sync_all();
            Some(LockGuard {
                path: lock.to_path_buf(),
                nonce,
            })
        }
        Err(_) => {
            let _ = fs::remove_dir_all(lock);
            None
        }
    }
}

/// Take the shared mint/consume lock.  An owner file is published atomically:
/// while it is absent, incomplete, or unparsable the lock is treated as live,
/// never as evidence that a dead process left it behind.
fn acquire(lock: &Path) -> Option<LockGuard> {
    if let Some(g) = create_guard(lock) {
        return Some(g);
    }
    if !reclaim_enabled() {
        return None;
    }
    let text = fs::read_to_string(lock.join("owner")).unwrap_or_default();
    let pid = owner_field(&text, "pid ");
    let start = owner_field(&text, "start ");
    let owner = owner_field(&text, "owner ");
    let nonce = owner_field(&text, "nonce ");
    let age = now().saturating_sub(owner);
    let known = pid > 0
        && pid <= u32::MAX as u64
        && start > 0
        && (nonce > 0 || owner > 0); /* legacy shell owner without nonce */
    let dead = match starttime(pid as u32) {
        None => true,
        Some(s) => s != start,
    };
    if known && dead && age >= LOCK_STALE_SECS {
        // Atomically claim the stale lock.  Only the winner of this rename
        // removes it, so two reclaimers cannot delete each other's new lock.
        let mut q = lock.as_os_str().to_os_string();
        q.push(format!(".quarantine.{}.{}", std::process::id(), random_nonce()));
        let quarantine = PathBuf::from(q);
        if fs::rename(lock, &quarantine).is_ok() {
            let _ = fs::remove_dir_all(&quarantine);
            return create_guard(lock);
        }
    }
    None
}

fn consume_one(path: &Path, code: &str) -> Consume {
    match read(path) {
        None => Consume::Invalid,
        Some(t) if t.exp <= now() => {
            let _ = fs::remove_file(path);
            Consume::Expired
        }
        Some(t) if t.code == code => match fs::remove_file(path) {
            Ok(()) => Consume::Ok(()),
            Err(_) => Consume::Io,
        },
        Some(_) => Consume::Invalid,
    }
}

/// Consume `code` at most once, checking the current ticket and the `.prev`
/// re-issue sidecar.  The lock directory is the atomic gate: two simultaneous
/// requests cannot both pass the re-read + remove sequence.
pub fn consume(path: &Path, code: &str) -> Consume {
    let lock = lock_path(path);
    let _guard = match acquire(&lock) {
        Some(g) => g,
        None => return Consume::Busy,
    };
    let first = consume_one(path, code);
    let out = match first {
        Consume::Ok(()) => Consume::Ok(()),
        Consume::Io => Consume::Io,
        other => {
            let second = consume_one(&sidecar(path), code);
            match second {
                Consume::Ok(()) => Consume::Ok(()),
                Consume::Io => Consume::Io,
                _ if matches!(other, Consume::Expired) || matches!(second, Consume::Expired) => {
                    Consume::Expired
                }
                _ => Consume::Invalid,
            }
        }
    };
    out
}

fn reuse_window() -> u64 {
    match std::env::var("E1RS_TICKET_REUSE_WINDOW") {
        Ok(v) => v.trim().parse().unwrap_or(DEFAULT_REUSE_WINDOW),
        Err(_) => DEFAULT_REUSE_WINDOW,
    }
}

/// Force a new ticket, keeping the previous still-valid one as `.prev` when
/// it has more than the reuse window left.
pub fn mint(path: &Path, ttl: u64) -> Option<Ticket> {
    mint_inner(path, ttl, 0, reuse_window()).ok()
}

/// Unauthenticated mint: refuse to replace a ticket that is still valid for
/// more than `min_remaining` seconds.
pub fn mint_checked(path: &Path, ttl: u64, min_remaining: u64) -> Result<Ticket, MintError> {
    mint_inner(path, ttl, min_remaining, reuse_window())
}

fn mint_inner(
    path: &Path,
    ttl: u64,
    min_remaining: u64,
    reuse_window: u64,
) -> Result<Ticket, MintError> {
    let lock = lock_path(path);
    let _guard = match acquire(&lock) {
        Some(g) => g,
        None => return Err(MintError::Busy),
    };
    let cur = read_checked(path);
    if let Some(t) = &cur {
        // min_remaining == 0 means force: only the unauthenticated caller
        // passes a guard (30 s), the control port may always replace.
        if min_remaining > 0 && t.exp.saturating_sub(now()) > min_remaining {
            return Err(MintError::Active { exp: t.exp });
        }
    }
    // Drop an expired sidecar, and keep the current ticket for the reuse
    // window so a QR that is already on screen still works.
    let prev_path = sidecar(path);
    match read(prev_path.as_path()) {
        Some(p) if p.exp <= now() => {
            let _ = fs::remove_file(&prev_path);
        }
        _ => {}
    }
    if let Some(t) = &cur {
        if t.exp.saturating_sub(now()) > reuse_window {
            if !write_atomic(&prev_path, t) {
                // Holding a stale sidecar is worse than none.
                let _ = fs::remove_file(&prev_path);
            }
        }
    }
    let code = match random_code() {
        Some(c) => c,
        None => return Err(MintError::Io),
    };
    let t = Ticket {
        code,
        exp: now().saturating_add(ttl.max(30)),
    };
    let ok = write_atomic(path, &t);
    if ok {
        Ok(t)
    } else {
        Err(MintError::Io)
    }
}

/// 6-char prefix for logs; the full ticket never goes to disk outside its file.
pub fn short(code: &str) -> &str {
    let n = code.len().min(6);
    &code[..n]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    fn tmpdir(tag: &str) -> PathBuf {
        let n = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d =
            std::env::temp_dir().join(format!("e1rs-ticket-{}-{}-{}", tag, std::process::id(), n));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn mint_then_consume_once() {
        let d = tmpdir("once");
        let p = d.join("ticket");
        let t = mint(&p, 300).unwrap();
        assert_eq!(t.code.len(), 48);
        let mode = fs::metadata(&p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(consume(&p, &t.code), Consume::Ok(()));
        assert_eq!(consume(&p, &t.code), Consume::Invalid);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn expired_is_deleted() {
        let d = tmpdir("exp");
        let p = d.join("ticket");
        fs::write(&p, format!("{} {}\n", "a".repeat(48), now() - 1)).unwrap();
        assert_eq!(consume(&p, &"a".repeat(48)), Consume::Expired);
        assert!(!p.exists());
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn concurrent_mint_has_one_final_ticket() {
        let d = tmpdir("mint-race");
        let p = Arc::new(d.join("ticket"));
        // Hold the lock before the minters start.  A mint only refuses while
        // another holder is live, and a spawn loop does not keep 16 threads
        // inside that window: on tmpfs the first mint returns in far less time
        // than spawning the rest takes, and every late arrival legitimately
        // mints again (the control port may always re-issue).  The lock was
        // never breached -- the old "exactly one of 16 succeeds" assertion
        // merely held on a disk-backed temp dir, where fsync stretched the
        // first mint past the spawn loop, and failed on tmpfs.
        let held = acquire(&lock_path(&p)).expect("the test must take the lock");
        let mut hs = Vec::new();
        for _ in 0..16 {
            let p = p.clone();
            hs.push(std::thread::spawn(move || mint(&p, 300)));
        }
        for h in hs {
            assert!(
                h.join().unwrap().is_none(),
                "a mint got through a live lock"
            );
        }
        assert!(!p.exists(), "a refused mint must not write a ticket");
        drop(held);
        // With the lock free again exactly this mint decides the ticket file.
        let t = mint(&p, 300).unwrap();
        assert_eq!(read(&p).unwrap().code, t.code);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn concurrent_consume_has_one_winner() {
        let d = tmpdir("race");
        let p = Arc::new(d.join("ticket"));
        let t = mint(&p, 300).unwrap();
        let wins = Arc::new(AtomicUsize::new(0));
        let mut hs = Vec::new();
        for _ in 0..32 {
            let p = p.clone();
            let code = t.code.clone();
            let wins = wins.clone();
            hs.push(std::thread::spawn(move || {
                if consume(&p, &code) == Consume::Ok(()) {
                    wins.fetch_add(1, Ordering::SeqCst);
                }
            }));
        }
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(wins.load(Ordering::SeqCst), 1);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn stale_lock_is_reclaimed() {
        let d = tmpdir("stale");
        let p = d.join("ticket");
        let t = mint(&p, 300).unwrap();
        let lock = lock_path(&p);
        fs::create_dir_all(&lock).unwrap();
        fs::write(
            lock.join("owner"),
            format!("pid 999999\nstart 1\nowner {}\nnonce 7\n", now() - 60),
        )
        .unwrap();
        assert_eq!(consume(&p, &t.code), Consume::Ok(()));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn live_lock_is_not_reclaimed() {
        let d = tmpdir("live");
        let p = d.join("ticket");
        let t = mint(&p, 300).unwrap();
        let lock = lock_path(&p);
        fs::create_dir_all(&lock).unwrap();
        fs::write(
            lock.join("owner"),
            format!(
                "pid {}\nstart {}\nowner {}\nnonce {}\n",
                std::process::id(),
                starttime(std::process::id()).unwrap_or(0),
                now(),
                9
            ),
        )
        .unwrap();
        assert_eq!(consume(&p, &t.code), Consume::Busy);
        assert!(p.exists());
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn reissue_keeps_prev_ticket() {
        let d = tmpdir("prev");
        let p = d.join("ticket");
        let a = mint(&p, 300).unwrap();
        let b = mint(&p, 300).unwrap();
        assert_ne!(a.code, b.code);
        assert_eq!(consume(&p, &a.code), Consume::Ok(()));
        assert_eq!(consume(&p, &b.code), Consume::Ok(()));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn checked_mint_refuses_active() {
        let d = tmpdir("active");
        let p = d.join("ticket");
        let a = mint(&p, 300).unwrap();
        match mint_checked(&p, 300, 30) {
            Err(MintError::Active { exp }) => assert_eq!(exp, a.exp),
            Err(MintError::Busy) => panic!("expected Active, got Busy"),
            Err(MintError::Io) => panic!("expected Active, got Io"),
            Ok(_) => panic!("expected Active, got a fresh ticket"),
        }
        // Same ticket is still usable.
        assert_eq!(consume(&p, &a.code), Consume::Ok(()));
        let _ = fs::remove_dir_all(&d);
    }
}
