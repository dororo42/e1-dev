// Tiny HTTP/1.1 subset: parse one request, answer with a small fixed set of
// headers, serve files with ETag/Last-Modified/304 and single-range 206.
// One request per connection (Connection: close) keeps the state machine
// trivial on a 512 MB device; browsers cope fine with it.

use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use crate::util::{http_date, percent_decode};

// Control-port contract (docs/control-contract.md, X-E1-Contract: 1).
// Every response carries X-E1-Status; callers that set it explicitly win,
// everything else falls back to the HTTP-code mapping below.
pub const CONTRACT_VERSION: &str = "1";
pub const ST_OK: &str = "ok";
pub const ST_BUSY: &str = "busy";
pub const ST_TIMEOUT: &str = "timeout";
pub const ST_DENIED: &str = "denied";
pub const ST_ERROR: &str = "error";

pub fn status_for(code: u16) -> &'static str {
    match code {
        200..=399 => ST_OK,
        400 | 401 | 403 | 404 | 405 | 413 | 416 | 422 => ST_DENIED,
        409 | 423 | 429 | 503 => ST_BUSY,
        504 => ST_TIMEOUT,
        _ => ST_ERROR,
    }
}

fn extra_has(extra: &[(&str, &str)], name: &str) -> bool {
    extra.iter().any(|(k, _)| k.eq_ignore_ascii_case(name))
}

pub struct Request {
    pub method: String,
    pub version: String,
    pub path: String,
    pub query: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Request {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    pub fn query_param(&self, name: &str) -> Option<String> {
        for pair in self.query.split('&') {
            let mut it = pair.splitn(2, '=');
            let k = it.next().unwrap_or("");
            if k == name {
                let v = it.next().unwrap_or("");
                return Some(v.replace('+', " "));
            }
        }
        None
    }
}

const MAX_REQUEST_LINE: usize = 8192;
const MAX_HEADER_LINE: usize = 8192;
const MAX_HEADER_BYTES: usize = 16 * 1024;

fn read_line_bounded<R: BufRead>(
    reader: &mut R,
    line: &mut String,
    max: usize,
) -> io::Result<usize> {
    line.clear();
    let n = reader.take((max + 1) as u64).read_line(line)?;
    if line.len() > max || (n > 0 && !line.ends_with('\n')) {
        return Ok(0);
    }
    Ok(n)
}

fn safe_header(k: &str, v: &str) -> bool {
    !k.is_empty()
        && !v.is_empty()
        && !k.chars().any(|c| c.is_control() || c == ':' || c == ' ')
        && !v.chars().any(|c| c == '\r' || c == '\n' || c == '\0')
}

fn body_limit_for(method: &str, path: &str) -> usize {
    match (method, path) {
        ("POST", "/api/cmd") => 256,
        ("POST", "/api/ticket") => 0,
        ("GET", _) | ("HEAD", _) => 0,
        _ => 4096,
    }
}

fn read_body<R: Read>(reader: &mut R, len: usize) -> io::Result<Option<Vec<u8>>> {
    let mut body = vec![0u8; len];
    let mut got = 0;
    while got < len {
        match reader.read(&mut body[got..])? {
            0 => return Ok(None),
            k => got += k,
        }
    }
    Ok(Some(body))
}

pub fn read_request(stream: &mut TcpStream) -> io::Result<Option<Request>> {
    stream.set_read_timeout(Some(std::time::Duration::from_secs(10)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();

    let n = read_line_bounded(&mut reader, &mut line, MAX_REQUEST_LINE)?;
    if n == 0 {
        return Ok(None);
    }
    let mut parts = line.trim_end().split(' ');
    let method = parts.next().unwrap_or("").to_string();
    let target = parts.next().unwrap_or("/").to_string();
    let version = parts.next().unwrap_or("HTTP/1.1").to_string();
    if method.is_empty() || !version.starts_with("HTTP/") {
        return Ok(None);
    }

    let (raw_path, query) = match target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (target, String::new()),
    };
    let path = match percent_decode(&raw_path) {
        Some(p) => p,
        None => return Ok(None),
    };

    let mut headers = Vec::new();
    let mut used = line.len();
    loop {
        let n = read_line_bounded(&mut reader, &mut line, MAX_HEADER_LINE)?;
        if n == 0 {
            break;
        }
        used += line.len();
        if used > MAX_HEADER_BYTES {
            return Ok(None);
        }
        if line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.push((k.trim().to_string(), v.trim().to_string()));
        }
    }

    let mut content_length: Option<usize> = None;
    for (k, v) in &headers {
        if k.eq_ignore_ascii_case("transfer-encoding") {
            return Ok(None);
        }
        if k.eq_ignore_ascii_case("content-length") {
            if content_length.is_some() {
                return Ok(None);
            }
            match v.trim().parse::<usize>() {
                Ok(len) => content_length = Some(len),
                Err(_) => return Ok(None),
            }
        }
    }
    let limit = body_limit_for(&method, &path);
    let body = match content_length {
        Some(len) if len > limit => return Ok(None),
        Some(len) => match read_body(&mut reader, len)? {
            Some(b) => b,
            None => return Ok(None),
        },
        None => Vec::new(),
    };

    Ok(Some(Request {
        method,
        version,
        path,
        query,
        headers,
        body,
    }))
}

pub fn write_simple(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    extra: &[(&str, &str)],
) -> io::Result<()> {
    let mut head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n",
        status,
        reason,
        content_type,
        body.len()
    );
    for (k, v) in extra {
        if safe_header(k, v) {
            head.push_str(&format!("{}: {}\r\n", k, v));
        }
    }
    if !extra_has(extra, "x-e1-status") {
        head.push_str(&format!("X-E1-Status: {}\r\n", status_for(status)));
    }
    if !extra_has(extra, "x-e1-contract") {
        head.push_str(&format!("X-E1-Contract: {}\r\n", CONTRACT_VERSION));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

pub fn write_head_only(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    headers: &[(String, String)],
) -> io::Result<()> {
    let mut has_status = false;
    let mut has_contract = false;
    let mut head = format!("HTTP/1.1 {} {}\r\nConnection: close\r\n", status, reason);
    for (k, v) in headers {
        if !safe_header(k, v) {
            continue;
        }
        if k.eq_ignore_ascii_case("x-e1-status") {
            has_status = true;
        }
        if k.eq_ignore_ascii_case("x-e1-contract") {
            has_contract = true;
        }
        head.push_str(&format!("{}: {}\r\n", k, v));
    }
    if !has_status {
        head.push_str(&format!("X-E1-Status: {}\r\n", status_for(status)));
    }
    if !has_contract {
        head.push_str(&format!("X-E1-Contract: {}\r\n", CONTRACT_VERSION));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes())?;
    stream.flush()
}

pub fn mime_for(path: &str) -> &'static str {
    let ext = path.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "js" | "mjs" => "application/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json",
        "txt" | "md" => "text/plain; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "ico" => "image/x-icon",
        "wav" => "audio/wav",
        "mp3" => "audio/mpeg",
        "ogg" | "oga" => "audio/ogg",
        "woff2" => "font/woff2",
        "wasm" => "application/wasm",
        "webmanifest" => "application/manifest+json",
        "webp" => "image/webp",
        _ => "application/octet-stream",
    }
}

