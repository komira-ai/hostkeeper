//! The programs under test of the crate's suites, each taken by path
//! (`hostkeeper_testkit::programs`): the test build cargo made for its role, unless the crate's
//! programs file names another build's. Each suite starts its program as a process of its own
//! ([`crate::child::Child`]).

use std::path::{Path, PathBuf};

use hostkeeper_testkit::programs::{ProgramError, program};

/// The programs file of the crate's suites: a TOML table of `role = "path"`, read when it is
/// there. Nothing of the repository writes it; a run that judges another build writes it first.
pub const PROGRAMS_FILE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/programs.toml");

/// The roles of the crate's suites, each with the test build cargo made for it.
pub const ROLES: [(&str, &str); 2] = [
    (
        "coordinator",
        env!("CARGO_BIN_EXE_hostkeeper-contract-coordinator"),
    ),
    ("daemon", env!("CARGO_BIN_EXE_hostkeeper-contract-daemon")),
];

/// The program under test `role` by the programs file `file`.
///
/// # Errors
/// [`ProgramError`]: no program for the role, which it names with its path.
pub fn by_file(file: &Path, role: &str) -> Result<PathBuf, ProgramError> {
    program(file, &ROLES, role)
}

/// The program under test `role`, by [`PROGRAMS_FILE`].
///
/// # Panics
/// When there is none: the test fails with the refusal, which names the role and the path.
pub fn under_test(role: &str) -> PathBuf {
    by_file(Path::new(PROGRAMS_FILE), role).unwrap_or_else(|why| panic!("{why}"))
}
