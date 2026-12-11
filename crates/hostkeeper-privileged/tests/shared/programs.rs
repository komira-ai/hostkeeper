//! The programs under test of the privileged tests, each taken by path
//! (`hostkeeper_testkit::programs`): the program cargo built for its role, which only forwards to
//! the shipped program's command line, unless the crate's programs file names another build's.
//!
//! - `coordinator`: `hostkeeper-coordinator` (`hostkeeper-privileged-coordinator`);
//! - `daemon`: `hostkeeper` (`hostkeeper-device-daemon`);
//! - `pxe`: `pxe` (`hostkeeper-privileged-pxe`).
//!
//! The test builds with ports or fixtures of the tests' own (`hostkeeper-selfupdate-daemon`,
//! `hostkeeper-named-daemon`, `hostkeeper-failing-daemon`) and the fixtures (`tierstore-like`,
//! `hello-e2e`, the fixture hook, the slot service) are no role here: they are programs of the
//! tests, not programs under test.
#![allow(dead_code, reason = "each test file uses part of the programs")]

use std::path::{Path, PathBuf};

use hostkeeper_testkit::programs::{ProgramError, program};

/// The programs file of the privileged tests: a TOML table of `role = "path"`, read when it is
/// there. Nothing of the repository writes it; a run that judges another build writes it first.
pub const PROGRAMS_FILE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/programs.toml");

/// The roles of the privileged tests, each with the program cargo built for it.
pub const ROLES: [(&str, &str); 3] = [
    (
        "coordinator",
        env!("CARGO_BIN_EXE_hostkeeper-privileged-coordinator"),
    ),
    ("daemon", env!("CARGO_BIN_EXE_hostkeeper-device-daemon")),
    ("pxe", env!("CARGO_BIN_EXE_hostkeeper-privileged-pxe")),
];

/// The program under test `role` by the programs file `file`.
///
/// # Errors
/// [`ProgramError`]: no program for the role, which it names with its path.
pub fn by_file(file: &Path, role: &str) -> Result<PathBuf, ProgramError> {
    program(file, &ROLES, role)
}

/// The path of the program under test `role`, by [`PROGRAMS_FILE`].
///
/// # Panics
/// When there is none: the test fails with the refusal, which names the role and the path.
pub fn under_test(role: &str) -> String {
    by_file(Path::new(PROGRAMS_FILE), role)
        .unwrap_or_else(|why| panic!("{why}"))
        .display()
        .to_string()
}
