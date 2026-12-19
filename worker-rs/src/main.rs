// Sylvie Rust worker for the GitHub Codespace.
// It sits in front of Ollama and gives Sylvie a small OpenAI-compatible API:
//   GET  /health              -> worker and Ollama status
//   GET  /v1/models           -> model list (OpenAI format)
//   POST /v1/chat/completions -> forwarded to Ollama
// It uses only the Rust standard library, so the build needs no crates.

use std::env;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const MAX_BODY: usize = 24 * 1024 * 1024;

struct Config {
    ollama_host: String,
    ollama_port: u16,
}

fn main() {
    let port: u16 = env::var("SYLVIE_WORKER_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(8642);
    let ollama_url = env::var("OLLAMA_URL").unwrap_or_else(|_| "http://127.0.0.1:11434".to_string());
    let (ollama_host, ollama_port) = parse_host_port(&ollama_url);
    let cfg = Arc::new(Config { ollama_host, ollama_port });
    println!("[sylvie-rust] listening on 127.0.0.1:{} -> ollama {}:{}", port, cfg.ollama_host, cfg.ollama_port);
    let listener = match TcpListener::bind(("127.0.0.1", port)) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("[sylvie-rust] bind failed: {}", e);
            std::process::exit(1);
        }
    };
    for stream in listener.incoming() {
        if let Ok(client) = stream {
            let cfg = Arc::clone(&cfg);
            thread::spawn(move || {
                let _ = handle(client, &cfg);
            });
        }
    }
}

fn parse_host_port(url: &str) -> (String, u16) {
    let rest = url.trim().trim_start_matches("http://").trim_start_matches("https://");
    let hostport = rest.split('/').next().unwrap_or("127.0.0.1:11434");
    match hostport.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse::<u16>().unwrap_or(11434)),
        None => (hostport.to_string(), 80),
    }
}

struct Request {
    method: String,
    path: String,
    body: Vec<u8>,
}

fn handle(mut client: TcpStream, cfg: &Config) -> std::io::Result<()> {
    let _ = client.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = client.set_write_timeout(Some(Duration::from_secs(120)));
    let req = match read_request(&mut client) {
        Ok(Some(r)) => r,
        Ok(None) => return Ok(()),
        Err(_) => return Ok(()),
    };
    let method = req.method.to_uppercase();
    let raw_path = req.path.split('?').next().unwrap_or("/");
    let trimmed = raw_path.trim_end_matches('/');
    let path_only = if trimmed.is_empty() { "/" } else { trimmed };

    if method == "OPTIONS" {
        return send(&mut client, 204, "text/plain", b"");
    }

    if method == "GET" && (path_only == "/" || path_only == "/health" || path_only == "/v1/health") {
        let up = http_request(cfg, "GET", "/api/tags", &[], &[]).map(|r| r.status == 200).unwrap_or(false);
        let json = format!("{{\"ok\":true,\"service\":\"sylvie-rust-worker\",\"engine\":\"rust\",\"ollama\":{}}}", up);
        return send(&mut client, 200, "application/json", json.as_bytes());
    }

    if method == "GET" && (path_only == "/models" || path_only == "/v1/models" || path_only == "/api/tags") {
        match http_request(cfg, "GET", "/api/tags", &[], &[]) {
            Ok(resp) if resp.status == 200 => {
                let text = String::from_utf8_lossy(&resp.body);
                let json = models_json(&text);
                return send(&mut client, 200, "application/json", json.as_bytes());
            }
            Ok(resp) => {
                let json = format!("{{\"error\":{{\"message\":\"Ollama returned HTTP {}\"}}}}", resp.status);
                return send(&mut client, 502, "application/json", json.as_bytes());
            }
            Err(e) => {
                let json = format!("{{\"error\":{{\"message\":\"Ollama is not reachable: {}\"}}}}", json_escape(&e.to_string()));
                return send(&mut client, 502, "application/json", json.as_bytes());
            }
        }
    }

    if method == "POST"
        && (path_only == "/v1/chat/completions"
            || path_only == "/chat/completions"
            || path_only == "/v1/completions"
            || path_only == "/completions"
            || path_only == "/v1/embeddings"
            || path_only == "/embeddings")
    {
        if req.body.len() > MAX_BODY {
            return send(&mut client, 413, "application/json", b"{\"error\":{\"message\":\"Request body is too large\"}}");
        }
        let target = if path_only.starts_with("/v1/") { path_only.to_string() } else { format!("/v1{}", path_only) };
        let body = ensure_json_body(&req.body);
        match http_request(cfg, "POST", &target, &[("Content-Type", "application/json")], &body) {
            Ok(resp) => {
                let ctype = resp.header("content-type").unwrap_or_else(|| "application/json".to_string());
                return send(&mut client, resp.status, &ctype, &resp.body);
            }
            Err(e) => {
                let json = format!("{{\"error\":{{\"message\":\"Ollama request failed: {}\"}}}}", json_escape(&e.to_string()));
                return send(&mut client, 502, "application/json", json.as_bytes());
            }
        }
    }

    send(&mut client, 404, "application/json", b"{\"error\":{\"message\":\"Not found. Try GET /health, GET /v1/models or POST /v1/chat/completions.\"}}")
}

