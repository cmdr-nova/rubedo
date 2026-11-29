use std::{env, str::FromStr, time::Duration};

use albedo_iroh::{
    CHUNK_SIZE, Headers, HttpRequest, MAX_BODY, MAX_SOCKET_MESSAGE, Response, Result, SocketKind,
    SocketMessage, read_socket_message, write_json, write_socket_message,
};
use futures_util::{SinkExt, StreamExt, stream};
use http::{HeaderMap, HeaderName, HeaderValue, Method, Uri, header};
use iroh::endpoint::{RecvStream, SendStream};
use tokio::{sync::watch, time};
use tokio_websockets::{ClientBuilder, Config, Limits, Message};

use crate::routes::valid_path;

const UPLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(10);
/// Total time for one request body. A full `MAX_BODY` upload fits at about
/// 37 KB/s, so only a body that trickles in to hold the stream reaches it.
const UPLOAD_TOTAL_TIMEOUT: Duration = Duration::from_secs(30 * 60);
const RESPONSE_HEADERS_TIMEOUT: Duration = Duration::from_secs(60);
const SIGNER_HEADER: &str = "x-albedo-iroh-signer";
/// Names the stream that carries a forwarded request, so the daemon can ask
/// for that stream's delivery to be confirmed.
const STREAM_HEADER: &str = "x-albedo-iroh-stream";
/// Set by the daemon on an answer whose delivery the companion must confirm,
/// to the stream that carries it. The daemon is retiring this companion.
const ACKNOWLEDGE_HEADER: &str = "x-albedo-iroh-acknowledge";

/// What the companion owes the daemon once a forwarded answer is sent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Delivery {
    Plain,
    /// Confirm delivery of the answer with `Daemon::delivered` once the
    /// browser has it, or at this instant at the latest.
    Acknowledge(time::Instant),
}

pub struct Daemon {
    client: reqwest::Client,
    port: u16,
    authorization: HeaderValue,
}

impl Daemon {
    pub fn from_env() -> Result<Self> {
        let port = env::var("ALBEDO_IROH_DAEMON_PORT")?.parse::<u16>()?;
        let token = env::var("ALBEDO_IROH_TOKEN")?;
        Self::new(port, &token)
    }

