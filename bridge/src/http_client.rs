//! Requests to the providers: one connection each, one deadline for the whole exchange,
//! and a limit on how much of an answer is read.

use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::header::{HeaderMap, HeaderName, HeaderValue};
use hyper::{Method, Request, Uri};
use hyper_util::rt::TokioIo;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, ServerName};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::task::{AbortHandle, JoinSet};
use tokio::time::{Instant, timeout_at};
use tokio_rustls::TlsConnector;

const USER_AGENT: &str = concat!("model-monitor-bridge/", env!("CARGO_PKG_VERSION"));
/// How long one address of a host may take before the next is tried beside it, so that
/// a broken IPv6 route does not use up the whole deadline.
const NEXT_ADDRESS_AFTER: Duration = Duration::from_millis(250);

/// Where each provider is asked.
#[derive(Clone, Debug)]
pub struct Endpoints {
    pub claude_messages: String,
    pub claude_usage: String,
    /// Followed by `/<organization>/prepaid/credits`.
    pub claude_organizations: String,
    pub kimi_usage: String,
    pub kimi_token: String,
}

impl Endpoints {
    pub fn production() -> Self {
        Self::under("https://api.anthropic.com", "https://api.kimi.com", "https://auth.kimi.com")
    }

    /// The providers' paths under other origins, for a stand-in on this machine.
    pub fn under(claude: &str, kimi: &str, kimi_auth: &str) -> Self {
        Self {
            claude_messages: format!("{claude}/v1/messages"),
            claude_usage: format!("{claude}/api/oauth/usage"),
            claude_organizations: format!("{claude}/api/oauth/organizations"),
            kimi_usage: format!("{kimi}/coding/v1/usages"),
            kimi_token: format!("{kimi_auth}/api/oauth/token"),
        }
    }
}

/// Why there is no answer.
#[derive(Debug)]
pub enum Failure {
    Timeout,
    /// The address could not be reached.
    Connect(io::Error),
    /// The connection ended, or what came was not an answer.
    Broken,
    TooLarge,
}

pub type Result<T> = std::result::Result<T, Failure>;

trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Stream for T {}

#[derive(Clone)]
pub struct Client {
    verified: TlsConnector,
    /// For Antigravity's own certificate, and used only by [`Client::post_to_loopback`].
    unverified: TlsConnector,
    timeout: Duration,
}

pub struct Response {
    pub status: u16,
    pub headers: HeaderMap,
    body: Incoming,
    deadline: Instant,
    /// Ends the connection with the response.
    _connection: Connection,
}

struct Connection(AbortHandle);
impl Drop for Connection {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl Response {
    pub fn is_ok(&self) -> bool {
        (200..300).contains(&self.status)
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).and_then(|value| value.to_str().ok())
    }

    /// The body as text, given up on as soon as it is longer than the limit.
    pub async fn text(mut self, limit: usize) -> Result<String> {
        let mut bytes = Vec::new();
        while let Some(frame) = timeout_at(self.deadline, self.body.frame()).await.map_err(|_| Failure::Timeout)? {
            if let Ok(data) = frame.map_err(|_| Failure::Broken)?.into_data() {
                if bytes.len() + data.len() > limit {
                    return Err(Failure::TooLarge);
                }
                bytes.extend_from_slice(&data);
            }
        }
        let text = String::from_utf8(bytes).unwrap_or_else(|error| String::from_utf8_lossy(error.as_bytes()).into_owned());
        Ok(text.strip_prefix('\u{feff}').map(str::to_owned).unwrap_or(text))
    }
}

impl Client {
    pub fn new(timeout: Duration, test_authority: Option<&[u8]>) -> Self {
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let builder = || {
            rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_safe_default_protocol_versions()
                .expect("the provider supports the default TLS versions")
        };
        let mut roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        if let Some(authority) = test_authority {
            roots.add(CertificateDer::from_pem_slice(authority).expect("PEM")).expect("a certificate authority");
        }
        let mut verified = builder().with_root_certificates(roots).with_no_client_auth();
        // Three hosts are asked, each on a new connection.
        verified.resumption = rustls::client::Resumption::in_memory_sessions(8);
        let any_certificate = Arc::new(loopback::AnyCertificate(provider.signature_verification_algorithms));
        let mut unverified = builder().dangerous().with_custom_certificate_verifier(any_certificate).with_no_client_auth();
        unverified.resumption = rustls::client::Resumption::disabled();
        let connector = |mut config: rustls::ClientConfig| {
            config.alpn_protocols = vec![b"http/1.1".to_vec()];
            TlsConnector::from(Arc::new(config))
        };
        Self { verified: connector(verified), unverified: connector(unverified), timeout }
    }

