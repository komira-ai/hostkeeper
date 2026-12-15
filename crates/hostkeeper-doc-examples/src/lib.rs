//! The checker of the documentation's example files: the files under `docs/examples/` (the
//! `[examples] roots` of docs/docs.toml), which the pages of the docs site link to and the site
//! shows. Each file is read by the parser of the program that takes it, the same code that program
//! runs, so a file the site shows is one that program loads:
//!
//! | file name | read by | the program and flag that take it |
//! |---|---|---|
//! | `hostkeeper.toml` | `hostkeeper_config::daemon::DaemonConfig::parse` | the daemon, `/etc/hostkeeper/hostkeeper.toml` |
//! | `operator-keys.toml` | `hostkeeper_coordinator::operator_keys::OperatorKeys::from_file` | the coordinator, `--operator-keys-file` |
//! | `host-prerequisites.toml` | `hostkeeper_coordinator::prerequisites::HostPrerequisites::from_file` | the coordinator, `--host-prerequisites-file` |
//! | `<name>.hk` | `hostkeeper_hk::run`, against the fake gateway ([`gateway`]) | `hk`, one command ([`hk_example`]) |
//!
//! A file is known by its name alone; any other name is refused, so an example added under the
//! root is checked only once this table says how. The one other file of the root, `mcp.json`,
//! the MCP client settings docs/mcp.md shows, is no program's input here: the end-to-end test of
//! the MCP server (the root BUCK's `//:mcp_examples`) starts the server from it. The daemon config
//! is read as text, with no rule of owner or mode: those hold the host's file, not an example. An
//! `hk` example is run, and the request `hk` sent compared with its `<name>.hk.expected`, written
//! by hand.
//!
//! The program, `hostkeeper-doc-examples FILE...`, checks each file and writes one line on stderr
//! for each one refused, naming the file and why. Exit status: 0 when every file is accepted, 1
//! when one is refused, 2 when no file is given. The docs site's build runs it on every example
//! file (the `doc_examples` targets `config_examples` and `skill_examples` of the root BUCK,
//! buildrules' rules/docs), and its check lists no example file a run did not pass. It takes no
//! setting from the environment; the one variable it reads is the platform's temporary directory
//! (`TMPDIR`, which the build sets to a directory of each action's own), under which an `hk`
//! example's run writes its CA and token in a directory it removes when the run ends.
//!
//! The crate's second program, `hostkeeper-doc-reference` ([`reference`]), checks the reference
//! pages the docs site's build writes of the operator API.

use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub mod gateway;
pub mod hk_example;
pub mod reference;

use hk_example::HkExampleError;

use hostkeeper_config::daemon::{ConfigError, DaemonConfig};
use hostkeeper_coordinator::operator_keys::{OperatorKeys, OperatorKeysError};
use hostkeeper_coordinator::prerequisites::{HostPrerequisites, PrerequisitesError};

/// What an example file is, by its name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Example {
    /// `hostkeeper.toml`: the daemon config.
    DaemonConfig,
    /// `operator-keys.toml`: the coordinator's operator keys file.
    OperatorKeys,
    /// `host-prerequisites.toml`: the coordinator's host prerequisites file.
    HostPrerequisites,
    /// `<name>.hk`: one command of `hk`.
    HkCommand,
}

impl Example {
    /// The example `path` is, by its file name; `None` for a name the table of the crate does
    /// not have, and for a path with no file name or one that is not UTF-8.
    #[must_use]
    pub fn of(path: &Path) -> Option<Example> {
        match path.file_name()?.to_str()? {
            "hostkeeper.toml" => Some(Example::DaemonConfig),
            "operator-keys.toml" => Some(Example::OperatorKeys),
            "host-prerequisites.toml" => Some(Example::HostPrerequisites),
            name if name.len() > ".hk".len() && name.ends_with(".hk") => Some(Example::HkCommand),
            _ => None,
        }
    }
}

