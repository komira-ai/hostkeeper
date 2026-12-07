//! The coordinator's read of the job server's metrics, for the alert `host_refuses_jobs`
//! ([`crate::placements`]).
//!
//! With `--job-server-metrics-url`, every coordinator reads the job server's `GET /metrics` every
//! [`READ_EVERY`] ([`read_every`]), from its start on, and gives what it read to its
//! [`Placements`]. The job server serves its metrics on a private address, in plain HTTP and with
//! no token, so the address is `http://` and nothing is sent but the request: one connection
//! (`Connection: close`) per read, the answer a 200 of at most [`MAX_METRICS_BYTES`] of UTF-8 text,
//! all of it within [`READ_WITHIN`]. A read that fails changes nothing: the hosts' runs stand as the
//! last read left them, and the next read counts what grew meanwhile. It is logged at warning and
//! is no alert of its own. Each coordinator of a database reads for itself and keeps what it read
//! in memory, so each derives the same alert; nothing of it is stored. Without the flag nothing is
//! read and the alert is never raised.

use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use hostkeeper_oidc::Dial;
use hostkeeper_wire::HostId;
use http_body_util::{BodyExt as _, Empty, LengthLimitError, Limited};
use hyper::header::{CONNECTION, HOST, USER_AGENT};
use hyper::{Request, StatusCode, Uri};
use hyper_util::rt::TokioIo;
use tokio::task::JoinHandle;

use crate::origin_https::tcp_dial;
use crate::placements::{Placements, Refusing, parse};
use crate::service::Coordinator;

/// How often the coordinator reads the job server's metrics.
pub const READ_EVERY: Duration = Duration::from_secs(60);

/// The longest one read may take, from the connection to the last byte of the answer.
pub const READ_WITHIN: Duration = Duration::from_secs(30);

/// The most bytes of the metrics the coordinator reads.
pub const MAX_METRICS_BYTES: usize = 16 << 20;

/// The address of the job server's metrics: `http://<host>[:<port>]<path>`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct MetricsUrl {
    /// The host to dial, without the brackets of an IPv6 address.
    host: String,
    /// The port to dial: the address's, else 80.
    port: u16,
    /// The `Host` header: the address's authority.
    authority: String,
    /// The path to ask for.
    path: String,
}

/// Why `--job-server-metrics-url` is refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub(crate) enum UrlError {
    /// Not an absolute `http://` address.
    #[error("not an http:// address (the job server serves its metrics in plain HTTP)")]
    NotHttp,
    /// An address with a user, a query or a fragment.
    #[error("an address of the job server's metrics names no user, query or fragment")]
    Extra,
}

impl MetricsUrl {
    /// `text` as the address of the job server's metrics.
    ///
    /// # Errors
    /// [`UrlError`]: `text` is no `http://` address, or names a user, a query or a fragment.
    pub(crate) fn parse(text: &str) -> Result<Self, UrlError> {
        let uri: Uri = text.parse().map_err(|_| UrlError::NotHttp)?;
        let authority = match (uri.scheme_str(), uri.authority()) {
            (Some("http"), Some(authority)) => authority.clone(),
            _ => return Err(UrlError::NotHttp),
        };
        if authority.as_str().contains('@') || uri.query().is_some() || text.contains('#') {
            return Err(UrlError::Extra);
        }
        let host = authority.host();
        let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']'));
        Ok(Self {
            host: host.unwrap_or(authority.host()).to_owned(),
            port: authority.port_u16().unwrap_or(80),
            authority: authority.as_str().to_owned(),
            path: uri.path().to_owned(),
        })
    }
}

/// Why a read of the metrics failed. Its text names the kind of failure.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub(crate) enum ReadError {
    /// The connection could not be made.
    #[error("the connection failed")]
    Connect,
    /// The HTTP exchange failed.
    #[error("the HTTP exchange failed")]
    Http,
    /// The job server answered a status other than 200.
    #[error("the job server answered {0}")]
    Status(u16),
    /// The answer was longer than the most the coordinator reads.
    #[error("the answer is longer than {0} bytes")]
    TooLarge(usize),
    /// The answer is not UTF-8 text.
    #[error("the answer is not text")]
    NotText,
    /// The read took longer than [`READ_WITHIN`].
    #[error("the read took longer than {} s", READ_WITHIN.as_secs())]
    TimedOut,
}

/// Ends the task that drives a connection when the read is done or dropped.
struct Driver(JoinHandle<()>);

