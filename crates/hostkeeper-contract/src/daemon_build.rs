//! The test build of the daemon, which `tests/daemon_heartbeat` starts by path, and the lines
//! the suite and it speak.
//!
//! The test build is the daemon's heartbeat loop and coordinator link as they ship, over fakes of
//! the host under it (the step launcher, the package store, the service manager, the processes,
//! the health URLs, the units and the filesystem of placement), with the lookup of the
//! coordinator's name the suite's. It runs as the suite's user in a scratch directory, and beats
//! only when the suite says so:
//!
//! ```text
//! hostkeeper-contract-daemon --root DIR --config FILE --lookup FILE --asked FILE [--host FILE]
//! ```
//!
//! - `--root`: the host's root: `state/` (where the daemon keeps the address it last reached the
//!   coordinator at), `packages/` (the packages installed, each `<name>/<version>/target.json`
//!   and `<name>/current`), `placed/` and `pki/` (an enrolled generation and `current`).
//! - `--config`: the daemon config, TOML, as `hostkeeper.toml` holds it.
//! - `--lookup`: one line, [`Lookup`], read at each lookup of the coordinator's name: what it
//!   answers. `--asked`: each lookup appends one line, `<name> <port>` ([`asked_line`]).
//! - `--host`: lines of [`HostLine`], read before each beat: which units run and are healthy.
//!
//! On standard input, each line [`BEAT`] is one heartbeat; standard output answers it with the
//! lines the daemon logged in it, each a [`Said::Log`], then one [`Said::Sent`] or
//! [`Said::NotSent`] with the daemon's words for why (the link's error, [`NOT_ENROLLED`] or
//! [`NO_FACTS`]). The end of standard input ends the program, exit 0; a bad flag is exit 2.
//! A build of the daemon in another language is judged by the same suite when its test build
//! speaks the same lines.

use std::fmt;
use std::net::IpAddr;

/// The line of standard input that asks for one heartbeat.
pub const BEAT: &str = "beat";

/// The words of the standard library for `getaddrinfo`'s `EAI_NONAME` (NXDOMAIN).
pub const NO_SUCH_NAME: &str = "failed to lookup address information: Name or service not known";

/// The words of the standard library for `getaddrinfo`'s `EAI_AGAIN` (SERVFAIL, an upstream that
/// is down).
pub const TRY_AGAIN: &str =
    "failed to lookup address information: Temporary failure in name resolution";

/// The words of [`Said::NotSent`] for a beat not sent because the host has no certificate.
pub const NOT_ENROLLED: &str = "the host is not enrolled";

/// The words of [`Said::NotSent`] for a beat not sent because the step records could not be read.
pub const NO_FACTS: &str = "the step records cannot be read";

/// A line that is not one of the protocol's.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
#[error("not a {what} line: {line:?}")]
pub struct LineError {
    /// What the line should have been.
    pub what: &'static str,
    /// The line.
    pub line: String,
}

fn refused<T>(what: &'static str, line: &str) -> Result<T, LineError> {
    Err(LineError {
        what,
        line: line.to_owned(),
    })
}

/// What the lookup of the coordinator's name does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lookup {
    /// It answers this address: `answer <ip>`.
    Answer(IpAddr),
    /// It fails as for a name that does not exist: `no-such-name`, [`NO_SUCH_NAME`].
    NoSuchName,
    /// It fails as when the resolver cannot answer: `try-again`, [`TRY_AGAIN`].
    TryAgain,
    /// It does not return while the program runs: `hang`.
    Hang,
}

impl Lookup {
    /// The lookup a line says.
    ///
    /// # Errors
    /// [`LineError`]: no such line.
    pub fn parse(line: &str) -> Result<Lookup, LineError> {
        match line.trim().split_once(' ') {
            Some(("answer", ip)) => ip
                .parse()
                .map(Lookup::Answer)
                .or_else(|_| refused("lookup", line)),
            None if line.trim() == "no-such-name" => Ok(Lookup::NoSuchName),
            None if line.trim() == "try-again" => Ok(Lookup::TryAgain),
            None if line.trim() == "hang" => Ok(Lookup::Hang),
            _ => refused("lookup", line),
        }
    }