    pub fn new(port: u16, token: &str) -> Result<Self> {
        if port == 0 || token.is_empty() {
            return Err("missing private daemon endpoint".into());
        }
        // The endpoint is fixed to loopback. Redirects and environment proxies
        // must never move the scoped bearer to another destination.
        // Iroh also uses reqwest and enables its TLS stack without a default provider.
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder()
            .http1_only()
            // This client only speaks plaintext to the daemon.
            .tls_certs_only([])
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(3))
            .build()?;
        let mut authorization = HeaderValue::from_str(&format!("Bearer {token}"))?;
        authorization.set_sensitive(true);
        Ok(Self {
            client,
            port,
            authorization,
        })
    }

    pub fn control(&self, method: Method, path: &str) -> reqwest::RequestBuilder {
        self.client
            .request(method, self.url("http", path))
            .header(header::AUTHORIZATION, self.authorization.clone())
    }

    fn url(&self, scheme: &str, path: &str) -> String {
        format!("{scheme}://127.0.0.1:{}{path}", self.port)
    }

    /// Forwards one request and writes its answer to `send`. `delivery` is
    /// set before the body is written, so it holds even when the browser goes
    /// away while the body is on its way.
    pub async fn http(
        &self,
        signer: &str,
        stream: u64,
        request: HttpRequest,
        send: &mut SendStream,
        recv: RecvStream,
        delivery: &mut Delivery,
    ) -> Result<()> {
        let method = Method::from_bytes(request.method.as_bytes())?;
        let uri = Uri::from_str(&request.path)?;
        if !valid_path(&uri) {
            write_problem(
                send,
                403,
                "iroh_path_invalid",
                "The request path is invalid.",
            )
            .await?;
            return Ok(());
        }
        if request.body_bytes > MAX_BODY {
            write_problem(
                send,
                413,
                "body_too_large",
                "Request body exceeds the transport limit.",
            )
            .await?;
            return Ok(());
        }
        let headers = self.forwarded_headers(signer, stream, request.headers)?;
        let mut upstream = self
            .client
            .request(method, self.url("http", &request.path))
            .headers(headers);
        let (progress, upload_progress) = watch::channel(request.body_bytes == 0);
        if request.body_bytes > 0 {
            upstream = upstream
                .header(header::CONTENT_LENGTH, request.body_bytes)
                .body(reqwest::Body::wrap_stream(upload(
                    recv,
                    request.body_bytes,
                    progress,
                )));
        }

        let response = tokio::select! {
            biased;
            response = upstream.send() => match response {
                Ok(response) => response,
                Err(_) => {
                    write_problem(
                        send,
                        502,
                        "daemon_unavailable",
                        "The companion could not complete the request to the Albedo daemon.",
                    ).await?;
                    return Ok(());
                }
            },
            timeout = upstream_timeout(upload_progress) => {
                let (status, code, detail) = match timeout {
                    UpstreamTimeout::Upload => (
                        408,
                        "upload_timeout",
                        "The companion stopped receiving the request body.",
                    ),
                    UpstreamTimeout::Headers => (
                        504,
                        "daemon_timeout",
                        "The Albedo daemon did not send response headers in time.",
                    ),
                };
                write_problem(send, status, code, detail).await?;
                return Ok(());
            },
        };
        let status = response.status().as_u16();
        let stream_name = stream.to_string();
        if let Some(named) = response.headers().get(ACKNOWLEDGE_HEADER)
            && named.as_bytes() == stream_name.as_bytes()
        {
            *delivery = Delivery::Acknowledge(time::Instant::now() + super::DELIVERY_WAIT);
        }
        let headers = response
            .headers()
            .iter()
            .filter_map(|(name, value)| {
                if !response_header_allowed(name) {
                    return None;
                }
                Some((name.as_str().to_owned(), value.to_str().ok()?.to_owned()))
            })
            .collect();
        write_json(send, &Response { status, headers }).await?;

        let mut body = response.bytes_stream();
        let written = async {
            while let Some(chunk) = body.next().await {
                send.write_all(&chunk?).await?;
            }
            Result::Ok(())
        };
        match *delivery {
            // A browser that stops reading must not hold up the daemon.
            Delivery::Acknowledge(deadline) => time::timeout_at(deadline, written).await?,
            Delivery::Plain => written.await,
        }
    }

    /// The headers of a request forwarded to the daemon: the peer's headers
    /// that the allowlist names, then the companion's bearer, the proven
    /// signer, and the stream, which replace any value the peer sent.
    fn forwarded_headers(&self, signer: &str, stream: u64, peer: Headers) -> Result<HeaderMap> {
        let mut headers = HeaderMap::new();
        for (name, value) in peer {
            let name = HeaderName::from_bytes(name.as_bytes())?;
            if request_header_allowed(&name) {
                headers.append(name, HeaderValue::from_str(&value)?);
            }
        }
        headers.insert(header::AUTHORIZATION, self.authorization.clone());
        headers.insert(
            HeaderName::from_static(SIGNER_HEADER),
            HeaderValue::from_str(signer)?,
        );
        headers.insert(HeaderName::from_static(STREAM_HEADER), stream.into());
        Ok(headers)
    }

    pub async fn socket(
        &self,
        signer: &str,
        path: String,
        send: &mut SendStream,
        mut recv: RecvStream,
    ) -> Result<()> {
        if !valid_path(&Uri::from_str(&path)?) {
            return write_problem(
                send,
                403,
                "iroh_path_invalid",
                "The request path is invalid.",
            )
            .await;
        }
        let upstream = ClientBuilder::new()
            .uri(&self.url("ws", &path))?
            .add_header(header::AUTHORIZATION, self.authorization.clone())?
            .add_header(
                HeaderName::from_static(SIGNER_HEADER),
                HeaderValue::from_str(signer)?,
            )?
            .config(Config::default().frame_size(CHUNK_SIZE))
            .limits(Limits::default().max_payload_len(Some(MAX_SOCKET_MESSAGE)));
        let (socket, _) = time::timeout(Duration::from_secs(5), upstream.connect()).await??;
        write_json(
            send,
            &Response {
                status: 101,
                headers: vec![],
            },
        )
        .await?;
        let (mut input, mut output) = socket.split();
        let browser_to_daemon = async {
            while let Some(message) = read_socket_message(&mut recv).await? {
                let message = match message {
                    SocketMessage::Text(text) => Message::text(text),
                    SocketMessage::Binary(bytes) => Message::binary(bytes),
                };
                input.send(message).await?;
            }
            Ok(())
        };
        let daemon_to_browser = async {
            // Poll through EOF so the WebSocket can flush its close acknowledgment.
            while let Some(message) = output.next().await {
                let message = message?;
                let kind = if message.is_text() {
                    SocketKind::Text
                } else if message.is_binary() {
                    SocketKind::Binary
                } else {
                    continue;
                };
                write_socket_message(send, kind, message.as_payload().as_ref()).await?;
            }
            Ok(())
        };
        tokio::select! {
            result = browser_to_daemon => result,
            result = daemon_to_browser => result,
        }
    }
}

enum UpstreamTimeout {
    Upload,
    Headers,
}

