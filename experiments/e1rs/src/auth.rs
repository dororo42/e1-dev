// Access-code gate.  One shared secret, supplied as ?k=, cookie e1rs=, header
// X-E1RS-Token, or a /t/<code>/ path prefix (the form the QR encodes).

use crate::http::Request;

pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn cookie(req: &Request, name: &str) -> Option<String> {
    let raw = req.header("cookie")?;
    for part in raw.split(';') {
        let part = part.trim();
        if let Some(v) = part.strip_prefix(name).and_then(|r| r.strip_prefix('=')) {
            return Some(v.to_string());
        }
    }
    None
}

pub fn authorized(token: &str, req: &Request) -> bool {
    if token.is_empty() {
        return true;
    }
    if let Some(v) = req.query_param("k") {
        if ct_eq(v.as_bytes(), token.as_bytes()) {
            return true;
        }
    }
    if let Some(v) = cookie(req, "e1rs") {
        if ct_eq(v.as_bytes(), token.as_bytes()) {
            return true;
        }
    }
    if let Some(v) = req.header("x-e1rs-token") {
        if ct_eq(v.as_bytes(), token.as_bytes()) {
            return true;
        }
    }
    false
}

/// If the path starts with /t/<token>, strip that prefix and report it as
/// pre-authorised.  Returns the path to route and whether it matched.
pub fn strip_prefix(token: &str, path: &str) -> (String, bool) {
    if token.is_empty() {
        return (path.to_string(), false);
    }
    let mut it = path.splitn(4, '/');
    // "" / "t" / "<code>" / "<rest>"
    let _ = it.next();
    if it.next() != Some("t") {
        return (path.to_string(), false);
    }
    let code = match it.next() {
        Some(c) => c,
        None => return (path.to_string(), false),
    };
    if !ct_eq(code.as_bytes(), token.as_bytes()) {
        return (path.to_string(), false);
    }
    let rest = it.next().unwrap_or("");
    let rest = if rest.is_empty() {
        "/".to_string()
    } else {
        format!("/{}", rest)
    };
    (rest, true)
}
