//! The one thing of the daemon's link that the tests replace: how the coordinator's name is
//! looked up.
//!
//! The daemon looks the name up through a [`Lookup`], which `cli::host_links` makes of
//! `coordinator_address::host_lookup()`: the system resolver (`getaddrinfo`) behind a
//! [`BackgroundLookup`] that waits [`hostkeeper_link::LOOKUP_SECS`] for it. [`Resolver`] is the
//! inner lookup in its place, which the test sets to answer, to fail the way `getaddrinfo` does,
//! or to hang until the test lets it go; [`Resolver::bounded`] puts it behind the daemon's own
//! [`BackgroundLookup`], so that a lookup that hangs is given up on by the daemon's own code.
//!
//! No outcome depends on how fast anything runs. A lookup that answers or fails is waited for
//! with the daemon's own bound, [`hostkeeper_link::LOOKUP_SECS`], and returns at once, so no load
//! makes the bound pass over it. A lookup that hangs never returns while the test runs, so the
//! bound always passes over it, and the bound it is waited for with, [`HANG_BOUND`], is short
//! only so that the test does not wait the daemon's seconds for the same outcome.

use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::Duration;

use hostkeeper_link::{BackgroundLookup, LOOKUP_SECS, Lookup};

/// How long the daemon's [`BackgroundLookup`] waits for a lookup that hangs, in place of
/// [`hostkeeper_link::LOOKUP_SECS`]. Such a lookup does not return until the test ends, so the
/// bound passes over it however long it is.
pub const HANG_BOUND: Duration = Duration::from_millis(100);

/// How `getaddrinfo` fails, as the standard library words it: every failure of the resolver
/// other than the system's own is `ErrorKind::Uncategorized` there, which no other crate can
/// name, so the error is [`io::ErrorKind::Other`] with the words the standard library gives.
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
            Failure::NoSuchName => {
                "failed to lookup address information: Name or service not known"
            }
            Failure::TryAgain => {
                "failed to lookup address information: Temporary failure in name resolution"
            }
        }
    }
}

#[derive(Clone, Copy)]
enum Mode {
    Answers(IpAddr),
    Fails(Failure),
    Hangs,
}

struct Script {
    mode: Mutex<Mode>,
    asked: Mutex<Vec<(String, u16)>>,
    released: Mutex<bool>,
    wake: Condvar,
}

impl Script {
    fn mode(&self) -> Mode {
        *self.mode.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn set(&self, mode: Mode) {
        *self.mode.lock().unwrap_or_else(PoisonError::into_inner) = mode;
    }

    fn release(&self) {
        *self.released.lock().unwrap_or_else(PoisonError::into_inner) = true;
        self.wake.notify_all();
    }
}

impl Lookup for Script {
    fn lookup(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        self.asked
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push((host.to_owned(), port));
        match self.mode() {
            Mode::Answers(ip) => Ok(vec![SocketAddr::new(ip, port)]),
            Mode::Fails(failure) => Err(io::Error::other(failure.text())),
            Mode::Hangs => {
                let mut released = self.released.lock().unwrap_or_else(PoisonError::into_inner);
                while !*released {
                    released = self
                        .wake
                        .wait(released)
                        .unwrap_or_else(PoisonError::into_inner);
                }
                Err(io::Error::other("the resolver was let go"))
            }
        }
    }
}

/// The test's control of the coordinator's name. Dropping it lets a hung lookup go, so a test
/// that ends early leaves no thread waiting.
pub struct Resolver {
    script: Arc<Script>,
}

impl Resolver {
    /// A resolver that looks every name up to `ip`.
    pub fn answering(ip: IpAddr) -> Resolver {
        Resolver {
            script: Arc::new(Script {
                mode: Mutex::new(Mode::Answers(ip)),
                asked: Mutex::new(Vec::new()),
                released: Mutex::new(false),
                wake: Condvar::new(),
            }),
        }
    }

    /// From now on, every lookup fails as `getaddrinfo` does.
    pub fn fail(&self, failure: Failure) {
        self.script.set(Mode::Fails(failure));
    }

    /// From now on, every lookup waits until the resolver is dropped.
    pub fn hang(&self) {
        self.script.set(Mode::Hangs);
    }

    /// The names and ports looked up so far, in order.
    pub fn asked(&self) -> Vec<(String, u16)> {
        self.script
            .asked
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The lookup the daemon is given: this resolver behind a [`BackgroundLookup`] of the
    /// daemon's. It is what `host_lookup()` is, with the system resolver replaced: a lookup that
    /// answers or fails is waited for [`LOOKUP_SECS`], and one that hangs [`HANG_BOUND`].
    pub fn bounded(&self) -> Arc<dyn Lookup> {
        Arc::new(Bounded {
            script: self.script.clone(),
            answers: BackgroundLookup::new(self.script.clone(), Duration::from_secs(LOOKUP_SECS)),
            hangs: BackgroundLookup::new(self.script.clone(), HANG_BOUND),
        })
    }
}

/// The daemon's [`BackgroundLookup`] over the script, with the bound the script's mode calls
/// for. The mode changes only between beats, on the test's thread, so the lookup a beat starts
/// is the one this chose the bound for.
struct Bounded {
    script: Arc<Script>,
    answers: BackgroundLookup,
    hangs: BackgroundLookup,
}

impl Lookup for Bounded {
    fn lookup(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        match self.script.mode() {
            Mode::Answers(_) | Mode::Fails(_) => self.answers.lookup(host, port),
            Mode::Hangs => self.hangs.lookup(host, port),
        }
    }
}

impl Drop for Resolver {
    fn drop(&mut self) {
        self.script.release();
    }
}
