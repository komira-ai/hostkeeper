//! The programs under test of the privileged tests, each taken by path
//! (`hostkeeper_testkit::programs`): the program cargo built for its role, which only forwards to
//! the shipped program's command line, unless the crate's programs file, or one beside the test
//! binary ([`programs_file`]), names another build's.
//!
//! - `coordinator`: `hostkeeper-coordinator` (`hostkeeper-privileged-coordinator`);
//! - `daemon`: `hostkeeper` (`hostkeeper-device-daemon`);
//! - `hello`: hello's program, hook and server (`hello-e2e`, which serves the version its package's
//!   file `version` says; `tests/hello_linux.rs` installs it as `/usr/lib/hello/hello`);
//! - `pxe`: `pxe` (`hostkeeper-privileged-pxe`).
//!
//! The test builds with ports or fixtures of the tests' own (`hostkeeper-selfupdate-daemon`,
//! `hostkeeper-named-daemon`, `hostkeeper-failing-daemon`) and the fixtures (`tierstore-like`, the
//! fixture hook, the slot service) are no role here: they are programs of the tests, not programs
//! under test. The macOS test of hello (`tests/device_mac_e2e.rs`) installs `hello-e2e` by its
//! cargo name and takes no role.
#![allow(dead_code, reason = "each test file uses part of the programs")]

use std::path::{Path, PathBuf};

use hostkeeper_testkit::programs::{ProgramError, program};

/// The programs file of the privileged tests: a TOML table of `role = "path"`, read when it is
/// there. Nothing of the repository writes it; a run that judges another build writes it first.
pub const PROGRAMS_FILE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/programs.toml");

/// The name of the programs file a test binary reads from its own directory in place of
/// [`PROGRAMS_FILE`], when it is there: the VM test's package (`tests/hello_vm.rs`) puts its
/// binary and this file side by side, as no path a build baked into the binary is in the guest.
pub const BESIDE_THE_TEST: &str = "programs.toml";

/// The programs file a test reads: [`BESIDE_THE_TEST`] in the directory of `exe` when it is a
/// file there, else [`PROGRAMS_FILE`].
pub fn programs_file(exe: &Path) -> PathBuf {
    exe.parent()
        .map(|dir| dir.join(BESIDE_THE_TEST))
        .filter(|beside| beside.is_file())
        .unwrap_or_else(|| PathBuf::from(PROGRAMS_FILE))
}

/// The roles of the privileged tests, each with the program cargo built for it.
pub const ROLES: [(&str, &str); 4] = [
    (
        "coordinator",
        env!("CARGO_BIN_EXE_hostkeeper-privileged-coordinator"),
    ),
    ("daemon", env!("CARGO_BIN_EXE_hostkeeper-device-daemon")),
    ("hello", env!("CARGO_BIN_EXE_hello-e2e")),
    ("pxe", env!("CARGO_BIN_EXE_hostkeeper-privileged-pxe")),
];

/// The program under test `role` by the programs file `file`.
///
/// # Errors
/// [`ProgramError`]: no program for the role, which it names with its path.
pub fn by_file(file: &Path, role: &str) -> Result<PathBuf, ProgramError> {
    program(file, &ROLES, role)
}

/// The path of the program under test `role`, by the programs file of this test binary
/// ([`programs_file`]).
///
/// # Panics
/// When there is none: the test fails with the refusal, which names the role and the path.
pub fn under_test(role: &str) -> String {
    let exe = std::env::current_exe().unwrap_or_else(|e| panic!("the test binary's path: {e}"));
    by_file(&programs_file(&exe), role)
        .unwrap_or_else(|why| panic!("{why}"))
        .display()
        .to_string()
}
