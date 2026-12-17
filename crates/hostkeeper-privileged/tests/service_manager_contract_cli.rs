//! The command line of the service-manager contract's program, `hostkeeper-service-manager-contract`
//! (`tests/bin/service_manager_contract/`), run as the user that is not root that the
//! pull-request set runs as: what it takes in both its forms (`--case <case>`, and the black-box
//! runner's, the case in the name it is started by and the guest's root as its one argument), the
//! cases it names, and its refusal of a host it may not change, for every case, before anything
//! else. The cases themselves need root in a
//! throwaway VM (`BUCK` says what they wait on); this file runs none of them, and it fails, never
//! skips, when it is run as root, so a root shell never starts a case through it.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use hostkeeper_testkit::Scratch;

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
    run_as(Path::new(PROGRAM), args)
}

/// The program at `program` (a link to it under another name, or itself) run with `args`, from a
/// user that is not root.
fn run_as(program: &Path, args: &[&str]) -> Output {
    assert!(
        !rustix::process::geteuid().is_root(),
        "this test runs as a user that is not root, as the pull-request set does: as root the \
         program would start a case on this host"
    );
    Command::new(program)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("run {}: {e}", program.display()))
}

/// The usage the program prints for a command line it refuses: both forms, each listing every
/// case.
fn usage() -> String {
    let cases = CASES.join("|");
    format!("usage: {NAME} --case <{cases}>\n       {NAME}-<{cases}> /\n")
}

/// The program under the name `name` in `dir`, as the black-box runner's driver directory holds
/// it: a link to it, since the program reads its case from the name it is started by. A link, not
/// a copy, so that no file is open for writing when another test thread starts a process (which
/// would make the copy's start fail as busy).
fn named(dir: &Path, name: &str) -> PathBuf {
    let link = dir.join(name);
    std::os::unix::fs::symlink(PROGRAM, &link).unwrap_or_else(|e| panic!("link {PROGRAM}: {e}"));
    link
}

/// Proves: a command line that names no case the program has (no arguments, `--case` alone, an
/// unknown case, a case without `--case`, a case with a word after it, and the root alone when
/// the program's own name names no case) is a usage error, exit 2, whose usage gives both forms,
/// each listing every case, and the program says nothing else and checks nothing of the host.
#[test]
fn a_command_line_without_one_known_case_is_a_usage_error_naming_every_case() {
    let lines: &[&[&str]] = &[
        &[],
        &["--case"],
        &["--case", "no-such-case"],
        &["hookless-force"],
        &["--case", "hookless-force", "again"],
        &["--case", "HOOKLESS-FORCE"],
        &["/"],
        &["--case", "hookless-force", "/"],
    ];
    for args in lines {
        let out = run(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}: {out:?}");
        assert_eq!(String::from_utf8_lossy(&out.stderr), usage(), "{args:?}");
        assert_eq!(String::from_utf8_lossy(&out.stdout), "", "{args:?}");
    }
}

/// Proves: started by the name `hostkeeper-service-manager-contract-<case>` with the guest's root
/// `/` as its one argument, as buildrules' black-box runner starts a VM test's driver, the program
/// runs the case its name names, which it refuses here, exit 3, naming that case; started so with
/// a root that is not `/`, with no argument or with two, or by a name that names no case (an
/// unknown case, the case without its `-`, the case in capitals), it is a usage error, exit 2.
///
/// Catches: a driver whose case is lost on the way to the guest (every VM test running one case,
/// or none), and the cases run against a root other than the guest's, where its packages are not.
#[test]
fn started_by_a_case_name_with_the_guest_root_the_program_runs_that_case() {
    let scratch = Scratch::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")),
        "contract-runner-form",
    )
    .expect("create the scratch directory");
    for &case in CASES {
        let driver = named(scratch.path(), &format!("{NAME}-{case}"));
        let out = run_as(&driver, &["/"]);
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
        for args in [&["/srv"][..], &[], &["/", "/"]] {
            let out = run_as(&driver, args);
            assert_eq!(out.status.code(), Some(2), "{case} {args:?}: {out:?}");
            assert_eq!(
                String::from_utf8_lossy(&out.stderr),
                usage(),
                "{case} {args:?}"
            );
        }
    }
    for name in [
        format!("{NAME}-no-such-case"),
        format!("{NAME}hookless-force"),
        format!("{NAME}-HOOKLESS-FORCE"),
    ] {
        let out = run_as(&named(scratch.path(), &name), &["/"]);
        assert_eq!(out.status.code(), Some(2), "{name}: {out:?}");
        assert_eq!(String::from_utf8_lossy(&out.stderr), usage(), "{name}");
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