fn ensure_json_body(body: &[u8]) -> Vec<u8> {
    // Ollama defaults to stream=false, but make it explicit in case a client leaves it out.
    let text = String::from_utf8_lossy(body);
    if text.contains("\"stream\"") {
        return body.to_vec();
    }
    let trimmed = text.trim_end();
    if trimmed.ends_with('}') {
        let mut out = trimmed[..trimmed.len() - 1].to_string();
        if !out.trim_end().ends_with('{') && !out.trim_end().ends_with(',') {
            out.push(',');
        }
        out.push_str("\"stream\":false}");
        return out.into_bytes();
    }
    body.to_vec()
}

fn models_json(tags: &str) -> String {
    let mut ids: Vec<String> = Vec::new();
    collect_json_strings(tags, "\"name\"", &mut ids);
    if ids.is_empty() {
        collect_json_strings(tags, "\"model\"", &mut ids);
    }
    ids.dedup();
    let mut data = String::new();
    for (i, id) in ids.iter().enumerate() {
        if i > 0 {
            data.push(',');
        }
        data.push_str(&format!("{{\"id\":\"{}\",\"object\":\"model\",\"created\":0,\"owned_by\":\"ollama\"}}", json_escape(id)));
    }
    format!("{{\"object\":\"list\",\"data\":[{}]}}", data)
}

fn collect_json_strings(text: &str, key: &str, out: &mut Vec<String>) {
    let bytes = text.as_bytes();
    let k = key.as_bytes();
    if bytes.len() < k.len() {
        return;
    }
    let mut i = 0;
    while i + k.len() < bytes.len() {
        if &bytes[i..i + k.len()] == k {
            let mut j = i + k.len();
            while j < bytes.len() && (bytes[j] == b' ' || bytes[j] == b':') {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'"' {
                j += 1;
                let start = j;
                while j < bytes.len() && bytes[j] != b'"' {
                    if bytes[j] == b'\\' {
                        j += 1;
                    }
                    j += 1;
                }
                let end = j.min(bytes.len());
                if start < end {
                    let val = String::from_utf8_lossy(&bytes[start..end]).to_string();
                    if !val.is_empty() {
                        out.push(val);
                    }
                }
                i = j;
                continue;
            }
        }
        i += 1;
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::new();
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 32 => out.push(' '),
            c => out.push(c),
        }
    }
    out
}

struct Response {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Response {
    fn header(&self, name: &str) -> Option<String> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.clone())
    }
}

