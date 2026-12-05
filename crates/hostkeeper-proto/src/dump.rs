//! `dump_descriptors --out FILE`: writes [`FILE_DESCRIPTOR_SET`] to FILE, byte for byte.
//!
//! The set is the one this crate's code is built with: every file under `proto/hostkeeper`
//! (`hostkeeper.operator.v1` among them) and every file they import, with their comments
//! (source info) and custom options such as `(hostkeeper.secret)`, as `build.rs` encoded it. The
//! dump neither decodes nor encodes it again, so nothing a decoder does not know is lost. It reads
//! no file, clock or variable: the bytes are compiled in, and the same build writes the same
//! file every time, so it can run with an empty environment in an empty directory (buildrules'
//! `proto_descriptors` rule, the target `:proto_descriptors` of this package).

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

use crate::FILE_DESCRIPTOR_SET;

/// The one usage line, which a refused command line prints.
pub const USAGE: &str = "usage: dump_descriptors --out FILE";

/// Why the dump wrote nothing.
#[derive(Debug, thiserror::Error)]
pub enum DumpError {
    /// The arguments are not exactly `--out FILE`, with FILE not empty.
    #[error("{USAGE}")]
    Usage,
    /// FILE could not be written.
    #[error("cannot write {}: {source}", path.display())]
    Write {
        /// The path `--out` named.
        path: PathBuf,
        /// What the write failed with.
        source: std::io::Error,
    },
}

/// Writes the set to the file `--out` names. `args` are the arguments after the program's name.
pub fn run<I: IntoIterator<Item = OsString>>(args: I) -> Result<(), DumpError> {
    let mut args = args.into_iter();
    let (Some(flag), Some(out), None) = (args.next(), args.next(), args.next()) else {
        return Err(DumpError::Usage);
    };
    if flag != "--out" || out.is_empty() {
        return Err(DumpError::Usage);
    }
    let path = PathBuf::from(out);
    std::fs::write(&path, FILE_DESCRIPTOR_SET).map_err(|source| DumpError::Write { path, source })
}

/// The program `dump_descriptors`: exit 0 when the file is written; otherwise the reason on
/// stderr and exit 2 for a refused command line, 1 for a failed write.
pub fn main() -> ExitCode {
    exit_code(run(std::env::args_os().skip(1)))
}

/// The exit status of a run, and its reason on stderr when it failed.
fn exit_code(result: Result<(), DumpError>) -> ExitCode {
    let Err(e) = result else {
        return ExitCode::SUCCESS;
    };
    eprintln!("dump_descriptors: {e}");
    match e {
        DumpError::Usage => ExitCode::from(2),
        DumpError::Write { .. } => ExitCode::FAILURE,
    }
}
