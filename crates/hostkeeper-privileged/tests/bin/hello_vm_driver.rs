//! `hostkeeper-hello-vm-driver`: the driver of `//examples/hello/mojo:hello_vm`, a black-box test
//! that books a VM of the build farm, puts its package over the guest's root and runs this program
//! as root with that root (`/`) as its one argument. It runs the tests of `tests/hello_vm.rs` from
//! their binary, `hello_vm` beside this program, one at a time and by their exact names, with
//! `--ignored` (they are ignored anywhere else), streams the binary's output, and exits 0 only when
//! the binary exited 0 and its summary says that every one of them passed: a name that matches no
//! test fails the run instead of passing it with fewer tests. The guest runs this program with no
//! environment, and `dpkg`, which the rig runs to take hello off between the tests, refuses to run
//! without a `PATH`; so the binary is given root's `PATH` of an Ubuntu host, as `sudo` gives it on
//! the hosts of `privileged.yml`. A program of the tests, outside the measured set like every file
//! under `tests/`.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Command, ExitCode, Stdio};

/// The tests of `tests/hello_vm.rs`, each run by its exact name.
const TESTS: [&str; 3] = [
    "mojo_hello_installs_and_slot_a_serves_the_installed_version",
    "mojo_hello_updates_to_the_second_version_on_the_other_slot",
    "mojo_hello_update_to_the_failing_build_is_rolled_back",
];

/// The test binary, beside this program.
const BINARY: &str = "hello_vm";

/// The `PATH` the test binary is given: root's on an Ubuntu host (`secure_path` of its sudoers).
const ROOT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args != ["/"] {
        eprintln!("usage: hostkeeper-hello-vm-driver / (the guest's root, which the test owns)");
        return ExitCode::from(2);
    }
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("hostkeeper-hello-vm-driver: {why}");
            ExitCode::FAILURE
        }
    }
}

/// Runs the tests and judges their run.
fn run() -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| format!("this program's path: {e}"))?;
    let binary: PathBuf = exe
        .parent()
        .ok_or_else(|| format!("{} has no directory", exe.display()))?
        .join(BINARY);
    let mut child = Command::new(&binary)
        .args(["--ignored", "--exact", "--test-threads=1", "--nocapture"])
        .args(TESTS)
        .env("PATH", ROOT_PATH)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("start {}: {e}", binary.display()))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "the test binary's output".to_owned())?;
    let mut summary = None;
    for line in BufReader::new(stdout).lines() {
        let line = line.map_err(|e| format!("read the test binary's output: {e}"))?;
        println!("{line}");
        if line.starts_with("test result: ") {
            summary = Some(line);
        }
    }
    let status = child
        .wait()
        .map_err(|e| format!("wait for {}: {e}", binary.display()))?;
    judge(status.success(), summary.as_deref())
}

/// Whether a run passed: the binary exited 0 and its summary counts every test of [`TESTS`] as
/// passed and none as failed.
fn judge(exited_0: bool, summary: Option<&str>) -> Result<(), String> {
    let want = format!("test result: ok. {} passed; 0 failed;", TESTS.len());
    match summary {
        Some(line) if exited_0 && line.starts_with(&want) => Ok(()),
        Some(line) => Err(format!("the tests did not all pass: {line}")),
        None => Err("the test binary printed no summary".to_owned()),
    }
}

#[cfg(test)]
mod tests {
    use super::judge;

    /// Proves: a run passes only when the binary exited 0 and its summary counts every test as
    /// passed; fewer passed (a name that matched no test), a failure, a nonzero exit or no summary
    /// at all each fail it, saying why.
    #[test]
    fn a_run_passes_only_with_every_test_passed_and_exit_0() {
        let all = "test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out";
        assert_eq!(judge(true, Some(all)), Ok(()));
        let fewer = "test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out";
        assert_eq!(
            judge(true, Some(fewer)),
            Err(format!("the tests did not all pass: {fewer}"))
        );
        let failed = "test result: FAILED. 2 passed; 1 failed; 0 ignored; 0 measured";
        assert_eq!(
            judge(false, Some(failed)),
            Err(format!("the tests did not all pass: {failed}"))
        );
        assert_eq!(
            judge(false, Some(all)),
            Err(format!("the tests did not all pass: {all}"))
        );
        assert_eq!(
            judge(true, None),
            Err("the test binary printed no summary".to_owned())
        );
    }
}