/// Resolve `rel` under `root`, refusing `..` escapes and absolute paths.
pub fn safe_join(root: &Path, rel: &str) -> Option<PathBuf> {
    let rel = rel.trim_start_matches('/');
    if rel.is_empty() {
        return Some(root.join("index.html"));
    }
    let mut out = root.to_path_buf();
    for comp in rel.split('/') {
        if comp.is_empty() || comp == "." {
            continue;
        }
        if comp == ".." || comp.contains('\\') || comp.contains('\0') {
            return None;
        }
        out.push(comp);
    }
    Some(out)
}

struct RangeSpec {
    start: u64,
    end: u64, // inclusive
}

fn parse_range(header: &str, len: u64) -> Option<Result<RangeSpec, ()>> {
    let spec = header.trim().strip_prefix("bytes=")?;
    // Only a single range is implemented; fall back to 200 for lists.
    if spec.contains(',') {
        return None;
    }
    let (a, b) = spec.split_once('-')?;
    if a.is_empty() {
        let n: u64 = b.trim().parse().ok()?;
        if n == 0 || len == 0 {
            return Some(Err(()));
        }
        let n = n.min(len);
        return Some(Ok(RangeSpec {
            start: len - n,
            end: len - 1,
        }));
    }
    let start: u64 = a.trim().parse().ok()?;
    if start >= len {
        return Some(Err(()));
    }
    let end = if b.trim().is_empty() {
        len - 1
    } else {
        b.trim().parse::<u64>().ok()?.min(len - 1)
    };
    if end < start {
        return Some(Err(()));
    }
    Some(Ok(RangeSpec { start, end }))
}

