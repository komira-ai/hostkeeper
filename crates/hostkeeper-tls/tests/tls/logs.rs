//! What a look at the files logs: an operator reading the log learns which listener took new
//! files and which one refused them.
//!
//! The looks whose log is read run in a child process: this test binary run again for the
//! child test alone, one test on one thread, with its standard error read back. A subscriber
//! in this process would share `reload`'s callsites, and the interest tracing caches in them,
//! with every other test of the binary; the child shares neither.

use std::io;
use std::process::Command;

use hostkeeper_tls::Outcome;

use crate::support::{Files, ca, put, server_leaf};

/// The child test's name in this binary.
const CHILD: &str = "logs::child_logs_a_refused_an_applied_and_an_unchanged_look";

/// The child of the log tests: one listener's refused, applied and unchanged looks, logged to
/// this process's standard error. Run only by `logged`, as a process of its own, in which no
/// other thread reaches `reload`'s `warn!` and `info!`: they are registered by this thread,
/// with this subscriber its default, so their cached interest is this subscriber's.
#[test]
#[ignore = "the child process of the log tests of this module; run only by them"]
fn child_logs_a_refused_an_applied_and_an_unchanged_look() {
    let ca = ca("log CA");
    let (old, new) = (server_leaf(&ca), server_leaf(&ca));
    let files = Files::write("logs", &old, None);
    let source = files.source();
    let subscriber = tracing_subscriber::fmt()
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .with_writer(io::stderr)
        .finish();
    tracing::subscriber::with_default(subscriber, || {
        put(&files.files.cert, &new.cert);
        assert_eq!(source.reload(), Outcome::Rejected);
        files.install(&new);
        assert_eq!(source.reload(), Outcome::Applied);
        assert_eq!(source.reload(), Outcome::Unchanged);
    });
}

/// The log of the child's looks: `before` runs in this process, then the child runs and its
/// standard error is returned.
fn logged(before: impl FnOnce()) -> String {
    before();
    let output = Command::new(std::env::current_exe().expect("this test binary"))
        .args([
            "--exact",
            CHILD,
            "--ignored",
            "--nocapture",
            "--test-threads=1",
        ])
        .output()
        .expect("the child ran");
    assert!(output.status.success(), "{output:?}");
    String::from_utf8(output.stderr).expect("UTF-8")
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

/// The two lines of the child's looks: the warning, then the information line, each naming
/// the listener.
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
/// thread of this process that reached the `warn!` and the `info!` of `reload` first takes no
/// line from it. That thread registers both callsites while it has no subscriber, so they
/// cache the interest "never" in this process; the lines are read where they were not.
///
/// Catches: log lines read in the test process again, through a subscriber of its own
/// (with or without `rebuild_interest_cache()`): this test then counts no line at all.
#[test]
fn another_thread_reaching_the_reload_logs_first_takes_no_line_from_the_log_test() {
    assert_two_lines(&logged(another_tests_reloads));
}
