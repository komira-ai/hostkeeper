//! A program under test started as a process of its own: its standard output read line by line,
//! its standard input written line by line, its standard error kept in a file of the test's
//! scratch directory. Dropping it kills the program and reaps it, so a test that fails leaves
//! nothing running.
#![allow(
    dead_code,
    reason = "the coordinator's suite reads its program's output and writes it no input"
)]

use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::Duration;

/// How long a line of the program is waited for before the test fails: a bound on liveness, far
/// above what any line takes; no test reads it as a time.
const PATIENCE: Duration = Duration::from_secs(60);

/// A program a test started, killed when dropped.
pub struct Child {
    name: String,
    process: std::process::Child,
    stdin: Option<ChildStdin>,
    lines: Receiver<String>,
    err: PathBuf,
}

impl Child {
    /// Starts `program` with `args`; its standard error goes to `<dir>/<name>.err`.
    ///
    /// # Panics
    /// When the program cannot be started, naming it and its path.
    pub fn start(name: &str, program: &Path, args: &[String], dir: &Path) -> Child {
        let err = dir.join(format!("{name}.err"));
        let mut process = Command::new(program)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(File::create(&err).unwrap_or_else(|e| panic!("{}: {e}", err.display())))
            .spawn()
            .unwrap_or_else(|e| panic!("cannot start {name} ({}): {e}", program.display()));
        let stdout = process.stdout.take().expect("a piped standard output");
        let (send, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if send.send(line).is_err() {
                    break;
                }
            }
        });
        Child {
            name: name.to_owned(),
            stdin: process.stdin.take(),
            process,
            lines,
            err,
        }
    }

    /// The program's process id.
    pub fn pid(&self) -> u32 {
        self.process.id()
    }

    /// The next line the program writes to its standard output.
    ///
    /// # Panics
    /// When the program ends, or writes no line within the liveness bound, with what it wrote to
    /// its standard error.
    pub fn line(&mut self) -> String {
        match self.lines.recv_timeout(PATIENCE) {
            Ok(line) => line,
            Err(RecvTimeoutError::Disconnected) => panic!(
                "{} ended; its standard error:\n{}",
                self.name,
                self.stderr()
            ),
            Err(RecvTimeoutError::Timeout) => panic!(
                "{} wrote no line; its standard error:\n{}",
                self.name,
                self.stderr()
            ),
        }
    }

    /// Writes `line` to the program's standard input.
    pub fn send(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().expect("the standard input is open");
        writeln!(stdin, "{line}")
            .and_then(|()| stdin.flush())
            .unwrap_or_else(|e| panic!("{} does not read: {e}", self.name));
    }

    /// What the program wrote to its standard error so far.
    pub fn stderr(&self) -> String {
        std::fs::read_to_string(&self.err).unwrap_or_default()
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        // An error is a program that has already ended; `wait` reaps it either way.
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}