impl Drop for Driver {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// The text at `url`, dialled by `dial`, of at most `max` bytes, read within [`READ_WITHIN`].
///
/// # Errors
/// [`ReadError`].
pub(crate) async fn read(dial: &Dial, url: &MetricsUrl, max: usize) -> Result<String, ReadError> {
    let fetched = tokio::time::timeout(READ_WITHIN, fetch(dial, url, max)).await;
    fetched.map_err(|_| ReadError::TimedOut)?
}

/// [`read`], with no deadline.
async fn fetch(dial: &Dial, url: &MetricsUrl, max: usize) -> Result<String, ReadError> {
    let stream = dial(url.host.clone(), url.port)
        .await
        .map_err(|_| ReadError::Connect)?;
    let (mut sender, connection) =
        hyper::client::conn::http1::handshake::<_, Empty<Bytes>>(TokioIo::new(stream))
            .await
            .map_err(|_| ReadError::Http)?;
    let _driver = Driver(tokio::spawn(async move {
        let _ = connection.await;
    }));
    let request = Request::get(url.path.as_str())
        .header(HOST, url.authority.as_str())
        .header(USER_AGENT, "hostkeeper-coordinator")
        .header(CONNECTION, "close")
        .body(Empty::<Bytes>::new())
        .map_err(|_| ReadError::Http)?;
    let response = sender
        .send_request(request)
        .await
        .map_err(|_| ReadError::Http)?;
    if response.status() != StatusCode::OK {
        return Err(ReadError::Status(response.status().as_u16()));
    }
    let body = Limited::new(response.into_body(), max).collect().await;
    let body = body.map_err(|why| match why.downcast_ref::<LengthLimitError>() {
        Some(_) => ReadError::TooLarge(max),
        None => ReadError::Http,
    })?;
    String::from_utf8(body.to_bytes().to_vec()).map_err(|_| ReadError::NotText)
}

/// What the coordinator reads of the job server: where, how it dials, and what it keeps.
pub(crate) struct JobServer {
    url: Option<MetricsUrl>,
    dial: Dial,
    placements: Placements,
}

impl Default for JobServer {
    fn default() -> Self {
        Self {
            url: None,
            dial: tcp_dial(),
            placements: Placements::default(),
        }
    }
}

impl Coordinator {
    /// The same coordinator reading the job server's metrics at `url` (none: never), a host's
    /// refusals standing once they grew over `window`.
    #[must_use]
    pub(crate) fn with_job_server(mut self, url: Option<MetricsUrl>, window: Duration) -> Self {
        self.job_server.url = url;
        self.job_server.placements = Placements::new(window);
        self
    }

    /// The same coordinator dialling the job server with `dial`: a test's stand-in.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn with_job_server_dial(mut self, dial: Dial) -> Self {
        self.job_server.dial = dial;
        self
    }

    /// Reads the job server's metrics at `url` once and takes what they say of the hosts, now; the
    /// number of hosts they list.
    ///
    /// # Errors
    /// [`ReadError`]: nothing was taken.
    pub(crate) async fn read_job_server(&self, url: &MetricsUrl) -> Result<usize, ReadError> {
        let text = read(&self.job_server.dial, url, MAX_METRICS_BYTES).await?;
        let reading = parse(&text);
        let now = (self.clock)();
        self.job_server
            .placements
            .read(&reading, now, self.ops.unix_now());
        Ok(reading.listed.len())
    }

    /// The hosts that stand refusing the jobs that wait for them, by host id; a host the job
    /// server names by no host id is left out.
    pub(crate) fn refusing_hosts(&self) -> Vec<(HostId, Refusing)> {
        let standing = self.job_server.placements.standing().into_iter();
        let ids = standing.map(|(host, refusing)| (host.parse::<HostId>(), refusing));
        ids.filter_map(|(id, refusing)| id.ok().map(|id| (id, refusing)))
            .collect()
    }
}

/// Reads the job server's metrics every `every` for as long as the future is polled, the first
/// read at once; never, without `--job-server-metrics-url`. A read that fails is logged at warning.
/// It never returns.
pub(crate) async fn read_every(coordinator: Arc<Coordinator>, every: Duration) -> Infallible {
    let Some(url) = coordinator.job_server.url.clone() else {
        return std::future::pending().await;
    };
    let mut ticks = tokio::time::interval(every);
    ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        ticks.tick().await;
        match coordinator.read_job_server(&url).await {
            Ok(hosts) => tracing::debug!(hosts, "the job server's metrics were read"),
            Err(why) => tracing::warn!(
                %why,
                "the job server's metrics could not be read: the hosts' placements are read again at the next read"
            ),
        }
    }
}

#[cfg(test)]
#[path = "job_server_tests.rs"]
mod tests;
