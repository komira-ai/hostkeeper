//! `hello-e2e`: the program the hello `.pkg` of `tests/device_mac_e2e.rs` installs at
//! `/Library/Application Support/hello/bin/hello`, and the hello `.deb` of `tests/hello_linux.rs`
//! at `/usr/lib/hello/hello` (the program under test of the role `hello`). It is hello: the
//! update hook (`update-hook <step>`, or a step as the first word) and every other command line
//! are `hello::main`, unchanged. Only the server differs, in the version it answers `/version`
//! with: hello answers
//! the version it was compiled as (or that followed by `-fail-ready` when started with
//! `--fail-ready`), which is one version for every good package a test builds from one binary,
//! so its own `verify` would refuse every update but one as `wrong_version`. This program answers
//! with the version the package says, the file `version` of the service's directory, the version
//! the daemon installed, which is what a release build of hello answers too: in the `.pkg` layout
//! (macOS) `<exe>/../../version`, which the package installs beside `bin/`; in the `.deb` layout
//! (Linux, the program in the directory it shares with the file) `<exe dir>/version`, which the
//! test's `.deb` installs at `usr/lib/hello/version`. A program of the tests, not shipped.

use std::ffi::OsString;
use std::fs;
use std::path::Path;
use std::process::ExitCode;

use hello::cli::{Command, parse};
use hello::server::{Answer, serve_forever};

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    match parse(&args) {
        Ok(Command::Serve { port, fail_ready }) => serve(port, fail_ready),
        _ => hello::main(),
    }
}

/// hello's server on `127.0.0.1:<port>`, answering the packaged version. Ends only when it
/// cannot serve, with exit 1, as hello's does.
fn serve(port: u16, fail_ready: bool) -> ExitCode {
    let version = match packaged_version() {
        Ok(version) => version,
        Err(why) => {
            eprintln!("hello-e2e: {why}");
            return ExitCode::from(1);
        }
    };
    let listener = match hello::bind_loopback(port) {
        Ok(listener) => listener,
        Err(why) => {
            eprintln!("hello: cannot listen on 127.0.0.1:{port}: {why}");
            return ExitCode::from(1);
        }
    };
    eprintln!("hello {version}: serving on 127.0.0.1:{port}");
    let answer = Answer {
        version: &version,
        fail_ready,
    };
    let why = serve_forever(listener, &answer);
    eprintln!("hello: stopped serving: {why}");
    ExitCode::from(1)
}

/// The directory of the file `version` for the executable `exe`, links resolved: on Linux the
/// executable's own directory (`usr/lib/hello/`, the `.deb`'s), elsewhere the directory above its
/// `bin/` (the `.pkg`'s).
fn version_dir(exe: &Path) -> Option<&Path> {
    let dir = exe.parent()?;
    if cfg!(target_os = "linux") {
        Some(dir)
    } else {
        dir.parent()
    }
}

/// The text of the file `version` of the package's directory ([`version_dir`]), without its line
/// end.
fn packaged_version() -> Result<String, String> {
    let exe = std::env::current_exe()
        .and_then(|path| path.canonicalize())
        .map_err(|e| format!("cannot find the executable: {e}"))?;
    let dir = version_dir(&exe)
        .ok_or_else(|| format!("{} is not in a package's directory", exe.display()))?;
    let file = dir.join("version");
    let text =
        fs::read_to_string(&file).map_err(|e| format!("cannot read {}: {e}", file.display()))?;
    match text.trim() {
        "" => Err(format!("{} is empty", file.display())),
        version => Ok(version.to_owned()),
    }
}
