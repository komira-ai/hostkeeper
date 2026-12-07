//! Black-box contract tests of the coordinator's wire and the daemon's heartbeat. No crate
//! depends on this one and nothing of it is shipped. The library holds what both test binaries
//! share: the certificates they make at run time ([`pki`]).
//!
//! Each test binary under `tests/` exercises one of our components through its external
//! interface, with stand-ins for every other of ours, and never the coordinator and the daemon
//! together:
//!
//! - `tests/coordinator_wire`: the real coordinator's serve loop, bound to loopback TCP with
//!   mTLS and its file store and a clock the test sets, against stand-in hosts that enroll and
//!   beat, and an operator and CI that call it with bearer tokens;
//! - `tests/daemon_heartbeat`: the daemon's real heartbeat link against a stand-in coordinator,
//!   a TLS server of the test's own.

pub mod pki;
