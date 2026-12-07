//! The harness of the coordinator's wire tests: a real coordinator ([`Coordinator`]) on loopback
//! TCP with mutual TLS, the stand-in hosts that enroll with it and heartbeat to it ([`Host`],
//! [`Daemon`], [`Runs`]), the operator and CI that call its private listener ([`Api`]), and the
//! releases and reports they send.
//!
//! A scenario puts its host groups first ([`Coordinator::put_group`]): the coordinator places
//! hosts by host group once it holds one, and a host is approved into a group that exists. Then
//! it enrolls hosts ([`Coordinator::enroll_linux`], [`Coordinator::enroll_mac`]), sets the clock
//! past the quiet start ([`LATER`]), sets desired versions ([`Api::deploy`]) and beats.

#![allow(
    dead_code,
    reason = "each scenario module uses its own part of these shared helpers"
)]

pub mod api;
pub mod coordinator;
pub mod daemon;
pub mod host;
pub mod releases;
pub mod reports;

pub use api::{Api, Group};
pub use coordinator::{Coordinator, Spec};
pub use daemon::{Daemon, Runs, Said, maintain_of, said};
pub use host::Host;
pub use releases::{config_release, service_release};
pub use reports::mac_report;

use std::time::Duration;

use hostkeeper_oidc::testkit::{STATIC_ISSUER, good_claims, keys, mint};

/// How long a call or a connection is given before it is given up on. A bound on liveness: no
/// test asserts on how long anything took.
pub const PATIENCE: Duration = Duration::from_secs(30);

/// The second of the coordinator's clock it starts at, which is inside its quiet start.
pub const STARTED_AT: u64 = 1_000;

/// A second of the coordinator's clock past its quiet start (`--quiet-secs` of 30): it orders from
/// here on.
pub const LATER: u64 = 2_000;

// The three bounds below are the coordinator's documented ones, written out rather than
// imported: the tests hold the coordinator to them from outside. The silent-host tests fail if
// the coordinator's own values change: they check a silent host holds its place one second
// inside `SILENT_UPDATE_AFTER` and frees it there, that an order is held past `ORDER_AGE`, and
// they step the clock less than `DOWN_AFTER` at a time.

/// How long a host may be silent before the coordinator calls it down, in seconds of its clock.
pub const DOWN_AFTER: u64 = 45;

/// How old an order may get before the coordinator treats it as unanswered, in seconds.
pub const ORDER_AGE: u64 = 120;

/// How long a host that was ordered an update may be silent before the coordinator gives the
/// update up, in seconds.
pub const SILENT_UPDATE_AFTER: u64 = 3_600;

/// The operator's bearer token.
pub const OPERATOR: &str = "operator-token-0123456789abcdef0123456789";

/// A token CI would send: valid for the allow-list the coordinator is started with, with an id no
/// other token has (the coordinator accepts each id once).
pub fn ci_token() -> String {
    mint(&keys()[0], &good_claims(STATIC_ISSUER))
}
