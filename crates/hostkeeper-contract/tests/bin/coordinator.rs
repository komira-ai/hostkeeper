//! `hostkeeper-contract-coordinator`: the coordinator's test build, which
//! `tests/coordinator_wire` starts by path. It only forwards to
//! `hostkeeper_contract::coordinator_build::main`, which says what it takes.

fn main() -> std::process::ExitCode {
    hostkeeper_contract::coordinator_build::main(std::env::args_os().collect())
}