/// Why an example file is refused. Each text starts with the file's path.
#[derive(Debug, thiserror::Error)]
pub enum ExampleError {
    /// The file's name is none the crate knows.
    #[error(
        "{path}: no reader takes a file of this name; the names are hostkeeper.toml, \
         operator-keys.toml, host-prerequisites.toml and <name>.hk"
    )]
    UnknownName {
        /// The file.
        path: String,
    },
    /// The daemon config cannot be read as UTF-8 text.
    #[error("{path}: cannot read the file: {source}")]
    Read {
        /// The file.
        path: String,
        /// What reading it said.
        #[source]
        source: io::Error,
    },
    /// The daemon config's reader refused it.
    #[error("{path}: the daemon config is refused: {source}")]
    DaemonConfig {
        /// The file.
        path: String,
        /// The reader's refusal.
        #[source]
        source: ConfigError,
    },
    /// The coordinator's reader of the operator keys file refused it.
    #[error("{path}: {source}")]
    OperatorKeys {
        /// The file.
        path: String,
        /// The reader's refusal, which names the flag.
        #[source]
        source: OperatorKeysError,
    },
    /// The coordinator's reader of the host prerequisites file refused it.
    #[error("{path}: {source}")]
    HostPrerequisites {
        /// The file.
        path: String,
        /// The reader's refusal, which names the flag.
        #[source]
        source: PrerequisitesError,
    },
    /// The `hk` example's run refused it.
    #[error(transparent)]
    Hk(#[from] HkExampleError),
}

/// Reads the example file at `path` with the reader its name says; an `hk` example's run puts its
/// files under `scratch`.
///
/// # Errors
/// [`ExampleError`]: a name no reader takes, a daemon config that cannot be read as text, or the
/// reader's own refusal.
pub fn check(path: &Path, scratch: &Path) -> Result<Example, ExampleError> {
    let shown = path.display().to_string();
    let Some(example) = Example::of(path) else {
        return Err(ExampleError::UnknownName { path: shown });
    };
    match example {
        Example::DaemonConfig => {
            let text = std::fs::read_to_string(path).map_err(|source| ExampleError::Read {
                path: shown.clone(),
                source,
            })?;
            DaemonConfig::parse(&text).map_err(|source| ExampleError::DaemonConfig {
                path: shown,
                source,
            })?;
        }
        Example::OperatorKeys => {
            OperatorKeys::from_file(path).map_err(|source| ExampleError::OperatorKeys {
                path: shown,
                source,
            })?;
        }
        Example::HostPrerequisites => {
            HostPrerequisites::from_file(path).map_err(|source| {
                ExampleError::HostPrerequisites {
                    path: shown,
                    source,
                }
            })?;
        }
        Example::HkCommand => hk_example::check(path, scratch)?,
    }
    Ok(example)
}

/// The program: checks each of `files`, an `hk` example's run with its files under `scratch`, and
/// writes a line on `err` for each refused, as the crate says, and returns the exit status. A line
/// that cannot be written is not retried: the status already says the run failed.
pub fn run(files: &[PathBuf], scratch: &Path, err: &mut impl Write) -> u8 {
    if files.is_empty() {
        let _ = writeln!(err, "usage: hostkeeper-doc-examples FILE...");
        return 2;
    }
    let mut status = 0;
    for file in files {
        if let Err(refused) = check(file, scratch) {
            let _ = writeln!(err, "hostkeeper-doc-examples: {refused}");
            status = 1;
        }
    }
    status
}

/// The program `hostkeeper-doc-examples`: [`run`] on the process's arguments, with the files of
/// an `hk` example's run in a directory of its own under the system's temporary directory, removed
/// when the run ends.
#[must_use]
pub fn main() -> std::process::ExitCode {
    let files: Vec<PathBuf> = std::env::args_os().skip(1).map(PathBuf::from).collect();
    let scratch =
        std::env::temp_dir().join(format!("hostkeeper-doc-examples-{}", std::process::id()));
    let status = run(&files, &scratch, &mut io::stderr());
    // The run's files are of no use once it ended; a directory never made has nothing to remove.
    let _ = std::fs::remove_dir_all(&scratch);
    std::process::ExitCode::from(status)
}

#[cfg(test)]
mod tests;