pub fn serve_file(stream: &mut TcpStream, req: &Request, path: &Path) -> io::Result<()> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            return write_simple(
                stream,
                404,
                "Not Found",
                "text/plain; charset=utf-8",
                b"not found\n",
                &[],
            )
        }
        Err(_) => {
            return write_simple(
                stream,
                403,
                "Forbidden",
                "text/plain; charset=utf-8",
                b"forbidden\n",
                &[],
            )
        }
    };
    let meta = file.metadata()?;
    if !meta.is_file() {
        return write_simple(
            stream,
            404,
            "Not Found",
            "text/plain; charset=utf-8",
            b"not found\n",
            &[],
        );
    }
    let len = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let etag = format!("\"{:x}-{:x}\"", len, mtime);
    let mime = mime_for(path.to_string_lossy().as_ref());
    let cache = if mime.starts_with("text/html") {
        "no-cache"
    } else {
        "public, max-age=3600"
    };

    let mut headers: Vec<(String, String)> = vec![
        ("Content-Type".into(), mime.into()),
        ("ETag".into(), etag.clone()),
        ("Last-Modified".into(), http_date(mtime)),
        ("Cache-Control".into(), cache.into()),
        ("Accept-Ranges".into(), "bytes".into()),
    ];

    if req
        .header("if-none-match")
        .map(|v| v.split(',').any(|t| t.trim() == etag))
        .unwrap_or(false)
    {
        headers.push(("Content-Length".into(), "0".into()));
        return write_head_only(stream, 304, "Not Modified", &headers);
    }

    let range = req.header("range").and_then(|r| parse_range(r, len));

    match range {
        Some(Err(())) => {
            headers.push(("Content-Range".into(), format!("bytes */{}", len)));
            headers.push(("Content-Length".into(), "0".into()));
            write_head_only(stream, 416, "Range Not Satisfiable", &headers)
        }
        Some(Ok(r)) => {
            let n = r.end - r.start + 1;
            headers.push((
                "Content-Range".into(),
                format!("bytes {}-{}/{}", r.start, r.end, len),
            ));
            headers.push(("Content-Length".into(), n.to_string()));
            write_head_only(stream, 206, "Partial Content", &headers)?;
            if req.method != "HEAD" {
                let mut f = file;
                f.seek(SeekFrom::Start(r.start))?;
                copy_exact(&mut f, stream, n)?;
            }
            Ok(())
        }
        None => {
            headers.push(("Content-Length".into(), len.to_string()));
            write_head_only(stream, 200, "OK", &headers)?;
            if req.method != "HEAD" {
                let mut f = file;
                copy_exact(&mut f, stream, len)?;
            }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn header_writer_rejects_crlf() {
        // The real writer needs a TcpStream; validate the shared helper here.
        assert!(safe_header("Location", "/ok"));
        assert!(!safe_header("Location", "/x\r\nX: y"));
        assert!(!safe_header("X: bad", "v"));
        assert!(!safe_header("Location", "bad\0header"));
    }

    #[test]
    fn request_line_limit_is_defined() {
        assert_eq!(MAX_REQUEST_LINE, 8192);
        assert!(MAX_REQUEST_LINE <= MAX_HEADER_BYTES);
    }

    #[test]
    fn body_limits_and_exact_reads() {
        use std::io::Cursor;
        assert_eq!(body_limit_for("POST", "/api/cmd"), 256);
        assert_eq!(body_limit_for("POST", "/api/ticket"), 0);
        assert_eq!(body_limit_for("GET", "/api/state"), 0);
        assert_eq!(read_body(&mut Cursor::new(b"play 1"), 6).unwrap(), Some(b"play 1".to_vec()));
        assert_eq!(read_body(&mut Cursor::new(b"play 1"), 8).unwrap(), None);
    }
}

fn copy_exact(f: &mut File, out: &mut TcpStream, mut n: u64) -> io::Result<()> {
    let mut buf = [0u8; 64 * 1024];
    while n > 0 {
        let want = n.min(buf.len() as u64) as usize;
        let got = f.read(&mut buf[..want])?;
        if got == 0 {
            break;
        }
        out.write_all(&buf[..got])?;
        n -= got as u64;
    }
    out.flush()
}
