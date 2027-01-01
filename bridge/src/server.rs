//! The HTTP server on 127.0.0.1: the public snapshot and the monitor's pages, which are
//! part of the program. There is no route to the file system.

use std::convert::Infallible;
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http_body_util::Full;
use hyper::body::Incoming;
use hyper::header::{self, HeaderValue};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode, Version};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::net::TcpListener;
use tokio::sync::{Notify, Semaphore};
use tokio::task::{AbortHandle, JoinSet};

use crate::error::BridgeError;
use crate::snapshot::Public;
use crate::storage::{blocking, read_text};

/// The renderer of HYTE Nexus 2, in which the monitor began.
const LEGACY_ORIGIN: &str = "nexus-app://y70";
const CONTENT_SECURITY_POLICY: &str = "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; \
     object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
/// How long a connection may stay open between requests, or take to send one.
const IDLE_TIMEOUT: Duration = Duration::from_secs(5);
/// More connections than this wait their turn.
const MAX_CONNECTIONS: usize = 64;

const HTML: &str = "text/html; charset=utf-8";
const CSS: &str = "text/css; charset=utf-8";
const SCRIPT: &str = "text/javascript; charset=utf-8";

macro_rules! page {
    ($file:literal) => {
        include_bytes!(concat!("../../monitor/", $file)).as_slice()
    };
}

/// Every path there is besides `/usage.json`.
static PAGES: [(&str, &str, &[u8]); 9] = [
    ("/monitor", HTML, page!("index.html")),
    ("/monitor/", HTML, page!("index.html")),
    ("/monitor/monitor.css", CSS, page!("monitor.css")),
    ("/monitor/model.js", SCRIPT, page!("model.js")),
    ("/monitor/monitor.js", SCRIPT, page!("monitor.js")),
    ("/monitor/tray", HTML, page!("tray.html")),
    ("/monitor/tray.css", CSS, page!("tray.css")),
    ("/monitor/tray.js", SCRIPT, page!("tray.js")),
    ("/monitor/fonts/Lexend.ttf", "font/ttf", page!("fonts/Lexend.ttf")),
];

/// The running server. It stops, and frees its port, when this is dropped.
pub struct Server {
    port: u16,
    accepting: AbortHandle,
}

impl Server {
    /// Binds the port and starts to answer. Port 0 is any free one.
    /// `asked` is notified of every request.
    pub async fn start(port: u16, snapshot_path: PathBuf, asked: Arc<Notify>) -> Result<Self, BridgeError> {
        let listener =
            TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, port))).await.map_err(|error| listen_error(port, &error))?;
        let port = listener.local_addr().map_err(|error| listen_error(port, &error))?.port();
        let site = Arc::new(Site { authority: format!("{}:{port}", Ipv4Addr::LOCALHOST), snapshot_path, asked });
        let accepting = tokio::spawn(accept(listener, site)).abort_handle();
        Ok(Self { port, accepting })
    }

    pub fn port(&self) -> u16 {
        self.port
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.accepting.abort();
    }
}

fn listen_error(port: u16, error: &io::Error) -> BridgeError {
    let address = format!("{}:{port}", Ipv4Addr::LOCALHOST);
    match error.kind() {
        io::ErrorKind::AddrInUse => BridgeError::coded("EADDRINUSE", format!("listen EADDRINUSE: address already in use {address}")),
        // Windows says this of a port that another program holds for itself.
        io::ErrorKind::PermissionDenied => BridgeError::coded("EACCES", format!("listen EACCES: permission denied {address}")),
        _ => BridgeError::new(format!("listen {address}: {error}")),
    }
}

