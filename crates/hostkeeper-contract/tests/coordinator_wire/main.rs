//! The coordinator's wire, as its hosts, its operator and CI see it: the real serve loop on
//! loopback TCP with mutual TLS, called by stand-in hosts that enroll and heartbeat, and by the
//! operator and CI through the generated gRPC clients. Every other component of ours is a
//! stand-in here; the daemon is never in this binary.
//!
//! The clock of the coordinator is the test's ([`support::Coordinator::at`]), so a scenario
//! moves time by setting it and asserts on what the coordinator ordered and why, never on how
//! long anything took.

mod force_gate;
mod halt_scope;
mod install_order;
mod maintenance;
mod silent_host;
mod support;
