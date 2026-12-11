//! The daemon under test is a program taken by path: a process of its own, started from the path
//! its role resolves to, heartbeating over loopback, and refused by name when that path holds no
//! program.

use std::fs;
use std::net::{IpAddr, Ipv4Addr};
use std::process::{Command, Stdio};

use crate::host::{Beat, Host};
use crate::pki;
use crate::programs;
use crate::resolver::Resolver;
use crate::stand_in::{Advertise, StandIn};

/// Proves: the daemon a scenario beats is the program at the path of the role `daemon`, running
/// as a process other than the test's, and its beat reaches the stand-in over loopback.
///
/// Catches: a harness that runs the daemon inside the test binary again, so the suite cannot
/// judge another build of it, or one that starts a program other than the one its path names.
#[test]
fn the_daemon_under_test_is_a_process_of_its_own_from_its_path() {
    let ca = pki::ca();
    let stand_in = StandIn::start(&ca, Advertise::JsonOnly);
    let host = Host::enrolled("by-path-daemon", &ca);
    let resolver = Resolver::answering(IpAddr::V4(Ipv4Addr::LOCALHOST));
    let mut daemon = host.start(&host.config(stand_in.addr().port(), None), &resolver);

    assert_eq!(daemon.program(), programs::under_test("daemon"));
    assert_ne!(daemon.pid(), std::process::id());
    assert_eq!(daemon.beat(), Beat::Sent);
    assert_eq!(stand_in.heard().len(), 1);
}

/// Proves: a programs file that names a path with no program there for the role `daemon` is
/// refused before anything starts, naming the role and the path.
///
/// Catches: a suite that falls back to the Rust build when the named build is missing, so it
/// passes while judging the wrong program.
#[test]
fn a_daemon_program_that_is_missing_is_refused_by_name() {
    let ca = pki::ca();
    let host = Host::enrolled("by-path-missing", &ca);
    let missing = host.root().join("hostkeeper");
    let file = host.root().join("programs.toml");
    fs::write(&file, format!("daemon = \"{}\"\n", missing.display())).expect("the file");

    assert_eq!(
        programs::by_file(&file, "daemon")
            .expect_err("no program there")
            .to_string(),
        format!(
            "the program under test `daemon` is not at {}: No such file or directory (os error \
             2)",
            missing.display()
        )
    );
}

/// Proves: the daemon's test build refuses a command line it cannot run, with exit 2 and the
/// words that name the flag: a required flag left out, a flag with no value, and a flag it does
/// not have. Each is checked against its full message.
///
/// Catches: a test build that starts with a flag missing and beats on a path it was never given,
/// or one that exits 0 or 1, so a suite cannot tell a mistaken start from a run of the program.
#[test]
fn the_daemon_test_build_refuses_a_command_line_it_cannot_run_naming_the_flag() {
    let program = programs::under_test("daemon");
    let cases: [(&[&str], &str); 3] = [
        (
            &["--root", "r", "--config", "c", "--lookup", "l"],
            "--asked is required",
        ),
        (&["--root"], "--root takes a value"),
        (&["--bogus", "x"], "no flag --bogus"),
    ];
    for (args, why) in cases {
        let out = Command::new(&program)
            .args(args)
            .stdin(Stdio::null())
            .output()
            .expect("the daemon's test build runs");
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty(), "{args:?}");
        assert_eq!(
            String::from_utf8_lossy(&out.stderr),
            format!("hostkeeper-contract-daemon: {why}\n"),
            "{args:?}"
        );
    }
}