    /// The words of the failure, for the two that fail.
    #[must_use]
    pub fn failure(self) -> Option<&'static str> {
        match self {
            Lookup::NoSuchName => Some(NO_SUCH_NAME),
            Lookup::TryAgain => Some(TRY_AGAIN),
            Lookup::Answer(_) | Lookup::Hang => None,
        }
    }
}

impl fmt::Display for Lookup {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Lookup::Answer(ip) => write!(f, "answer {ip}"),
            Lookup::NoSuchName => f.write_str("no-such-name"),
            Lookup::TryAgain => f.write_str("try-again"),
            Lookup::Hang => f.write_str("hang"),
        }
    }
}

/// The line of the asked file for one lookup of `name` and `port`.
#[must_use]
pub fn asked_line(name: &str, port: u16) -> String {
    format!("{name} {port}")
}

/// The name and port of a line of the asked file.
///
/// # Errors
/// [`LineError`]: no name and port.
pub fn parse_asked(line: &str) -> Result<(String, u16), LineError> {
    line.split_once(' ')
        .and_then(|(name, port)| Some((name.to_owned(), port.parse().ok()?)))
        .map_or_else(|| refused("asked", line), Ok)
}

/// What a unit of the host does, read before each beat.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HostLine {
    /// `serves <service> <version> <unit>`: the unit runs the executable the service's version
    /// was sealed with, and the service's health URL answers 200.
    Serves {
        /// The service.
        service: String,
        /// Its version.
        version: String,
        /// The unit that runs it.
        unit: String,
    },
    /// `stops <unit>`: the unit is stopped.
    Stops {
        /// The unit.
        unit: String,
    },
}

impl HostLine {
    /// The host line a line says.
    ///
    /// # Errors
    /// [`LineError`]: no such line.
    pub fn parse(line: &str) -> Result<HostLine, LineError> {
        let words: Vec<&str> = line.split_whitespace().collect();
        match words.as_slice() {
            ["serves", service, version, unit] => Ok(HostLine::Serves {
                service: (*service).to_owned(),
                version: (*version).to_owned(),
                unit: (*unit).to_owned(),
            }),
            ["stops", unit] => Ok(HostLine::Stops {
                unit: (*unit).to_owned(),
            }),
            _ => refused("host", line),
        }
    }
}

impl fmt::Display for HostLine {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            HostLine::Serves {
                service,
                version,
                unit,
            } => write!(f, "serves {service} {version} {unit}"),
            HostLine::Stops { unit } => write!(f, "stops {unit}"),
        }
    }
}

/// A line of the program's standard output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Said {
    /// `log <line>`: a line the daemon logged during the beat.
    Log(String),
    /// `sent`: the beat was sent and answered.
    Sent,
    /// `not-sent <why>`: the beat was not sent, and the daemon's words for why.
    NotSent(String),
}

impl Said {
    /// What a line says.
    ///
    /// # Errors
    /// [`LineError`]: no such line.
    pub fn parse(line: &str) -> Result<Said, LineError> {
        if line == "sent" {
            return Ok(Said::Sent);
        }
        match line.split_once(' ') {
            Some(("log", text)) => Ok(Said::Log(text.to_owned())),
            Some(("not-sent", why)) => Ok(Said::NotSent(why.to_owned())),
            _ => refused("said", line),
        }
    }
}

impl fmt::Display for Said {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Said::Log(text) => write!(f, "log {text}"),
            Said::Sent => f.write_str("sent"),
            Said::NotSent(why) => write!(f, "not-sent {why}"),
        }
    }
}

#[cfg(test)]
#[path = "daemon_build_tests.rs"]
mod tests;
