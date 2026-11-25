//! Minimal localhost-only RFC 6455 WebSocket client with zero external dependencies.
//!
//! Connects exclusively to loopback addresses (`127.0.0.1`, `::1`, or `localhost`),
//! uses pure-Rust SHA-1 + Base64 for `Sec-WebSocket-Accept` verification, sends
//! masked client frames with no `Origin` header, enforces a 512 KiB frame bound,
//! and preserves partial buffers across timed reads so callers stay responsive.

use std::{
    fs::File,
    io::{ErrorKind, Read, Write},
    net::{SocketAddr, TcpStream, ToSocketAddrs},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};

/// Maximum RFC 6455 frame / reassembled message size (512 KiB).
pub const MAX_FRAME_SIZE: usize = 512 * 1024;
const MAX_HANDSHAKE_BYTES: usize = 16 * 1024;
const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const WRITE_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Debug, PartialEq, Eq)]
pub enum WsRead {
    Text(String),
    Timeout,
    Closed,
}

/// Validates that `host` is strictly a localhost literal (`127.0.0.1`, `::1`, or `localhost`).
pub fn validate_localhost(host: &str) -> Result<()> {
    match host {
        "127.0.0.1" | "::1" | "localhost" => Ok(()),
        _ => bail!(
            "inputkit host {host:?} is not allowed; only \"127.0.0.1\", \"::1\", or \"localhost\" may be used"
        ),
    }
}

fn resolve_localhost(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    validate_localhost(host)?;
    if port == 0 {
        bail!("inputkit port must be non-zero");
    }
    let addrs: Vec<SocketAddr> = (host, port)
        .to_socket_addrs()
        .with_context(|| format!("resolve {host}:{port}"))?
        .filter(|addr| addr.ip().is_loopback())
        .collect();
    if addrs.is_empty() {
        bail!("host {host:?} did not resolve to any loopback address");
    }
    Ok(addrs)
}

pub struct WsClient {
    stream: TcpStream,
    read_buf: Vec<u8>,
    fragmenting: bool,
    fragment_buf: Vec<u8>,
    current_timeout: Option<Duration>,
}

impl WsClient {
    /// Connects to a localhost WebSocket endpoint at `path` (e.g. `"/input"`).
    /// Deliberately omits the `Origin` header to match `@worklouder/input-kit`.
    pub fn connect_localhost(
        host: &str,
        port: u16,
        path: &str,
        connect_timeout: Duration,
    ) -> Result<Self> {
        let addrs = resolve_localhost(host, port)?;
        let mut last_err = None;
        let mut stream = None;
        for addr in addrs {
            match TcpStream::connect_timeout(&addr, connect_timeout) {
                Ok(s) => {
                    stream = Some(s);
                    break;
                }
                Err(err) => last_err = Some(err),
            }
        }
        let mut stream = stream.ok_or_else(|| {
            last_err
                .map(|e| anyhow!("connect to {host}:{port}: {e}"))
                .unwrap_or_else(|| anyhow!("connect to {host}:{port} failed"))
        })?;
        let _ = stream.set_nodelay(true);
        stream
            .set_read_timeout(Some(connect_timeout))
            .context("set handshake read timeout")?;
        stream
            .set_write_timeout(Some(WRITE_TIMEOUT))
            .context("set write timeout")?;

        let mut key_bytes = [0u8; 16];
        fill_random_bytes(&mut key_bytes);
        let ws_key = base64_encode(&key_bytes);
        let expected_accept = compute_accept_key(&ws_key);

        let host_header = if host == "::1" {
            format!("[::1]:{port}")
        } else {
            format!("{host}:{port}")
        };
        let request = format!(
            "GET {path} HTTP/1.1\r\n\
             Host: {host_header}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: {ws_key}\r\n\
             Sec-WebSocket-Version: 13\r\n\
             \r\n"
        );
        stream
            .write_all(request.as_bytes())
            .context("write WebSocket upgrade request")?;
        stream.flush().context("flush WebSocket upgrade request")?;

        // Read HTTP response headers, preserving any trailing WebSocket frame bytes.
        let mut buf = Vec::with_capacity(512);
        let mut chunk = [0u8; 1024];
        let header_end = loop {
            if let Some(pos) = find_header_end(&buf) {
                break pos;
            }
            if buf.len() >= MAX_HANDSHAKE_BYTES {
                bail!("WebSocket handshake response exceeded {MAX_HANDSHAKE_BYTES} bytes");
            }
            let n = stream
                .read(&mut chunk)
                .context("read WebSocket handshake response")?;
            if n == 0 {
                bail!("EOF during WebSocket handshake");
            }
            buf.extend_from_slice(&chunk[..n]);
        };

        let header_bytes = &buf[..header_end];
        let leftover = buf[header_end + 4..].to_vec();
        validate_handshake_response(header_bytes, &expected_accept)?;

        Ok(Self {
            stream,
            read_buf: leftover,
            fragmenting: false,
            fragment_buf: Vec::new(),
            current_timeout: Some(connect_timeout),
        })
    }