async fn upstream_timeout(mut progress: watch::Receiver<bool>) -> UpstreamTimeout {
    let upload_deadline = time::Instant::now() + UPLOAD_TOTAL_TIMEOUT;
    while !*progress.borrow_and_update() {
        let idle_deadline = time::Instant::now() + UPLOAD_IDLE_TIMEOUT;
        let changed =
            time::timeout_at(idle_deadline.min(upload_deadline), progress.changed()).await;
        // Progress that arrives with the total deadline must not win the race.
        if time::Instant::now() >= upload_deadline {
            return UpstreamTimeout::Upload;
        }
        match changed {
            Ok(Ok(())) => (),
            // The upstream can stop polling a body before sending its final status.
            Ok(Err(_)) => break,
            Err(_) => return UpstreamTimeout::Upload,
        }
    }
    time::sleep(RESPONSE_HEADERS_TIMEOUT).await;
    UpstreamTimeout::Headers
}

fn upload(
    recv: RecvStream,
    bytes: usize,
    progress: watch::Sender<bool>,
) -> impl futures_util::Stream<Item = Result<Vec<u8>>> {
    stream::try_unfold(
        (recv, bytes, progress),
        |(mut recv, remaining, progress)| async move {
            if remaining == 0 {
                return Ok(None);
            }
            let mut bytes = vec![0; remaining.min(CHUNK_SIZE)];
            let count = recv
                .read(&mut bytes)
                .await?
                .ok_or("incomplete HTTP request body")?;
            bytes.truncate(count);
            let remaining = remaining - count;
            progress.send_replace(remaining == 0);
            Ok(Some((bytes, (recv, remaining, progress))))
        },
    )
}

pub async fn write_problem(
    send: &mut SendStream,
    status: u16,
    code: &str,
    detail: &str,
) -> Result<()> {
    let headers = vec![("content-type".into(), "application/problem+json".into())];
    write_json(send, &Response { status, headers }).await?;
    let body = serde_json::to_vec(&serde_json::json!({
        "type": "about:blank",
        "title": code,
        "status": status,
        "code": code,
        "detail": detail,
    }))?;
    send.write_all(&body).await?;
    Ok(())
}

fn request_header_allowed(name: &HeaderName) -> bool {
    matches!(
        name.as_str(),
        "accept"
            | "content-type"
            | "if-match"
            | "if-none-match"
            | "last-event-id"
            | "range"
            | "if-range"
    )
}

fn response_header_allowed(name: &HeaderName) -> bool {
    matches!(
        name.as_str(),
        "content-type"
            | "content-length"
            | "content-disposition"
            | "content-range"
            | "accept-ranges"
            | "etag"
            | "last-modified"
            | "retry-after"
    )
}

#[cfg(test)]
mod tests {
    use super::{
        Daemon, SIGNER_HEADER, STREAM_HEADER, UPLOAD_TOTAL_TIMEOUT, UpstreamTimeout,
        request_header_allowed, upstream_timeout,
    };
    use crate::testgen::{self, Rng};
    use futures_util::poll;
    use http::{HeaderName, header};
    use std::{pin::pin, task::Poll, time::Duration};
    use tokio::{sync::watch, time};

    const TOKEN: &str = "test-scoped-token";
    const SIGNER: &str = "4f3c0a7b9e1d2c5f6a8b0c1d2e3f405162738495a6b7c8d9e0f1a2b3c4d5e6f7";

    /// A header name a peer might send, in any case, sometimes malformed.
    fn header_name(rng: &mut Rng) -> String {
        let name = *rng.pick(&[
            "authorization",
            "x-albedo-iroh-signer",
            "x-albedo-iroh-stream",
            "x-albedo-iroh-acknowledge",
            "host",
            "origin",
            "upgrade",
            "connection",
            "transfer-encoding",
            "content-length",
            "cookie",
            "forwarded",
            "x-forwarded-for",
            "proxy-authorization",
            "te",
            "expect",
            "accept",
            "content-type",
            "if-match",
            "if-none-match",
            "last-event-id",
            "range",
            "if-range",
            "x-custom",
        ]);
        let mut name: String = name
            .chars()
            .map(|c| {
                if rng.chance(1, 4) {
                    c.to_ascii_uppercase()
                } else {
                    c
                }
            })
            .collect();
        if rng.chance(1, 12) {
            let at = rng.below(name.len() + 1);
            let odd = *rng.pick(&[" ", "\t", "\n", "\r", "\0", ":", "é", "\u{7f}"]);
            name.insert_str(at, odd);
        }
        if rng.chance(1, 20) {
            name = String::new();
        }
        name
    }

    fn header_value(rng: &mut Rng) -> String {
        match rng.below(4) {
            0 => format!("Bearer {}", rng.text(8)),
            1 => SIGNER.chars().rev().collect(),
            2 => rng.text(20),
            _ => "application/json".into(),
        }
    }

