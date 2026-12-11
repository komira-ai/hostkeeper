//! What a look at the files logs: an operator reading the log learns which listener took new
//! files and which one refused them.

use std::io;
use std::sync::{Arc, Mutex};

use hostkeeper_tls::Outcome;

use crate::support::{Files, ca, put, server_leaf};

/// The log lines written while a test runs.
#[derive(Clone, Default)]
struct Captured(Arc<Mutex<Vec<u8>>>);

impl io::Write for Captured {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.lock().expect("lock").extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Captured {
    fn text(&self) -> String {
        String::from_utf8(self.0.lock().expect("lock").clone()).expect("UTF-8")
    }
}

/// The log of a refused, an applied and an unchanged look at one listener's files. `between`
/// runs after the subscriber is in place and before the first look.
fn logged(between: impl FnOnce()) -> String {
    let ca = ca("log CA");
    let (old, new) = (server_leaf(&ca), server_leaf(&ca));
    let files = Files::write("logs", &old, None);
    let source = files.source();
    let log = Captured::default();
    let writer = log.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .with_writer(move || writer.clone())
        .finish();
    tracing::subscriber::with_default(subscriber, || {
        // The other tests of this binary run on other threads and reach the same `info!` and
        // `warn!` of `reload`. A callsite one of them registers while `with_default` adds this
        // subscriber can keep the interest it was given without it ("never"), and the events
        // below would then reach no subscriber. Asking every callsite again, with this
        // subscriber in place, closes that window.
        tracing::callsite::rebuild_interest_cache();
        between();
        put(&files.files.cert, &new.cert);
        assert_eq!(source.reload(), Outcome::Rejected);
        files.install(&new);
        assert_eq!(source.reload(), Outcome::Applied);
        assert_eq!(source.reload(), Outcome::Unchanged);
    });
    log.text()
}

/// Another test's look at its own files on another thread: one refused and one applied, so
/// that it reaches both the `warn!` and the `info!` of `reload`.
fn another_tests_reloads() {
    std::thread::spawn(|| {
        let ca = ca("other log CA");
        let (old, new) = (server_leaf(&ca), server_leaf(&ca));
        let files = Files::write("logs-other-thread", &old, None);
        let source = files.source();
        put(&files.files.cert, &new.cert);
        assert_eq!(source.reload(), Outcome::Rejected);
        files.install(&new);
        assert_eq!(source.reload(), Outcome::Applied);
    })
    .join()
    .expect("the other thread's looks");
}

/// The two lines of `logged`'s looks: the warning, then the information line, each naming the
/// listener.
fn assert_two_lines(text: &str) {
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 2, "{text}");
    assert!(lines[0].contains("WARN"), "{text}");
    assert!(
        lines[0].contains("TLS files unusable; previous ones kept"),
        "{text}"
    );
    assert!(lines[0].contains("listener=\"test\""), "{text}");
    assert!(lines[1].contains("INFO"), "{text}");
    assert!(lines[1].contains("reloaded the TLS files"), "{text}");
    assert!(lines[1].contains("listener=\"test\""), "{text}");
}

/// A refused reload logs a warning and an applied one an information line, each naming the
/// listener; a look that finds the files as they were logs nothing.
///
/// Catches: a reload whose outcome reaches no log, or a log line that does not say which
/// listener it is about.
#[test]
fn a_reload_that_changes_something_logs_its_outcome_and_its_listener() {
    assert_two_lines(&logged(|| {}));
}

/// The lines the log test counts do not depend on the other tests of this binary: another
/// thread reaching the `warn!` and the `info!` of `reload` first, after the log test's
/// subscriber is in place and before its own looks, takes no line from it.
///
/// Catches: a log test whose count depends on which thread of the process reached `reload`'s
/// log lines first.
#[test]
fn another_thread_reaching_the_reload_logs_first_takes_no_line_from_the_log_test() {
    assert_two_lines(&logged(another_tests_reloads));
}