    pub fn send_text(&mut self, text: &str) -> Result<()> {
        let payload = text.as_bytes();
        if payload.len() > MAX_FRAME_SIZE {
            bail!(
                "outgoing WebSocket frame ({} bytes) exceeds limit ({MAX_FRAME_SIZE})",
                payload.len()
            );
        }
        self.write_masked_frame(0x1, payload)
    }

    pub fn send_close(&mut self) {
        let _ = self.write_masked_frame(0x8, &[]);
    }

    /// Reads the next complete UTF-8 text message, automatically answering Ping frames.
    /// Returns `WsRead::Timeout` without losing partial frame data if `timeout` elapses.
    pub fn read_text(&mut self, timeout: Duration) -> Result<WsRead> {
        let deadline = Instant::now() + timeout;
        let mut read_once = false;
        loop {
            match self.try_parse_frame()? {
                ParseStep::NeedMore => {
                    let remaining = if read_once {
                        let now = Instant::now();
                        if now >= deadline {
                            return Ok(WsRead::Timeout);
                        }
                        deadline - now
                    } else {
                        timeout
                    };
                    if self.current_timeout != Some(remaining) {
                        self.stream
                            .set_read_timeout(Some(remaining))
                            .context("set WebSocket read timeout")?;
                        self.current_timeout = Some(remaining);
                    }
                    read_once = true;
                    let mut tmp = [0u8; 4096];
                    match self.stream.read(&mut tmp) {
                        Ok(0) => return Ok(WsRead::Closed),
                        Ok(n) => {
                            self.read_buf.extend_from_slice(&tmp[..n]);
                        }
                        Err(err)
                            if matches!(
                                err.kind(),
                                ErrorKind::WouldBlock | ErrorKind::TimedOut
                            ) =>
                        {
                            return Ok(WsRead::Timeout);
                        }
                        Err(err) if err.kind() == ErrorKind::Interrupted => continue,
                        Err(err) => return Err(err).context("read WebSocket stream"),
                    }
                }
                ParseStep::Frame {
                    fin,
                    opcode,
                    payload,
                } => match opcode {
                    0x9 => {
                        // Ping -> reply with masked Pong echoing payload.
                        self.write_masked_frame(0xA, &payload)?;
                    }
                    0xA => {
                        // Pong -> ignore.
                    }
                    0x8 => {
                        // Close -> best-effort close reply.
                        self.send_close();
                        return Ok(WsRead::Closed);
                    }
                    0x1 => {
                        if self.fragmenting {
                            bail!("unexpected new text frame during fragmented message");
                        }
                        if fin {
                            let text = String::from_utf8(payload)
                                .context("WebSocket text frame is not valid UTF-8")?;
                            return Ok(WsRead::Text(text));
                        }
                        self.fragmenting = true;
                        self.fragment_buf = payload;
                    }
                    0x0 => {
                        if !self.fragmenting {
                            bail!("unexpected continuation frame without initial frame");
                        }
                        if self.fragment_buf.len() + payload.len() > MAX_FRAME_SIZE {
                            bail!(
                                "reassembled WebSocket message exceeds {MAX_FRAME_SIZE} byte limit"
                            );
                        }
                        self.fragment_buf.extend_from_slice(&payload);
                        if fin {
                            self.fragmenting = false;
                            let data = std::mem::take(&mut self.fragment_buf);
                            let text = String::from_utf8(data)
                                .context("reassembled WebSocket text is not valid UTF-8")?;
                            return Ok(WsRead::Text(text));
                        }
                    }
                    other => {
                        bail!("unsupported WebSocket opcode 0x{other:x}");
                    }
                },
            }
        }
    }

