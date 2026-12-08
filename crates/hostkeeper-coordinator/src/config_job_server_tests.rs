use std::time::Duration;

use clap::Parser;
use clap::error::ErrorKind;

use super::*;

#[derive(Debug, Parser)]
struct Flags {
    #[command(flatten)]
    job_server: JobServerFlags,
}

/// Proves: with neither flag, or an empty address, nothing is read and a host's refusals must last
/// 15 minutes (900 s) before they are an alert.
///
/// Catches: a default address that makes every coordinator read a job server, and a default window
/// other than the 15 minutes the alert is specified with.
#[test]
fn without_the_flags_nothing_is_read_and_the_window_is_15_minutes() {
    for args in [vec!["serve"], vec!["serve", "--job-server-metrics-url="]] {
        let flags = Flags::try_parse_from(args.iter().copied()).expect("the flags parse");
        assert_eq!(flags.job_server.metrics(), None, "{args:?}");
        assert_eq!(
            flags.job_server.window(),
            Duration::from_secs(900),
            "{args:?}"
        );
    }
}

/// Proves: an `http://` address is the address of the metrics, and `--alert-refuses-jobs-secs`
/// sets the window.
///
/// Catches: a given address or window that is not the one used.
#[test]
fn the_address_and_the_window_are_the_flags() {
    let flags = Flags::try_parse_from([
        "serve",
        "--job-server-metrics-url=http://192.0.2.5:9100/metrics",
        "--alert-refuses-jobs-secs=1800",
    ])
    .expect("the flags parse");
    let want = MetricsUrl::parse("http://192.0.2.5:9100/metrics").expect("an address");
    assert_eq!(flags.job_server.metrics(), Some(want));
    assert_eq!(flags.job_server.window(), Duration::from_secs(1800));
}

/// Proves: an address that is not `http://`, or that names a user, is refused with the flag's
/// name, the address and the reason; a window of 0 is refused.
///
/// Catches: a metrics address read over another scheme or carrying a credential, and an alert
/// raised at a host's first refusal.
#[test]
fn a_bad_address_and_a_window_of_0_are_refused() {
    for (text, why) in [
        (
            "https://192.0.2.5/metrics",
            "not an http:// address (the job server serves its metrics in plain HTTP)",
        ),
        (
            "http://ops:secret@192.0.2.5/metrics",
            "an address of the job server's metrics names no user, query or fragment",
        ),
    ] {
        let refused = Flags::try_parse_from(["serve", "--job-server-metrics-url", text])
            .expect_err("the address is refused");
        assert_eq!(refused.kind(), ErrorKind::ValueValidation, "{text}");
        let said = refused.to_string();
        assert!(said.contains("--job-server-metrics-url"), "{said}");
        assert!(said.contains(text), "{said}");
        assert!(said.contains(why), "{said}");
    }
    let refused =
        Flags::try_parse_from(["serve", "--alert-refuses-jobs-secs=0"]).expect_err("0 is refused");
    assert_eq!(refused.kind(), ErrorKind::ValueValidation);
}
