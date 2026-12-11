//! The test build of the coordinator, which `tests/coordinator_wire` starts by path: the
//! coordinator's binary with one flag more, `--clock-file <FILE>`, the file of the seconds since
//! its start its clock reads.
//!
//! The coordinator decides over time (its quiet start, when a host is down, when an order is
//! unanswered), and the suite judges those decisions from outside its process, so it sets the
//! clock: it writes the seconds to the file ([`set`]) before it calls the coordinator, and the
//! coordinator reads the file whenever it reads its clock. Every other argument is the
//! binary's own (`hostkeeper-coordinator serve ...`). The shipped binary has no such flag; a
//! build of the coordinator in another language is judged by the same suite when its test build
//! takes the same flag.

use std::ffi::OsString;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use hostkeeper_coordinator::config::main_with_clock;
use hostkeeper_coordinator::service::Clock;
use hostkeeper_oidc::Roots;

/// The flag of the clock file.
pub const CLOCK_FLAG: &str = "--clock-file";

/// Why the test build does not start.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum ClockError {
    /// No `--clock-file`.
    #[error(
        "{CLOCK_FLAG} <FILE> is required: the file of the seconds the coordinator's clock reads"
    )]
    NoFlag,
    /// `--clock-file` is the last argument.
    #[error("{CLOCK_FLAG} takes a file")]
    NoValue,
    /// The clock file cannot be read.
    #[error("cannot read the clock file {}: {why}", file.display())]
    Unreadable {
        /// The clock file.
        file: PathBuf,
        /// The system's words.
        why: String,
    },
    /// The clock file holds something other than a number of seconds.
    #[error("the clock file {} holds {text:?}, not a number of seconds", file.display())]
    NotSeconds {
        /// The clock file.
        file: PathBuf,
        /// What it holds.
        text: String,
    },
    /// The test build's own root certificate could not be made.
    #[error("cannot make the test build's root certificate: {0}")]
    NoRoot(String),
}

/// The clock file `args` name (`--clock-file FILE` or `--clock-file=FILE`, the first if more
/// than one), and the arguments without it.
///
/// # Errors
/// [`ClockError::NoFlag`] or [`ClockError::NoValue`].
pub fn split(args: Vec<OsString>) -> Result<(PathBuf, Vec<OsString>), ClockError> {
    let mut rest = Vec::with_capacity(args.len());
    let mut file = None;
    let mut words = args.into_iter();
    while let Some(arg) = words.next() {
        if file.is_some() {
            rest.push(arg);
            continue;
        }
        let word = arg.to_str();
        let joined = word
            .and_then(|w| w.strip_prefix(CLOCK_FLAG))
            .and_then(|w| w.strip_prefix('='));
        if word == Some(CLOCK_FLAG) {
            file = Some(PathBuf::from(words.next().ok_or(ClockError::NoValue)?));
        } else if let Some(value) = joined {
            file = Some(PathBuf::from(value));
        } else {
            rest.push(arg);
        }
    }
    file.map(|file| (file, rest)).ok_or(ClockError::NoFlag)
}

/// The seconds the clock file `file` holds: a decimal number, blanks around it allowed.
///
/// # Errors
/// [`ClockError::Unreadable`] or [`ClockError::NotSeconds`].
pub fn read(file: &Path) -> Result<u64, ClockError> {
    let text = fs::read_to_string(file).map_err(|e| ClockError::Unreadable {
        file: file.to_owned(),
        why: e.to_string(),
    })?;
    text.trim().parse().map_err(|_| ClockError::NotSeconds {
        file: file.to_owned(),
        text,
    })
}

/// Sets the clock file `file` to `secs`: written beside it and renamed over it, so that a read
/// never sees half a number.
///
/// # Errors
/// The file cannot be written or renamed.
pub fn set(file: &Path, secs: u64) -> io::Result<()> {
    let mut next = file.as_os_str().to_owned();
    next.push(".next");
    fs::write(&next, format!("{secs}\n"))?;
    fs::rename(&next, file)
}

/// The clock that reads `file` each time it is read: the seconds it holds, or the last it read
/// (`first`, before any) when it cannot be read or holds no number.
#[must_use]
pub fn file_clock(file: PathBuf, first: u64) -> Clock {
    let last = AtomicU64::new(first);
    Arc::new(move || {
        let secs = read(&file).unwrap_or_else(|_| last.load(Ordering::SeqCst));
        last.store(secs, Ordering::SeqCst);
        Duration::from_secs(secs)
    })
}

/// The roots the test build trusts to fetch the issuers' keys: one certificate of its own, made
/// at its start, which no server holds the key of. The suites present the coordinator no CI
/// token, so it never fetches the keys; this keeps its start from reading the host's store.
///
/// # Errors
/// [`ClockError::NoRoot`]: the certificate could not be made.
pub fn own_roots() -> Result<Roots, ClockError> {
    let made = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()]).map_err(no_root)?;
    Ok(Roots::Given(vec![made.cert.der().clone()]))
}

/// Why the test build's root could not be made, in rcgen's words.
fn no_root(why: rcgen::Error) -> ClockError {
    ClockError::NoRoot(why.to_string())
}

/// The test build's binary: the clock file split out of `args` and read once, then the
/// coordinator's binary on [`file_clock`], trusting [`own_roots`]. A missing or unreadable clock
/// file is exit 2, as a usage error of the binary is.
#[must_use]
pub fn main(args: Vec<OsString>) -> ExitCode {
    let started = split(args)
        .and_then(|(file, rest)| Ok((read(&file)?, file, rest)))
        .and_then(|(secs, file, rest)| Ok((secs, file, rest, own_roots()?)));
    match started {
        Ok((secs, file, rest, roots)) => main_with_clock(rest, file_clock(file, secs), roots),
        Err(why) => {
            eprintln!("hostkeeper-contract-coordinator: {why}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
#[path = "coordinator_build_tests.rs"]
mod tests;