async fn accept(listener: TcpListener, site: Arc<Site>) {
    let places = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    // Ends its connections when the server is dropped.
    let mut connections = JoinSet::new();
    while let Ok(place) = places.clone().acquire_owned().await {
        while connections.try_join_next().is_some() {}
        let stream = match listener.accept().await {
            Ok((stream, _)) => stream,
            Err(_) => {
                // Out of file handles, most likely, or a client that gave up.
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
        };
        let _ = stream.set_nodelay(true);
        let site = site.clone();
        connections.spawn(async move {
            let service = service_fn(move |request| {
                let site = site.clone();
                async move { Ok::<_, Infallible>(site.answer(&request).await) }
            });
            let mut http = hyper::server::conn::http1::Builder::new();
            http.timer(TokioTimer::new()).header_read_timeout(IDLE_TIMEOUT).max_buf_size(16 * 1024);
            let _ = http.serve_connection(TokioIo::new(stream), service).await;
            drop(place);
        });
    }
}

struct Site {
    /// The address as a client has to name it.
    authority: String,
    snapshot_path: PathBuf,
    asked: Arc<Notify>,
}

type Answer = Response<Full<Bytes>>;

fn answer(status: StatusCode, content_type: &'static str, body: impl Into<Bytes>) -> Answer {
    let mut response = Response::new(Full::new(body.into()));
    *response.status_mut() = status;
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(content_type));
    headers.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    response
}

fn json(status: StatusCode, body: impl Into<Bytes>) -> Answer {
    answer(status, "application/json; charset=utf-8", body)
}

impl Site {
    async fn answer(&self, request: &Request<Incoming>) -> Answer {
        self.asked.notify_waiters();
        let Some(host) = request.headers().get(header::HOST) else {
            let mut response =
                json(if request.version() == Version::HTTP_11 { StatusCode::BAD_REQUEST } else { StatusCode::FORBIDDEN }, "");
            response.headers_mut().insert(header::CONNECTION, HeaderValue::from_static("close"));
            return response;
        };
        // A page elsewhere that has its own name point to 127.0.0.1 sends that name.
        if host != self.authority.as_str() {
            return json(StatusCode::FORBIDDEN, "{\"error\":\"host not allowed\"}\n");
        }
        let origin = request.headers().get(header::ORIGIN).filter(|origin| !origin.is_empty());
        if let Some(origin) = origin
            && origin != LEGACY_ORIGIN
            && origin.as_bytes().strip_prefix(b"http://") != Some(self.authority.as_bytes())
        {
            return json(StatusCode::FORBIDDEN, "{\"error\":\"origin not allowed\"}\n");
        }

        let mut response = self.route(request).await;
        if let Some(origin) = origin {
            response.headers_mut().insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, origin.clone());
            response.headers_mut().insert(header::VARY, HeaderValue::from_static("Origin"));
        }
        response
    }

    async fn route(&self, request: &Request<Incoming>) -> Answer {
        let not_found = || json(StatusCode::NOT_FOUND, "{\"error\":\"not found\"}\n");
        // The whole target has to match: no query, and no address in front of the path.
        let target = request.uri();
        if request.method() != Method::GET || target.authority().is_some() || target.query().is_some() {
            return not_found();
        }
        if target.path() == "/usage.json" {
            return self.usage().await;
        }
        let Some((_, content_type, body)) = PAGES.iter().find(|(path, ..)| *path == target.path()) else {
            return not_found();
        };
        let mut response = answer(StatusCode::OK, content_type, *body);
        response.headers_mut().insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_static(CONTENT_SECURITY_POLICY));
        response.headers_mut().insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
        response
    }

    /// Reads the private snapshot anew and serves its public form. Whatever is wrong with
    /// the file, the answer says no more than that there is no snapshot.
    async fn usage(&self) -> Answer {
        let path = self.snapshot_path.clone();
        let public = blocking(move || {
            let snapshot = serde_json::from_str(&read_text(&path).ok()?).ok()?;
            serde_json::to_string(&Public::of(&snapshot)?).ok()
        });
        match public.await {
            Some(text) => json(StatusCode::OK, text + "\n"),
            None => json(StatusCode::SERVICE_UNAVAILABLE, "{\"error\":\"snapshot unavailable\"}\n"),
        }
    }
}