    fn try_parse_frame(&mut self) -> Result<ParseStep> {
        if self.read_buf.len() < 2 {
            return Ok(ParseStep::NeedMore);
        }
        let b0 = self.read_buf[0];
        let b1 = self.read_buf[1];
        let fin = (b0 & 0x80) != 0;
        let rsv = b0 & 0x70;
        let opcode = b0 & 0x0f;
        if rsv != 0 {
            bail!("unsupported WebSocket RSV bits 0x{rsv:x}");
        }
        let masked = (b1 & 0x80) != 0;
        if masked {
            bail!("RFC 6455 violation: server sent a masked WebSocket frame");
        }
        let len_code = b1 & 0x7f;
        let (header_len, payload_len): (usize, usize) = match len_code {
            0..=125 => (2, usize::from(len_code)),
            126 => {
                if self.read_buf.len() < 4 {
                    return Ok(ParseStep::NeedMore);
                }
                let len = u16::from_be_bytes([self.read_buf[2], self.read_buf[3]]);
                (4, usize::from(len))
            }
            127 => {
                if self.read_buf.len() < 10 {
                    return Ok(ParseStep::NeedMore);
                }
                let raw = u64::from_be_bytes([
                    self.read_buf[2],
                    self.read_buf[3],
                    self.read_buf[4],
                    self.read_buf[5],
                    self.read_buf[6],
                    self.read_buf[7],
                    self.read_buf[8],
                    self.read_buf[9],
                ]);
                let len =
                    usize::try_from(raw).map_err(|_| anyhow!("WebSocket frame length overflow"))?;
                (10, len)
            }
            _ => unreachable!(),
        };
        if opcode >= 0x8 && (!fin || payload_len > 125) {
            bail!(
                "invalid WebSocket control frame (opcode=0x{opcode:x}, fin={fin}, len={payload_len})"
            );
        }
        if payload_len > MAX_FRAME_SIZE {
            bail!("WebSocket frame ({payload_len} bytes) exceeds {MAX_FRAME_SIZE} byte limit");
        }
        let total = header_len
            .checked_add(payload_len)
            .ok_or_else(|| anyhow!("WebSocket frame size overflow"))?;
        if self.read_buf.len() < total {
            return Ok(ParseStep::NeedMore);
        }
        let payload = self.read_buf[header_len..total].to_vec();
        self.read_buf.drain(..total);
        Ok(ParseStep::Frame {
            fin,
            opcode,
            payload,
        })
    }

    fn write_masked_frame(&mut self, opcode: u8, payload: &[u8]) -> Result<()> {
        let mut mask = [0u8; 4];
        fill_random_bytes(&mut mask);

        let mut frame = Vec::with_capacity(14 + payload.len());
        frame.push(0x80 | (opcode & 0x0f));
        let len = payload.len();
        if len < 126 {
            frame.push(0x80 | (len as u8));
        } else if len <= u16::MAX as usize {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(len as u64).to_be_bytes());
        }
        frame.extend_from_slice(&mask);
        for (i, &byte) in payload.iter().enumerate() {
            frame.push(byte ^ mask[i & 3]);
        }
        self.stream
            .write_all(&frame)
            .context("write WebSocket frame")?;
        self.stream.flush().context("flush WebSocket frame")?;
        Ok(())
    }
}

enum ParseStep {
    NeedMore,
    Frame {
        fin: bool,
        opcode: u8,
        payload: Vec<u8>,
    },
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn validate_handshake_response(header_bytes: &[u8], expected_accept: &str) -> Result<()> {
    let text = std::str::from_utf8(header_bytes).context("handshake headers are not UTF-8")?;
    let mut lines = text.split("\r\n");
    let status = lines
        .next()
        .ok_or_else(|| anyhow!("empty WebSocket handshake response"))?;
    let mut status_parts = status.split_whitespace();
    let http_version = status_parts.next().unwrap_or("");
    let status_code = status_parts.next().unwrap_or("");
    if !http_version.eq_ignore_ascii_case("HTTP/1.1") || status_code != "101" {
        bail!("WebSocket upgrade rejected: {status:?}");
    }

    let mut upgrade_ok = false;
    let mut connection_ok = false;
    let mut accept_value = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim();
            let value = value.trim();
            if name.eq_ignore_ascii_case("upgrade") && value.eq_ignore_ascii_case("websocket") {
                upgrade_ok = true;
            } else if name.eq_ignore_ascii_case("connection")
                && value
                    .split(',')
                    .any(|token| token.trim().eq_ignore_ascii_case("upgrade"))
            {
                connection_ok = true;
            } else if name.eq_ignore_ascii_case("sec-websocket-accept") {
                accept_value = Some(value);
            }
        }
    }
    if !upgrade_ok {
        bail!("WebSocket handshake missing `Upgrade: websocket` header");
    }
    if !connection_ok {
        bail!("WebSocket handshake missing `Connection: Upgrade` header");
    }
    match accept_value {
        Some(actual) if actual == expected_accept => Ok(()),
        Some(actual) => bail!(
            "WebSocket `Sec-WebSocket-Accept` mismatch: expected {expected_accept:?}, got {actual:?}"
        ),
        None => bail!("WebSocket handshake missing `Sec-WebSocket-Accept` header"),
    }
}