    #[test]
    fn forwarded_requests_carry_only_the_companions_credentials() {
        let daemon = Daemon::new(4321, TOKEN).unwrap();
        let signer_header = HeaderName::from_static(SIGNER_HEADER);
        let stream_header = HeaderName::from_static(STREAM_HEADER);
        let mut forwarded = 0;
        testgen::run(
            "forwarded_requests_carry_only_the_companions_credentials",
            3000,
            |rng| {
                let peer: Vec<(String, String)> = (0..rng.below(10))
                    .map(|_| (header_name(rng), header_value(rng)))
                    .collect();
                let Ok(headers) = daemon.forwarded_headers(SIGNER, 41, peer.clone()) else {
                    // A malformed header refuses the whole request.
                    return;
                };
                forwarded += 1;
                let all = |name: &HeaderName| -> Vec<&[u8]> {
                    headers
                        .get_all(name)
                        .iter()
                        .map(|value| value.as_bytes())
                        .collect()
                };
                let bearer = format!("Bearer {TOKEN}");
                assert_eq!(all(&header::AUTHORIZATION), [bearer.as_bytes()], "{peer:?}");
                assert_eq!(all(&signer_header), [SIGNER.as_bytes()], "{peer:?}");
                assert_eq!(all(&stream_header), [b"41"], "{peer:?}");
                for name in headers.keys() {
                    if *name == header::AUTHORIZATION
                        || *name == signer_header
                        || *name == stream_header
                    {
                        continue;
                    }
                    assert!(request_header_allowed(name), "{name} from {peer:?}");
                    let sent: Vec<&[u8]> = peer
                        .iter()
                        .filter(|(sent, _)| sent.eq_ignore_ascii_case(name.as_str()))
                        .map(|(_, value)| value.as_bytes())
                        .collect();
                    assert_eq!(all(name), sent, "{name} from {peer:?}");
                }
                for forbidden in [
                    header::HOST,
                    header::ORIGIN,
                    header::UPGRADE,
                    header::CONNECTION,
                    header::TRANSFER_ENCODING,
                    header::CONTENT_LENGTH,
                    header::COOKIE,
                    header::FORWARDED,
                    header::PROXY_AUTHORIZATION,
                ] {
                    assert!(
                        !headers.contains_key(&forbidden),
                        "{forbidden} from {peer:?}"
                    );
                }
            },
        );
        assert!(forwarded > 1000, "{forwarded}");
    }

    #[test]
    fn scoped_http_client_builds_with_the_relay_tls_stack() {
        Daemon::new(4321, "test-scoped-token").unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn slow_upload_gets_separate_time_for_response_headers() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        let upload = async {
            for _ in 0..7 {
                time::sleep(Duration::from_secs(8)).await;
                progress.send_replace(false);
            }
            time::sleep(Duration::from_secs(8)).await;
            progress.send_replace(true);
        };

        let (timeout, ()) = tokio::join!(upstream_timeout(receive), upload);

        assert!(matches!(timeout, UpstreamTimeout::Headers));
        assert_eq!(started.elapsed(), Duration::from_secs(124));
    }

    #[tokio::test(start_paused = true)]
    async fn trickling_upload_stops_at_the_total_deadline() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        // The trickle outlasts the deadline, then stalls so a missing deadline still ends.
        let trickle = async {
            while started.elapsed() < UPLOAD_TOTAL_TIMEOUT * 2 {
                time::sleep(Duration::from_secs(7)).await;
                progress.send_replace(false);
            }
            std::future::pending::<()>().await;
        };

        let timeout = tokio::select! {
            timeout = upstream_timeout(receive) => timeout,
            () = trickle => unreachable!(),
        };

        assert!(matches!(timeout, UpstreamTimeout::Upload));
        assert_eq!(started.elapsed(), UPLOAD_TOTAL_TIMEOUT);
    }

    #[tokio::test(start_paused = true)]
    async fn total_deadline_wins_over_progress_that_arrives_with_it() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        let mut timeout = pin!(upstream_timeout(receive));
        assert!(poll!(timeout.as_mut()).is_pending());
        let step = Duration::from_secs(7);
        while started.elapsed() + step < UPLOAD_TOTAL_TIMEOUT {
            time::advance(step).await;
            progress.send_replace(false);
            assert!(poll!(timeout.as_mut()).is_pending());
        }
        // The deadline timer and the final chunk are both ready at the next poll.
        time::advance(UPLOAD_TOTAL_TIMEOUT - started.elapsed()).await;
        progress.send_replace(true);
        assert!(matches!(
            poll!(timeout.as_mut()),
            Poll::Ready(UpstreamTimeout::Upload)
        ));
    }
}
