//! The coordinator's read of the job server's metrics ([`read`], [`MetricsUrl`]) and the alert
//! `host_refuses_jobs` over a coordinator, against a stand-in job server that answers in process:
//! no socket is opened, and every time is a second of the rig's fake clock.

use std::collections::BTreeMap;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use futures::FutureExt as _;
use hostkeeper_oidc::{Dial, Stream};
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use super::{MAX_METRICS_BYTES, MetricsUrl, READ_EVERY, ReadError, UrlError, read, read_every};
use crate::marks_support::operator;
use crate::testutil::{LEGACY, Rig, beat, id, native, ops_of, role, secs};

/// The window of the tests: the default, 15 minutes.
const WINDOW: Duration = Duration::from_secs(900);

/// The unix second of the rig's clock's 0.
const UNIX: u64 = 1_800_000_000;

/// The address of the stand-in's metrics.
const URL: &str = "http://192.0.2.5:9100/metrics";

/// What the stand-in answers each connection: the bytes of a whole answer, or no answer at all.
#[derive(Clone)]
enum Answer {
    Bytes(Vec<u8>),
    Never,
}

/// A stand-in job server: it reads each request's head, keeps it, and answers what it is told.
#[derive(Clone)]
struct StandIn {
    answer: Arc<Mutex<Answer>>,
    heads: Arc<Mutex<Vec<String>>>,
}

impl StandIn {
    /// A stand-in that answers `answer`.
    fn new(answer: Answer) -> Self {
        Self {
            answer: Arc::new(Mutex::new(answer)),
            heads: Arc::default(),
        }
    }

    /// A stand-in that serves `text` as its metrics.
    fn serving(text: &str) -> Self {
        Self::new(Answer::Bytes(ok(text.as_bytes())))
    }

    /// From now on, serves `text` as its metrics.
    fn serve(&self, text: &str) {
        *self.answer.lock().unwrap_or_else(PoisonError::into_inner) =
            Answer::Bytes(ok(text.as_bytes()));
    }