/// Computes `Base64(SHA-1(key + WS_GUID))` per RFC 6455 §1.3.
pub fn compute_accept_key(sec_websocket_key: &str) -> String {
    let mut input = Vec::with_capacity(sec_websocket_key.len() + WS_GUID.len());
    input.extend_from_slice(sec_websocket_key.as_bytes());
    input.extend_from_slice(WS_GUID.as_bytes());
    base64_encode(&sha1(&input))
}

/// Pure-Rust SHA-1 (FIPS 180-4) used exclusively for RFC 6455 handshake verification.
pub fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x67452301;
    let mut h1: u32 = 0xEFCDAB89;
    let mut h2: u32 = 0x98BADCFE;
    let mut h3: u32 = 0x10325476;
    let mut h4: u32 = 0xC3D2E1F0;

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

/// Pure-Rust RFC 4648 standard Base64 encoder.
pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = if chunk.len() > 1 {
            u32::from(chunk[1])
        } else {
            0
        };
        let b2 = if chunk.len() > 2 {
            u32::from(chunk[2])
        } else {
            0
        };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn fill_random_bytes(dest: &mut [u8]) {
    if let Ok(mut f) = File::open("/dev/urandom")
        && f.read_exact(dest).is_ok()
    {
        return;
    }
    // Fallback PRNG only if /dev/urandom is unavailable.
    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as u64);
    let mut state = nanos
        ^ (u64::from(std::process::id()) << 32)
        ^ COUNTER
            .fetch_add(1, Ordering::Relaxed)
            .wrapping_mul(0x9E37_79B9_7F4A_7C15);
    for byte in dest.iter_mut() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        *byte = (state & 0xff) as u8;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc6455_accept_key_test_vector() {
        // RFC 6455 Section 1.3 example
        assert_eq!(
            compute_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn sha1_standard_vectors() {
        let hex = |bytes: [u8; 20]| bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        assert_eq!(hex(sha1(b"")), "da39a3ee5e6b4b0d3255bfef95601890afd80709");
        assert_eq!(
            hex(sha1(b"abc")),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
    }

    #[test]
    fn localhost_validation_rejects_remote_hosts() {
        assert!(validate_localhost("127.0.0.1").is_ok());
        assert!(validate_localhost("::1").is_ok());
        assert!(validate_localhost("localhost").is_ok());
        for bad in [
            "0.0.0.0",
            "::",
            "192.168.1.10",
            "127.0.0.2",
            "example.com",
            "localhost.localdomain",
            "",
        ] {
            assert!(validate_localhost(bad).is_err(), "should reject {bad:?}");
        }
    }

    #[test]
    fn ws_handles_ping_fragmented_text_and_rejects_oversized_frame() {
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();

        let server = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut req = Vec::new();
            let mut tmp = [0u8; 512];
            while !req.windows(4).any(|w| w == b"\r\n\r\n") {
                let n = s.read(&mut tmp).unwrap();
                req.extend_from_slice(&tmp[..n]);
            }
            let text = String::from_utf8(req).unwrap();
            let key = text
                .lines()
                .find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.trim()
                        .eq_ignore_ascii_case("sec-websocket-key")
                        .then(|| v.trim().to_owned())
                })
                .unwrap();
            let accept = compute_accept_key(&key);
            let resp = format!(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
            );
            s.write_all(resp.as_bytes()).unwrap();

            // 1. Send Ping ("hi")
            s.write_all(&[0x89, 2, b'h', b'i']).unwrap();
            // 2. Send fragmented text ("hel" + "lo")
            s.write_all(&[0x01, 3, b'h', b'e', b'l']).unwrap();
            s.write_all(&[0x80, 2, b'l', b'o']).unwrap();
            s.flush().unwrap();

            // Read client masked Pong ("hi")
            let mut pong = [0u8; 8];
            s.read_exact(&mut pong).unwrap();
            assert_eq!(pong[0], 0x8A);
            assert_eq!(pong[1], 0x82);
            let mask = &pong[2..6];
            let unmasked = [pong[6] ^ mask[0], pong[7] ^ mask[1]];
            assert_eq!(&unmasked, b"hi");

            // 3. Send oversized frame header (512 KiB + 1)
            let too_big = (MAX_FRAME_SIZE as u64) + 1;
            let mut hdr = vec![0x81, 127];
            hdr.extend_from_slice(&too_big.to_be_bytes());
            let _ = s.write_all(&hdr);
            let _ = s.flush();
        });

        let mut client =
            WsClient::connect_localhost("127.0.0.1", port, "/input", Duration::from_secs(2))
                .unwrap();
        assert_eq!(
            client.read_text(Duration::from_secs(2)).unwrap(),
            WsRead::Text("hello".into())
        );
        assert!(client.read_text(Duration::from_secs(2)).is_err());
        server.join().unwrap();
    }
}