fn http_request(cfg: &Config, method: &str, path: &str, headers: &[(&str, &str)], body: &[u8]) -> std::io::Result<Response> {
    let addr = format!("{}:{}", cfg.ollama_host, cfg.ollama_port);
    let mut stream = TcpStream::connect(&addr)?;
    stream.set_read_timeout(Some(Duration::from_secs(360)))?;
    stream.set_write_timeout(Some(Duration::from_secs(30)))?;
    let mut req = format!(
        "{} {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: sylvie-rust-worker\r\nAccept: application/json\r\nConnection: close\r\n",
        method, path, addr
    );
    for (k, v) in headers {
        req.push_str(&format!("{}: {}\r\n", k, v));
    }
    if !body.is_empty() || method == "POST" {
        req.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes())?;
    if !body.is_empty() {
        stream.write_all(body)?;
    }
    stream.flush()?;

    let mut raw: Vec<u8> = Vec::new();
    let mut buf = [0u8; 16 * 1024];
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                raw.extend_from_slice(&buf[..n]);
                if raw.len() > 64 * 1024 * 1024 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let (head_end, sep_len) = match find_bytes(&raw, b"\r\n\r\n") {
        Some(p) => (p, 4),
        None => match find_bytes(&raw, b"\n\n") {
            Some(p) => (p, 2),
            None => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Bad HTTP response from Ollama")),
        },
    };
    let head = String::from_utf8_lossy(&raw[..head_end]).to_string();
    let mut lines = head.split('\n');
    let status_line = lines.next().unwrap_or("").trim().to_string();
    let status: u16 = status_line.split_whitespace().nth(1).and_then(|v| v.parse().ok()).unwrap_or(502);
    let mut resp_headers: Vec<(String, String)> = Vec::new();
    for line in lines {
        let line = line.trim_end_matches('\r');
        if let Some((k, v)) = line.split_once(':') {
            resp_headers.push((k.trim().to_lowercase(), v.trim().to_string()));
        }
    }
    let mut body_bytes = raw[head_end + sep_len..].to_vec();
    let chunked = resp_headers.iter().any(|(k, v)| k == "transfer-encoding" && v.to_lowercase().contains("chunked"));
    if chunked {
        body_bytes = decode_chunked(&body_bytes);
    }
    Ok(Response { status, headers: resp_headers, body: body_bytes })
}

fn decode_chunked(data: &[u8]) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    let mut i = 0usize;
    loop {
        if i >= data.len() {
            break;
        }
        let rel = match find_bytes(&data[i..], b"\r\n") {
            Some(p) => p,
            None => break,
        };
        let line = String::from_utf8_lossy(&data[i..i + rel]);
        let size_text = line.split(';').next().unwrap_or("").trim();
        let size = match usize::from_str_radix(size_text, 16) {
            Ok(v) => v,
            Err(_) => break,
        };
        i += rel + 2;
        if size == 0 {
            break;
        }
        if i + size > data.len() {
            out.extend_from_slice(&data[i..]);
            break;
        }
        out.extend_from_slice(&data[i..i + size]);
        i += size + 2;
    }
    out
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn read_request(stream: &mut TcpStream) -> std::io::Result<Option<Request>> {
    let mut raw: Vec<u8> = Vec::new();
    let mut buf = [0u8; 4096];
    let head_end = loop {
        if let Some(p) = find_bytes(&raw, b"\r\n\r\n") {
            break p;
        }
        let n = stream.read(&mut buf)?;
        if n == 0 {
            return Ok(None);
        }
        raw.extend_from_slice(&buf[..n]);
        if raw.len() > 256 * 1024 {
            return Ok(None);
        }
    };
    let head = String::from_utf8_lossy(&raw[..head_end]).to_string();
    let mut lines = head.split('\n');
    let first = lines.next().unwrap_or("").trim().to_string();
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let path = parts.next().unwrap_or("/").to_string();
    let mut content_length = 0usize;
    for line in lines {
        let line = line.trim_end_matches('\r');
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse::<usize>().unwrap_or(0);
            }
        }
    }
    if content_length > MAX_BODY + 1024 {
        content_length = MAX_BODY + 1024;
    }
    let mut body: Vec<u8> = raw[head_end + 4..].to_vec();
    while body.len() < content_length {
        let need = (content_length - body.len()).min(16 * 1024);
        let n = stream.read(&mut buf[..need])?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&buf[..n]);
    }
    if body.len() > content_length {
        body.truncate(content_length);
    }
    Ok(Some(Request { method, path, body }))
}

fn send(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        413 => "Payload Too Large",
        502 => "Bad Gateway",
        _ => "OK",
    };
    let head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status, reason, content_type, body.len()
    );
    stream.write_all(head.as_bytes())?;
    if !body.is_empty() {
        stream.write_all(body)?;
    }
    let _ = stream.flush();
    Ok(())
}
