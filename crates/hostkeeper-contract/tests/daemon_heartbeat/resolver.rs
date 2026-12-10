//! The one thing of the daemon's link that the tests replace: how the coordinator's name is
//! looked up.
//!
//! The shipped daemon looks the name up through the system resolver (`getaddrinfo`) behind its
//! own `BackgroundLookup`, which waits `hostkeeper_link::LOOKUP_SECS` for it. The daemon's test
//! build has the lookup file in the system resolver's place: a [`Resolver`] writes it, to answer,
//! to fail the way `getaddrinfo` does, or to hang, and reads back each lookup the daemon made
//! from the asked file (`hostkeeper_contract::daemon_build` says both). The daemon's own
//! `BackgroundLookup` is still around it, so a lookup that hangs is given up on by the daemon's
//! own code, at a bound the test build shortens for a lookup that hangs.
//!
//! No outcome depends on how fast anything runs. A lookup that answers or fails returns at once,
//! well within the daemon's bound. A lookup that hangs never returns while the daemon runs, so
//! the bound always passes over it.

use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};

use hostkeeper_contract::daemon_build::{Lookup, NO_SUCH_NAME, TRY_AGAIN, parse_asked};
use hostkeeper_testkit::Scratch;

/// How `getaddrinfo` fails, as the standard library words it.
#[derive(Clone, Copy, Debug)]
pub enum Failure {
    /// `EAI_NONAME`: the zone answered that the name does not exist (NXDOMAIN).
    NoSuchName,
    /// `EAI_AGAIN`: the resolver could not get an answer (SERVFAIL, or its upstream is down).
    TryAgain,
}

impl Failure {
    /// The words of the error the standard library makes of the failure.
    pub fn text(self) -> &'static str {
        match self {
            Failure::NoSuchName => NO_SUCH_NAME,
            Failure::TryAgain => TRY_AGAIN,
        }
    }

    fn lookup(self) -> Lookup {
        match self {
            Failure::NoSuchName => Lookup::NoSuchName,
            Failure::TryAgain => Lookup::TryAgain,
        }
    }
}

/// The test's control of the coordinator's name: the lookup file and the asked file, in a
/// scratch directory of their own.
pub struct Resolver {
    dir: Scratch,
}

impl Resolver {
    /// A resolver that looks every name up to `ip`.
    pub fn answering(ip: IpAddr) -> Resolver {
        let resolver = Resolver {
            dir: Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), "resolver")
                .expect("a scratch directory"),
        };
        resolver.set(Lookup::Answer(ip));
        resolver
    }

    /// From now on, every lookup fails as `getaddrinfo` does.
    pub fn fail(&self, failure: Failure) {
        self.set(failure.lookup());
    }

    /// From now on, every lookup waits for as long as the daemon runs.
    pub fn hang(&self) {
        self.set(Lookup::Hang);
    }

    /// The names and ports looked up so far, in order.
    pub fn asked(&self) -> Vec<(String, u16)> {
        fs::read_to_string(self.asked_file())
            .unwrap_or_default()
            .lines()
            .map(|line| parse_asked(line).unwrap_or_else(|why| panic!("{why}")))
            .collect()
    }

    /// The lookup file the daemon reads at each lookup.
    pub fn lookup_file(&self) -> PathBuf {
        self.dir.path().join("lookup")
    }

    /// The file the daemon writes each lookup to.
    pub fn asked_file(&self) -> PathBuf {
        self.dir.path().join("asked")
    }

    /// Writes `lookup` to the lookup file: beside it, then renamed over it, so that a lookup
    /// never reads half a line.
    fn set(&self, lookup: Lookup) {
        let next = self.dir.path().join("lookup.next");
        fs::write(&next, format!("{lookup}\n")).expect("the lookup file");
        fs::rename(&next, self.lookup_file()).expect("the lookup file");
    }
}
