//! The coordinator's wire, as its hosts and its operator see it: the coordinator under test, a
//! program taken by path ([`programs`]) and started as a process of its own, `serve` on loopback
//! TCP with mutual TLS, called by stand-in hosts that enroll and heartbeat, and by the operator
//! through the generated gRPC clients. Every other component of ours is a stand-in here; the
//! daemon is never in this binary.
//!
//! The clock of the coordinator is the test's ([`support::Coordinator::at`]), so a scenario
//! moves time by setting it and asserts on what the coordinator ordered and why, never on how
//! long anything took.

mod by_path;
#[path = "../shared/child.rs"]
mod child;
mod force_gate;
mod halt_scope;
mod install_order;
mod maintenance;
#[path = "../shared/programs.rs"]
mod programs;
mod silent_host;
mod support;
