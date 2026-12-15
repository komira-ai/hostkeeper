//! `hostkeeper-contract-mcp`: the end-to-end test of hostkeeper's MCP server, the docs site's
//! `//:docs_mcp` (buildrules' protomcp, and the catalog `protodoc catalog` wrote from the operator
//! protos), over the real `hk`, against a stand-in gateway of this program's own.
//!
//! ```text
//! hostkeeper-contract-mcp check --mcp-json FILE --instructions FILE --catalog FILE \
//!     --program NAME=PATH...
//! hostkeeper-contract-mcp environment
//! ```
//!
//! `check` reads the `.mcp.json` example of the docs (`docs/examples/mcp.json`): its one server's
//! `command` and `args` are how every case starts the server, and each `--program NAME=PATH`
//! gives the file a name of it stands for (`hk-mcp`, the server, a copy of protomcp; `hk`, the
//! command line `--call` names); `--catalog` is the server's catalog. It copies the
//! server and its catalog into a directory of its own under the names the example gives them,
//! puts `hk` beside them, writes `hk`'s settings file under a home of its own (the endpoint of
//! the stand-in gateway, its CA and a token file), and then runs each case and each protocol
//! session, every one against a server process of its own whose environment is that `HOME` and
//! a `PATH` of that directory alone. It prints `ok <name>` or `FAILED <name>: <why>` for each and
//! exits 0 when every one passed, 1 when one failed, and 2 on a usage error.
//!
//! `environment` is the command a case starts the server with in place of `hk`: it reads its
//! standard input whole and prints one JSON object, its arguments (`argv`), its environment
//! (`environment`) and the request it read (`request`), so that the case sees what protomcp gave
//! the command it ran.
//!
//! The root BUCK's `//:mcp_examples` runs `check` as a build action of `//:docs` on the farm;
//! no cargo test runs it, since protomcp is built by Buck2 alone. A program of the tests, outside
//! the measured set like every file under `tests/`.

#[path = "mcp/cases.rs"]
mod cases;
#[path = "mcp/gateway.rs"]
mod gateway;
#[path = "mcp/server.rs"]
mod server;
#[path = "mcp/sessions.rs"]
mod sessions;
#[path = "mcp/setup.rs"]
mod setup;

use std::ffi::OsString;
use std::io::Read as _;
use std::process::ExitCode;

use serde_json::{Map, Value, json};

/// The usage line a refused command line prints.
const USAGE: &str = "usage: hostkeeper-contract-mcp check --mcp-json FILE --instructions FILE \
                     --catalog FILE --program NAME=PATH... | hostkeeper-contract-mcp environment";

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    match args.first().and_then(|word| word.to_str()) {
        Some("environment") => environment(),
        Some("check") => check(&args[1..]),
        _ => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

/// `check`: the cases and the sessions, each against a server of its own.
fn check(args: &[OsString]) -> ExitCode {
    let flags = match setup::Flags::parse(args) {
        Ok(flags) => flags,
        Err(why) => {
            eprintln!("hostkeeper-contract-mcp: {why}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    let setup = match setup::Setup::new(&flags) {
        Ok(setup) => setup,
        Err(why) => {
            println!("FAILED setup: {why}");
            return ExitCode::from(1);
        }
    };
    let mut failed = 0_usize;
    for (name, case) in cases::CASES.iter().chain(sessions::SESSIONS) {
        match case(&setup) {
            Ok(()) => println!("ok {name}"),
            Err(why) => {
                failed += 1;
                println!("FAILED {name}: {why}");
            }
        }
    }
    // Last, over what every case and session printed: no secret in any output.
    match cases::no_secret_in_any_output(&setup) {
        Ok(()) => println!("ok no_secret_in_any_output"),
        Err(why) => {
            failed += 1;
            println!("FAILED no_secret_in_any_output: {why}");
        }
    }
    if failed == 0 {
        ExitCode::SUCCESS
    } else {
        println!("{failed} failed");
        ExitCode::from(1)
    }
}

/// `environment`: what protomcp gave the command it ran, as one JSON object on stdout.
#[expect(
    clippy::disallowed_methods,
    reason = "the stand-in command reports the environment protomcp gave it, which is what the case checks"
)]
fn environment() -> ExitCode {
    let mut stdin = String::new();
    if let Err(error) = std::io::stdin().read_to_string(&mut stdin) {
        eprintln!("hostkeeper-contract-mcp environment: cannot read stdin: {error}");
        return ExitCode::from(1);
    }
    let argv: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|word| word.to_string_lossy().into_owned())
        .collect();
    let mut environment = Map::new();
    for (name, value) in std::env::vars_os() {
        let name = name.to_string_lossy().into_owned();
        // What an instrumented build sets in itself, which no parent passed.
        if name.starts_with("__LLVM_PROFILE_RT") {
            continue;
        }
        environment.insert(name, Value::String(value.to_string_lossy().into_owned()));
    }
    let request = serde_json::from_str::<Value>(stdin.trim()).unwrap_or(Value::Null);
    println!(
        "{}",
        json!({"argv": argv, "environment": environment, "request": request})
    );
    ExitCode::SUCCESS
}
