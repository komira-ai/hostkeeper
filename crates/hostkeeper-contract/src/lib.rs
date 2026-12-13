//! Black-box contract tests of the coordinator's wire, the daemon's heartbeat and the MCP
//! server. No crate depends on this one and nothing of it is shipped. The library holds what the
//! test binaries and the test builds of the programs share: the certificates the tests make at
//! run time ([`pki`]), the entry of the coordinator's test build ([`coordinator_build`]), and the
//! lines the daemon's test build and its suite speak ([`daemon_build`]).
//!
//! Each test binary under `tests/` exercises one of our components through its external
//! interface, with stand-ins for every other of ours, and never the coordinator and the daemon
//! together. Each starts the program under test by path, as a process of its own, and talks to
//! it over loopback; the path is the test build cargo made, unless the crate's `programs.toml`
//! (a table of `role = "path"`, read by `hostkeeper_testkit::programs`) names another build's:
//!
//! - `tests/coordinator_wire` (role `coordinator`): the coordinator's test build, `serve` bound
//!   to loopback TCP with mTLS and its file store and a clock the test sets, against stand-in
//!   hosts that enroll and beat, and an operator that calls it with a bearer token;
//! - `tests/daemon_heartbeat` (role `daemon`): the daemon's test build, its real heartbeat link
//!   against a stand-in coordinator, a TLS server of the test's own.
//!
//! One program of `tests/bin` is a test of its own: `hostkeeper-contract-mcp` (`tests/bin/mcp.rs`)
//! runs the docs site's MCP server, which Buck2 alone builds, over the real `hk` against a
//! stand-in gateway. It takes both programs by path as flags, and the root BUCK's
//! `//:mcp_examples` runs it as a build action of the docs site; no cargo test runs it.

pub mod coordinator_build;
pub mod daemon_build;
pub mod pki;
