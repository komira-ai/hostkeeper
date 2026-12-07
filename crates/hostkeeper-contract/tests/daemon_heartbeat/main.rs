//! The daemon's heartbeat against a stand-in coordinator.
//!
//! The daemon is the shipped one, at the highest seam its public API gives: `Daemon::new` over
//! the fakes of its privileged ports, the heartbeat loop `Links::heartbeater` makes of it, and
//! the coordinator link `HostLink` with the reach of the coordinator's name, the address file in
//! the state directory and the mutual TLS of the JSON and gRPC routes. A beat is sent by hand
//! (`Heartbeater::beat_once`).
//!
//! Stood in, and nothing else:
//!
//! - the coordinator: a TLS server of the test's own on a loopback socket of port 0
//!   ([`stand_in`]), never the coordinator crate;
//! - the lookup of the coordinator's name ([`resolver`]);
//! - the host under the daemon ([`host`]): the step launcher, the package store, the service
//!   manager, the processes, the health URLs, the units and the filesystem of placement, and the
//!   sources of the host's own facts, which are left out of the heartbeat so that none reads the
//!   machine the test runs on.
//!
//! The scenarios: [`dns_loss`] (the daemon keeps heartbeating over the address it last reached
//! when the coordinator's name cannot be looked up) and [`config_package`] (a package with
//! nothing to observe is healthy on the wire).

mod config_package;
mod dns_loss;
mod host;
mod pki;
mod resolver;
mod stand_in;