    pub async fn get(&self, url: &str, headers: &[(&'static str, &str)]) -> Result<Response> {
        self.request(Method::GET, url, headers, Bytes::new()).await
    }

    pub async fn post(&self, url: &str, headers: &[(&'static str, &str)], body: String) -> Result<Response> {
        self.request(Method::POST, url, headers, body.into()).await
    }

    async fn request(&self, method: Method, url: &str, headers: &[(&'static str, &str)], body: Bytes) -> Result<Response> {
        let uri: Uri = url.parse().map_err(|_| Failure::Broken)?;
        let host = uri.host().ok_or(Failure::Broken)?.to_owned();
        let secure = match uri.scheme_str() {
            Some("https") => true,
            Some("http") => false,
            _ => return Err(Failure::Broken),
        };
        // A login never travels unencrypted, except to a stand-in on this machine.
        if !secure && !host.parse().is_ok_and(|address: IpAddr| address.is_loopback()) {
            return Err(Failure::Broken);
        }
        let port = uri.port_u16().unwrap_or(if secure { 443 } else { 80 });
        let tls = secure.then_some(&self.verified);
        self.exchange(&host, port, tls, method, &uri, headers, body).await
    }

    /// Posts to a server on this machine, whose certificate nobody signed. Only the port
    /// can be chosen, so nothing else is ever reached this way.
    pub async fn post_to_loopback(
        &self,
        port: u16,
        secure: bool,
        path: &str,
        headers: &[(&'static str, &str)],
        body: String,
    ) -> Result<Response> {
        let host = Ipv4Addr::LOCALHOST.to_string();
        let uri: Uri = format!("http://{host}:{port}{path}").parse().map_err(|_| Failure::Broken)?;
        let tls = secure.then_some(&self.unverified);
        self.exchange(&host, port, tls, Method::POST, &uri, headers, body.into()).await
    }

    #[allow(clippy::too_many_arguments)]
    async fn exchange(
        &self,
        host: &str,
        port: u16,
        tls: Option<&TlsConnector>,
        method: Method,
        uri: &Uri,
        headers: &[(&'static str, &str)],
        body: Bytes,
    ) -> Result<Response> {
        let deadline = Instant::now() + self.timeout;
        let exchange = async {
            let stream = connect(host, port).await.map_err(Failure::Connect)?;
            let stream: Box<dyn Stream> = match tls {
                None => Box::new(stream),
                Some(connector) => {
                    let name = ServerName::try_from(host.to_owned()).map_err(|_| Failure::Broken)?;
                    Box::new(connector.connect(name, stream).await.map_err(|_| Failure::Broken)?)
                }
            };
            let (mut sender, connection) =
                hyper::client::conn::http1::handshake(TokioIo::new(stream)).await.map_err(|_| Failure::Broken)?;
            let connection = Connection(tokio::spawn(async { drop(connection.await) }).abort_handle());

            let authority = uri.authority().ok_or(Failure::Broken)?.as_str();
            let path = uri.path_and_query().map_or("/", |path| path.as_str());
            let mut request = Request::builder()
                .method(method)
                .uri(path)
                .header("host", authority)
                .header("accept", "*/*")
                .header("user-agent", USER_AGENT)
                .header("connection", "close")
                .body(Full::new(body))
                .map_err(|_| Failure::Broken)?;
            for (name, value) in headers {
                // A login with a line break in it is no header value, and is not sent.
                let mut value = HeaderValue::from_str(value).map_err(|_| Failure::Broken)?;
                value.set_sensitive(*name == "authorization");
                request.headers_mut().insert(HeaderName::from_static(name), value);
            }
            let (parts, body) = sender.send_request(request).await.map_err(|_| Failure::Broken)?.into_parts();
            Ok(Response { status: parts.status.as_u16(), headers: parts.headers, body, deadline, _connection: connection })
        };
        timeout_at(deadline, exchange).await.unwrap_or(Err(Failure::Timeout))
    }
}

/// Connects to the first address of a host that answers, trying the next one beside a
/// slow one. The system's order is kept: it knows which routes exist.
async fn connect(host: &str, port: u16) -> io::Result<TcpStream> {
    let addresses: Vec<SocketAddr> = tokio::net::lookup_host((host, port)).await?.collect();
    let mut attempts = JoinSet::new();
    let mut addresses = addresses.into_iter();
    let mut failure = io::Error::from(io::ErrorKind::NotFound);
    let mut more = true;
    loop {
        if more {
            match addresses.next() {
                Some(address) => drop(attempts.spawn(TcpStream::connect(address))),
                None => more = false,
            }
        }
        let next = tokio::time::sleep(NEXT_ADDRESS_AFTER);
        tokio::select! {
            finished = attempts.join_next() => match finished {
                Some(Ok(Ok(stream))) => {
                    stream.set_nodelay(true)?;
                    return Ok(stream);
                }
                Some(Ok(Err(error))) => failure = error,
                Some(Err(_)) => {}
                None if more => {}
                None => return Err(failure),
            },
            () = next, if more => {}
        }
    }
}

mod loopback {
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::crypto::{WebPkiSupportedAlgorithms, verify_tls12_signature, verify_tls13_signature};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use rustls::{DigitallySignedStruct, Error, SignatureScheme};

    /// Takes any certificate, for a server found by its process on this machine. The
    /// server still has to prove that it holds the certificate's key.
    #[derive(Debug)]
    pub struct AnyCertificate(pub WebPkiSupportedAlgorithms);

    impl ServerCertVerifier for AnyCertificate {
        fn verify_server_cert(
            &self,
            _certificate: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _name: &ServerName<'_>,
            _ocsp: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, Error> {
            Ok(ServerCertVerified::assertion())
        }

        fn verify_tls12_signature(
            &self,
            message: &[u8],
            certificate: &CertificateDer<'_>,
            signature: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, Error> {
            verify_tls12_signature(message, certificate, signature, &self.0)
        }

        fn verify_tls13_signature(
            &self,
            message: &[u8],
            certificate: &CertificateDer<'_>,
            signature: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, Error> {
            verify_tls13_signature(message, certificate, signature, &self.0)
        }

        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            self.0.supported_schemes()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_login_is_sent_in_the_clear_to_this_machine_only() {
        let client = Client::new(Duration::from_secs(1), None);
        for url in ["http://api.anthropic.com/v1/messages", "http://192.0.2.1/", "http://localhost.example/", "ftp://127.0.0.1/", "/usage"]
        {
            let result = crate::block_on(client.get(url, &[("authorization", "Bearer synthetic")])).unwrap();
            assert!(matches!(result, Err(Failure::Broken | Failure::Connect(_))), "{url}");
        }
    }

    /// Reaches the providers' servers, without a login and without asking for anything:
    /// that their certificates are accepted and an HTTP answer comes back.
    /// `scripts/cargo.sh test --lib -- --ignored`
    #[test]
    #[ignore = "needs the network"]
    fn the_providers_can_be_reached() {
        let client = Client::new(Duration::from_secs(15), None);
        for host in ["https://api.anthropic.com/", "https://api.kimi.com/", "https://auth.kimi.com/"] {
            let answer = crate::block_on(client.get(host, &[])).unwrap();
            assert!(answer.is_ok_and(|answer| answer.status >= 200), "{host}");
        }
    }

    #[test]
    fn the_providers_are_asked_over_https() {
        let endpoints = Endpoints::production();
        assert_eq!(endpoints.claude_messages, "https://api.anthropic.com/v1/messages");
        assert_eq!(endpoints.claude_usage, "https://api.anthropic.com/api/oauth/usage");
        assert_eq!(endpoints.claude_organizations, "https://api.anthropic.com/api/oauth/organizations");
        assert_eq!(endpoints.kimi_usage, "https://api.kimi.com/coding/v1/usages");
        assert_eq!(endpoints.kimi_token, "https://auth.kimi.com/api/oauth/token");
    }
}
