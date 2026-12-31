//! The `hk` the workflow lint's run test of the confirm step of `set-desired.yml`
//! (tests/workflows/set_desired_confirm_run_tests.rs) puts at `$RUNNER_TEMP/hk-release/hk`, where
//! the committed steps run it. A program of the tests, not shipped; it reaches no network.
//!
//! Started as `hk <global flags> releases <method> <flags>`, it appends its command line (without
//! its own name) as one line to `calls` in `answers/` beside its own file, and answers by the
//! method:
//!
//! - `set-desired` has no answer, as hk when the coordinator never answers the call: it says
//!   `hk: no answer from <endpoint> (timeout: global)` on stderr, writes no response file and
//!   exits 1;
//! - `converge` has no answer in the same way when `answers/converge-silent` exists. Otherwise it
//!   writes the answer of `Releases.Converge` to the file `--response-file` names, with a line
//!   break after it, as hk does: `{"convergence":{"desired":"<version>","state":"CONVERGENCE_STATE_IN_PROGRESS"}}`
//!   with the first line of `answers/desired` as the version, or, when there is no such file (the
//!   coordinator holds no version), `{"convergence":{"state":"CONVERGENCE_STATE_UNSPECIFIED"}}`;
//! - `wait` writes `{"outcome":"WAIT_OUTCOME_CONVERGED"}` to the file `--response-file` names.
//!
//! Any other method exits 2.

use std::io::Write;
use std::path::PathBuf;
use std::process::ExitCode;

/// The value after `flag` in `args`.
fn value<'a>(args: &'a [String], flag: &str) -> Option<&'a str> {
    let at = args.iter().position(|a| a == flag)?;
    args.get(at + 1).map(String::as_str)
}

/// A call that got no answer: what hk says on stderr, and its exit code 1.
fn no_answer(args: &[String]) -> ExitCode {
    let endpoint = value(args, "--endpoint").unwrap_or_default();
    eprintln!("hk: no answer from {endpoint} (timeout: global)");
    ExitCode::from(1)
}

/// Writes `body` and a line break to the file of `--response-file`.
fn respond(args: &[String], body: &str) -> ExitCode {
    let Some(file) = value(args, "--response-file") else {
        return ExitCode::from(2);
    };
    match std::fs::write(file, format!("{body}\n")) {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::from(1),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    let Some(data) = args
        .first()
        .map(PathBuf::from)
        .and_then(|path| path.parent().map(|dir| dir.join("answers")))
    else {
        return ExitCode::from(2);
    };
    let Some(at) = args.iter().position(|a| a == "releases") else {
        return ExitCode::from(2);
    };
    let line = format!("{}\n", args.get(1..).unwrap_or_default().join(" "));
    let recorded = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(data.join("calls"))
        .and_then(|mut calls| calls.write_all(line.as_bytes()));
    if recorded.is_err() {
        return ExitCode::from(2);
    }
    match args.get(at + 1).map(String::as_str) {
        Some("set-desired") => no_answer(&args),
        Some("converge") if data.join("converge-silent").exists() => no_answer(&args),
        Some("converge") => match std::fs::read_to_string(data.join("desired")) {
            Ok(text) => {
                let version = text.lines().next().unwrap_or_default();
                respond(
                    &args,
                    &format!(
                        "{{\"convergence\":{{\"desired\":\"{version}\",\"state\":\"CONVERGENCE_STATE_IN_PROGRESS\"}}}}"
                    ),
                )
            }
            Err(_) => respond(
                &args,
                "{\"convergence\":{\"state\":\"CONVERGENCE_STATE_UNSPECIFIED\"}}",
            ),
        },
        Some("wait") => respond(&args, "{\"outcome\":\"WAIT_OUTCOME_CONVERGED\"}"),
        _ => ExitCode::from(2),
    }
}
