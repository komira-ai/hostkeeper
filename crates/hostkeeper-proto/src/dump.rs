//! `dump_descriptors --out FILE`: writes [`FILE_DESCRIPTOR_SET`] to FILE, byte for byte; and
//! `dump_operator_api --out FILE`, which writes the operator API's set ([`crate::api_set`]) made
//! from it.
//!
//! The set is the one this crate's code is built with: every file under `proto/hostkeeper`
//! (`hostkeeper.operator.v1` among them) and every file they import, with their comments
//! (source info) and custom options such as `(hostkeeper.secret)`, as `build.rs` encoded it. The
//! dump neither decodes nor encodes it again, so nothing a decoder does not know is lost. It reads
//! no file, clock or variable: the bytes are compiled in, and the same build writes the same
//! file every time, so it can run with an empty environment in an empty directory (buildrules'
//! `proto_descriptors` rule, the target `:proto_descriptors` of this package).
//!
//! `dump_operator_api` writes [`crate::api_set::operator_api`] of the same bytes: the files of
//! `hostkeeper.operator.v1` as they are, the files they import without their services, no other
//! file. It too reads nothing, and its set is the same bytes every time (the target
//! `:operator_api`, which the reference pages of the docs site are written from).

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

use crate::FILE_DESCRIPTOR_SET;
use crate::api_set::{ApiSetError, operator_api};

/// The one usage line, which a refused command line prints.
const USAGE: &str = "usage: dump_descriptors --out FILE";

/// The one usage line of `dump_operator_api`.
const OPERATOR_USAGE: &str = "usage: dump_operator_api --out FILE";

/// Why the dump wrote nothing.
#[derive(Debug, thiserror::Error)]
pub enum DumpError {
    /// The arguments are not exactly `--out FILE`, with FILE not empty.
    #[error("{USAGE}")]
    Usage,
    /// `dump_operator_api`'s arguments are not exactly `--out FILE`, with FILE not empty.
    #[error("{OPERATOR_USAGE}")]
    OperatorUsage,
    /// The operator API's set could not be made from the whole set.
    #[error("cannot make the operator API's set: {0}")]
    ApiSet(#[from] ApiSetError),
    /// FILE could not be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The path `--out` named.
        path: PathBuf,
        /// What the write failed with.
        source: std::io::Error,
    },
}

/// The path of `--out FILE`, the whole of `args`; `usage` when they are anything else.
fn out_path<I: IntoIterator<Item = OsString>>(
    args: I,
    usage: DumpError,
) -> Result<PathBuf, DumpError> {
    let mut args = args.into_iter();
    let (Some(flag), Some(out), None) = (args.next(), args.next(), args.next()) else {
        return Err(usage);
    };
    if flag != "--out" || out.is_empty() {
        return Err(usage);
    }
    Ok(PathBuf::from(out))
}

/// Writes `bytes` to `path`.
fn write(path: PathBuf, bytes: &[u8]) -> Result<(), DumpError> {
    std::fs::write(&path, bytes).map_err(|source| DumpError::Write { path, source })
}

/// Writes the set to the file `--out` names. `args` are the arguments after the program's name.
pub fn run<I: IntoIterator<Item = OsString>>(args: I) -> Result<(), DumpError> {
    let path = out_path(args, DumpError::Usage)?;
    write(path, FILE_DESCRIPTOR_SET)
}

/// Writes the operator API's set, made from `set`, to the file `--out` names: what
/// `dump_operator_api` does with [`FILE_DESCRIPTOR_SET`]. `args` are the arguments after the
/// program's name.
pub fn run_operator_api<I: IntoIterator<Item = OsString>>(
    set: &[u8],
    args: I,
) -> Result<(), DumpError> {
    let path = out_path(args, DumpError::OperatorUsage)?;
    write(path, &operator_api(set)?)
}

/// The program `dump_descriptors`: exit 0 when the file is written; otherwise the reason on
/// stderr and exit 2 for a refused command line, 1 for a failed write.
pub fn main() -> ExitCode {
    exit_code("dump_descriptors", run(std::env::args_os().skip(1)))
}

/// The program `dump_operator_api`: as [`main`], and exit 1 when the set cannot be made.
pub fn main_operator_api() -> ExitCode {
    exit_code(
        "dump_operator_api",
        run_operator_api(FILE_DESCRIPTOR_SET, std::env::args_os().skip(1)),
    )
}

/// The exit status of a run, and its reason on stderr, after `program`, when it failed.
fn exit_code(program: &str, result: Result<(), DumpError>) -> ExitCode {
    let Err(e) = result else {
        return ExitCode::SUCCESS;
    };
    eprintln!("{program}: {e}");
    match e {
        DumpError::Usage | DumpError::OperatorUsage => ExitCode::from(2),
        DumpError::Write { .. } | DumpError::ApiSet(_) => ExitCode::FAILURE,
    }
}