    /// The heads of the requests it read, in order.
    fn heads(&self) -> Vec<String> {
        self.heads
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The dial that reaches it, whatever the host and port.
    fn dial(&self) -> Dial {
        let stand_in = self.clone();
        Arc::new(move |_host: String, _port: u16| {
            let stand_in = stand_in.clone();
            async move {
                let (client, mut server) = tokio::io::duplex(1 << 16);
                tokio::spawn(async move {
                    let mut head = Vec::new();
                    let mut byte = [0_u8; 1];
                    while !head.ends_with(b"\r\n\r\n") {
                        match server.read(&mut byte).await {
                            Ok(1) => head.push(byte[0]),
                            _ => return,
                        }
                    }
                    let heads = &stand_in.heads;
                    let head = String::from_utf8_lossy(&head).into_owned();
                    heads
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .push(head);
                    let answer = stand_in
                        .answer
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .clone();
                    match answer {
                        Answer::Bytes(bytes) => {
                            let _ = server.write_all(&bytes).await;
                            let _ = server.shutdown().await;
                        }
                        Answer::Never => std::future::pending::<()>().await,
                    }
                });
                Ok(Box::new(client) as Stream)
            }
            .boxed()
        })
    }
}

/// An answer of `status` with `body` and its length.
fn answer(status: &str, body: &[u8]) -> Vec<u8> {
    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    [head.as_bytes(), body].concat()
}

/// A 200 with `body`.
fn ok(body: &[u8]) -> Vec<u8> {
    answer("200 OK", body)
}

/// The address the tests read.
fn url() -> MetricsUrl {
    MetricsUrl::parse(URL).expect("the stand-in's address")
}

/// Proves: an `http://` address is split into the host to dial (an IPv6 one without its
/// brackets), the port (80 when it names none), the `Host` header and the path; an address that is
/// not `http://` (`https://`, none, no scheme) is refused, and so is one with a user, a query or a
/// fragment, each with its own words.
/// Catches: a metrics address read over TLS or sent to another host, and a credential or a query
/// accepted in it.
#[test]
fn the_address_is_http_and_names_no_user_query_or_fragment() {
    let parsed = |text: &str| MetricsUrl::parse(text);
    let want = |host: &str, port: u16, authority: &str, path: &str| MetricsUrl {
        host: host.to_owned(),
        port,
        authority: authority.to_owned(),
        path: path.to_owned(),
    };
    assert_eq!(
        parsed(URL),
        Ok(want("192.0.2.5", 9100, "192.0.2.5:9100", "/metrics"))
    );
    assert_eq!(
        parsed("http://[2001:db8::5]:9100/metrics"),
        Ok(want("2001:db8::5", 9100, "[2001:db8::5]:9100", "/metrics"))
    );
    assert_eq!(
        parsed("http://jobs.example.com/metrics"),
        Ok(want("jobs.example.com", 80, "jobs.example.com", "/metrics"))
    );
    for text in [
        "https://jobs.example.com/metrics",
        "jobs.example.com/metrics",
        "/metrics",
        "a b",
    ] {
        assert_eq!(parsed(text), Err(UrlError::NotHttp), "{text}");
    }
    for text in [
        "http://ops:secret@jobs.example.com/metrics",
        "http://jobs.example.com/metrics?host=mac-1",
        "http://jobs.example.com/metrics#top",
    ] {
        assert_eq!(parsed(text), Err(UrlError::Extra), "{text}");
    }
    assert_eq!(
        UrlError::NotHttp.to_string(),
        "not an http:// address (the job server serves its metrics in plain HTTP)"
    );
    assert_eq!(
        UrlError::Extra.to_string(),
        "an address of the job server's metrics names no user, query or fragment"
    );
}

/// Proves: a read sends one GET of the path, with the address's authority as `Host`, the
/// coordinator's user agent and `Connection: close`, and returns the body of the 200.
/// Catches: a request to the wrong path or host, and a connection kept open between reads.
#[tokio::test]
async fn a_read_is_one_get_of_the_path_and_returns_the_text() {
    let stand_in = StandIn::serving("js_jobs{state=\"queued\"} 3\n");
    let text = read(&stand_in.dial(), &url(), MAX_METRICS_BYTES).await;
    assert_eq!(text, Ok("js_jobs{state=\"queued\"} 3\n".to_owned()));
    assert_eq!(
        stand_in.heads(),
        [
            "GET /metrics HTTP/1.1\r\nhost: 192.0.2.5:9100\r\nuser-agent: hostkeeper-coordinator\r\n\
          connection: close\r\n\r\n"
        ]
    );
}

/// Proves: each way a read fails is its own error with its own words: a connection refused, an
/// answer that is no HTTP, a status other than 200, a body over the most read, a body cut short,
/// a body that is not UTF-8.
/// Catches: a failed read taken as metrics of no host, which would end every host's run.
#[tokio::test]
async fn each_failure_of_a_read_is_named() {
    let refused: Dial = Arc::new(|_host: String, _port: u16| {
        let refused = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
        async move { Err::<Stream, _>(refused) }.boxed()
    });
    assert_eq!(
        read(&refused, &url(), MAX_METRICS_BYTES).await,
        Err(ReadError::Connect)
    );
    let cases = [
        (
            b"nonsense\r\n\r\n".to_vec(),
            MAX_METRICS_BYTES,
            ReadError::Http,
        ),
        (
            answer("500 Internal Server Error", b""),
            MAX_METRICS_BYTES,
            ReadError::Status(500),
        ),
        (ok(b"0123456789"), 4, ReadError::TooLarge(4)),
        (
            b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabc".to_vec(),
            MAX_METRICS_BYTES,
            ReadError::Http,
        ),
        (ok(&[0xff, 0xfe]), MAX_METRICS_BYTES, ReadError::NotText),
    ];
    for (bytes, max, want) in cases {
        let stand_in = StandIn::new(Answer::Bytes(bytes));
        assert_eq!(read(&stand_in.dial(), &url(), max).await, Err(want));
    }
    let words = [
        (ReadError::Connect, "the connection failed"),
        (ReadError::Http, "the HTTP exchange failed"),
        (ReadError::Status(500), "the job server answered 500"),
        (ReadError::TooLarge(4), "the answer is longer than 4 bytes"),
        (ReadError::NotText, "the answer is not text"),
        (ReadError::TimedOut, "the read took longer than 30 s"),
    ];
    for (error, said) in words {
        assert_eq!(error.to_string(), said);
    }
}

/// Proves: a job server that never answers fails the read once [`super::READ_WITHIN`] has passed
/// on the paused clock.
/// Catches: a read that waits for ever on a job server that hangs, which stops every later read.
#[tokio::test(start_paused = true)]
async fn a_job_server_that_never_answers_times_out() {
    let stand_in = StandIn::new(Answer::Never);
    assert_eq!(
        read(&stand_in.dial(), &url(), MAX_METRICS_BYTES).await,
        Err(ReadError::TimedOut)
    );
}

/// The metrics of a job server whose host `mac-1` has `refused` provider-down refusals,
/// `booked` millicores booked and the provider tierstore down.
fn mac_1(refused: u64, booked: u64) -> String {
    format!(
        "js_placement_refusals_total{{host=\"mac-1\",reason=\"provider-down\"}} {refused}\n\
         js_host_cpu_booked_millicores{{host=\"mac-1\"}} {booked}\n\
         js_host_memory_booked_bytes{{host=\"mac-1\"}} 0\n\
         js_host_providers_down{{host=\"mac-1\",provider=\"tierstore\"}} 1\n"
    )
}

/// A coordinator of `test` that heard `mac-1` at 1000 s, reading `stand_in`, its unix clock the
/// rig's.
fn rig_reading(test: &str, stand_in: &StandIn) -> Rig {
    let mut rig = Rig::new(test);
    let clock = Arc::clone(&rig.clock);
    let unix = Arc::new(move || UNIX + clock.load(Ordering::SeqCst));
    rig.coordinator = Rig::start(&rig.dir, &rig.clock)
        .with_ops(ops_of(&rig.dir).with_unix(unix))
        .with_job_server(Some(url()), WINDOW)
        .with_job_server_dial(stand_in.dial());
    let mut fleet = rig.coordinator.lock_fleet();
    fleet.record_in(LEGACY, id("mac-1"), role("daemon"), beat("1.0"), secs(1000));
    *fleet = native(&fleet, &BTreeMap::new());
    drop(fleet);
    rig
}

/// The alerts `host_refuses_jobs` of `rig`, as `Alerts.List` answers them after an observation.
fn refusing(rig: &Rig) -> Vec<proto::Alert> {
    rig.coordinator.observe_alerts().expect("observed");
    let listed = rig
        .coordinator
        .list_alerts(&operator(), proto::ListAlertsRequest {})
        .expect("listed");
    let kind = proto::AlertKind::HostRefusesJobs as i32;
    listed
        .alerts
        .into_iter()
        .filter(|a| a.kind == kind)
        .collect()
}

/// Reads `stand_in` serving `text` at `at` seconds of `rig`'s clock.
async fn read_at(rig: &Rig, stand_in: &StandIn, text: &str, at: u64) {
    rig.at(at);
    stand_in.serve(text);
    assert_eq!(rig.coordinator.read_job_server(&url()).await, Ok(1));
}

/// Proves: a host the coordinator heard, which the stand-in job server refuses jobs for
/// provider-down at every read with nothing booked on it, raises no alert for 15 minutes of the
/// fake clock and one `host_refuses_jobs` at the read that completes them: a warning naming the
/// host, the provider down, the time and the refusals, with the reason provider-down and the
/// second its run began; and the host's next placement (something booked at the next read) ends
/// it.
/// Catches: a host that refuses every job for hours and nobody is told (the four Macs whose trees
/// mount was gone), an alert raised early, and one that outlives the host's next placement.
#[tokio::test]
async fn a_host_refusing_for_provider_down_for_15_minutes_is_an_alert_until_it_takes_a_job() {
    let stand_in = StandIn::serving(&mac_1(0, 0));
    let rig = rig_reading("refuses-jobs", &stand_in);
    for at in (1000..=1900).step_by(60) {
        read_at(&rig, &stand_in, &mac_1(7 * (at - 1000), 0), at).await;
    }
    assert_eq!(refusing(&rig), Vec::<proto::Alert>::new());
    read_at(&rig, &stand_in, &mac_1(7 * 960, 0), 1960).await;
    let [alert] = refusing(&rig).try_into().expect("one alert");
    let want = "mac-1 has taken no job for 15 minutes while jobs wait that it could run: the job \
                server refuses it because the mount provider tierstore is down on the host \
                (provider-down, 6720 refusals in that time). It ends at the host's next placement";
    assert_eq!(
        (
            alert.host_id.as_str(),
            alert.severity,
            alert.reason.as_str(),
            alert.since_unix,
            alert.message.as_str()
        ),
        (
            "mac-1",
            proto::AlertSeverity::Warning as i32,
            "provider-down",
            UNIX + 1060,
            want
        )
    );
    read_at(&rig, &stand_in, &mac_1(7 * 960, 1000), 2020).await;
    assert_eq!(refusing(&rig), Vec::<proto::Alert>::new());
    assert!(
        stand_in
            .heads()
            .iter()
            .all(|head| head.starts_with("GET /metrics ")),
        "every read asks for the metrics"
    );
}

/// Proves: an idle host the coordinator heard, with no job waiting for it (the stand-in's refusal
/// counter the same at every read, nothing booked), raises nothing over two hours of reads.
/// Catches: an alert on a host that takes no job only because none is asked of it.
#[tokio::test]
async fn an_idle_host_with_no_jobs_waiting_raises_nothing() {
    let stand_in = StandIn::serving(&mac_1(12, 0));
    let rig = rig_reading("refuses-jobs-idle", &stand_in);
    for at in (1000..=8200).step_by(60) {
        read_at(&rig, &stand_in, &mac_1(12, 0), at).await;
    }
    assert_eq!(refusing(&rig), Vec::<proto::Alert>::new());
}

/// Proves: a read that fails changes nothing: a host's run stands as the last read left it, and
/// the next good read counts what grew meanwhile, so the host stands at the read that completes
/// its window.
/// Catches: a failed read taken as no host refusing, which would end the run and hide the host
/// for another 15 minutes.
#[tokio::test]
async fn a_failed_read_keeps_the_runs_as_they_were() {
    let stand_in = StandIn::serving(&mac_1(0, 0));
    let rig = rig_reading("refuses-jobs-failed-read", &stand_in);
    read_at(&rig, &stand_in, &mac_1(0, 0), 1000).await;
    read_at(&rig, &stand_in, &mac_1(7, 0), 1060).await;
    rig.at(1500);
    *stand_in
        .answer
        .lock()
        .unwrap_or_else(PoisonError::into_inner) =
        Answer::Bytes(answer("503 Service Unavailable", b""));
    assert_eq!(
        rig.coordinator.read_job_server(&url()).await,
        Err(ReadError::Status(503))
    );
    read_at(&rig, &stand_in, &mac_1(70, 0), 1960).await;
    assert_eq!(refusing(&rig).len(), 1);
}

/// Proves: the coordinator's loop reads the job server at once and again every [`READ_EVERY`] on
/// the paused clock, after a read that succeeded and after one that failed; without an address
/// it never dials.
/// Catches: a loop that reads once and stops, stops at a failure, or reads a job server no one
/// named.
#[tokio::test(start_paused = true)]
async fn the_loop_reads_at_once_and_every_minute_and_never_without_an_address() {
    let stand_in = StandIn::serving(&mac_1(0, 0));
    let rig = rig_reading("refuses-jobs-loop", &stand_in);
    let task = tokio::spawn(read_every(Arc::new(rig.coordinator), READ_EVERY));
    until(&stand_in, 1).await;
    *stand_in
        .answer
        .lock()
        .unwrap_or_else(PoisonError::into_inner) =
        Answer::Bytes(answer("500 Internal Server Error", b""));
    tokio::time::advance(READ_EVERY - Duration::from_secs(1)).await;
    settle().await;
    assert_eq!(stand_in.heads().len(), 1);
    tokio::time::advance(Duration::from_secs(1)).await;
    until(&stand_in, 2).await;
    tokio::time::advance(READ_EVERY).await;
    until(&stand_in, 3).await;
    task.abort();

    let silent = StandIn::serving(&mac_1(0, 0));
    let rig = Rig::new("refuses-jobs-off");
    let coordinator = Rig::start(&rig.dir, &rig.clock).with_job_server_dial(silent.dial());
    let task = tokio::spawn(read_every(Arc::new(coordinator), READ_EVERY));
    settle().await;
    tokio::time::advance(READ_EVERY * 3).await;
    settle().await;
    assert_eq!(silent.heads().len(), 0);
    task.abort();
}

/// Lets the spawned tasks run.
async fn settle() {
    for _ in 0..100 {
        tokio::task::yield_now().await;
    }
}

/// Waits, yielding, until `stand_in` has read `n` requests.
async fn until(stand_in: &StandIn, n: usize) {
    while stand_in.heads().len() < n {
        tokio::task::yield_now().await;
    }
}
