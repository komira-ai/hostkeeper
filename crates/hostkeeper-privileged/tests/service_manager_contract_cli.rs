//! The command line of the service-manager contract's program, `hostkeeper-service-manager-contract`
//! (`tests/bin/service_manager_contract/`), run as the user that is not root that the
//! pull-request set runs as: what it takes, the cases it names, and its refusal of a host it may
//! not change, for every case, before anything else. The cases themselves need root in a
//! throwaway VM (`BUCK` says what they wait on); this file runs none of them, and it fails, never
//! skips, when it is run as root, so a root shell never starts a case through it.

use std::process::{Command, Output};

/// The program under test, built by cargo with the crate's tests.
const PROGRAM: &str = env!("CARGO_BIN_EXE_hostkeeper-service-manager-contract");
/// Its name, at the start of what it says on standard error.
const NAME: &str = "hostkeeper-service-manager-contract";
/// The cases the program takes, in the order its usage lists them.
const CASES: &[&str] = &[
    "force-over-half-done",
    "hookless-force",
    "os-updates",
    "restart-keeps-instance",
];

/// The program run with `args`, from a user that is not root.
fn run(args: &[&str]) -> Output {
    assert!(
        !rustix::process::geteuid().is_root(),
        "this test runs as a user that is not root, as the pull-request set does: as root the \
         program would start a case on this host"
    );
    Command::new(PROGRAM)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("run {PROGRAM}: {e}"))
}

/// Proves: a command line that names no case the program has (no arguments, `--case` alone, an
/// unknown case, a case without `--case`, a case with a word after it) is a usage error, exit 2,
/// whose one line lists every case, and the program says nothing else and checks nothing of the
/// host.
#[test]
fn a_command_line_without_one_known_case_is_a_usage_error_naming_every_case() {
    let usage = format!("usage: {NAME} --case <{}>\n", CASES.join("|"));
    let lines: &[&[&str]] = &[
        &[],
        &["--case"],
        &["--case", "no-such-case"],
        &["hookless-force"],
        &["--case", "hookless-force", "again"],
        &["--case", "HOOKLESS-FORCE"],
    ];
    for args in lines {
        let out = run(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}: {out:?}");
        assert_eq!(String::from_utf8_lossy(&out.stderr), usage, "{args:?}");
        assert_eq!(String::from_utf8_lossy(&out.stdout), "", "{args:?}");
    }
}

/// Proves: every case the usage names is a case the program takes, and each is refused, exit 3,
/// on a host where the program is not root, with the one line that says why, before it looks for
/// its other programs or changes anything: nothing on standard output.
#[test]
fn every_case_is_refused_when_not_root_before_it_does_anything() {
    for &case in CASES {
        let out = run(&["--case", case]);
        assert_eq!(out.status.code(), Some(3), "{case}: {out:?}");
        assert_eq!(
            String::from_utf8_lossy(&out.stderr),
            format!(
                "{NAME}: {case}: refused: it runs only as root (effective uid 0), in a throwaway \
                 VM\n"
            ),
            "{case}"
        );
        assert_eq!(String::from_utf8_lossy(&out.stdout), "", "{case}");
    }
}
