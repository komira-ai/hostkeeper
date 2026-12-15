//! The `hk` examples: files `NAME.hk` under `docs/examples/`, each one command of `hk` as an
//! operator types it, which the skill of the docs site links (docs/skill.md) and its bundle
//! carries. Each is run, `hk` in this process with the real command table, against the fake
//! gateway ([`crate::gateway`]), and the request it sent is compared with `NAME.hk.expected`.
//!
//! `NAME.hk` is lines of text. A line that starts with `#`, and a blank line, say what the command
//! does; exactly one other line is the command: `hk`, then its arguments, separated by spaces. An
//! argument with a space in it is written between double quotes, `"canary for 0.3"`, which hold
//! no other `"`. The command names no endpoint, CA or token: the settings file gives them to an
//! operator (docs/operator-cli.md), and the check gives `--endpoint`, `--ca-file` and
//! `--token-file` of the fake gateway before the command's own arguments.
//!
//! `NAME.hk.expected`, written by hand, is the request `hk` sends: its first line `POST ` and the
//! path, its second the JSON body as `hk` writes it, each ended by a newline, and nothing else.
//!
//! The example passes when `hk` exits 0, writes nothing on stderr and prints the gateway's answer,
//! `{}`, and the one request the gateway saw is the expected file's.

use std::ffi::OsString;
use std::io;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::Path;

use hostkeeper_hk::tailnet_wait::Tailnet;
use hostkeeper_hk::xcode_push::Mac;
use hostkeeper_hk::{World, run, ssh, stamp};
use hostkeeper_proto::ctl::COMMANDS;

use crate::gateway::{ANSWER, Gateway, GatewayError};

/// The token the check gives `hk`: the fake gateway takes any.
const TOKEN: &str = "hk-example-token";

/// Why an `hk` example is refused. Each text starts with the example's path.
#[derive(Debug, thiserror::Error)]
pub enum HkExampleError {
    /// The example or its expected file could not be read.
    #[error("{path}: cannot read {file}: {source}")]
    Read {
        /// The example.
        path: String,
        /// The file that could not be read.
        file: String,
        /// What reading it said.
        #[source]
        source: io::Error,
    },
    /// The example holds no command, only comments and blank lines.
    #[error("{path}: no command: every line is a comment or blank")]
    NoCommand {
        /// The example.
        path: String,
    },
    /// The example holds a second command.
    #[error("{path}:{line}: a second command; an example is one command")]
    SecondCommand {
        /// The example.
        path: String,
        /// The line of the second command, from 1.
        line: usize,
    },
    /// The command is not `hk` and its arguments.
    #[error("{path}:{line}: the command does not start with `hk `")]
    NotHk {
        /// The example.
        path: String,
        /// Its line, from 1.
        line: usize,
    },
    /// A quoted argument is not closed, or a `"` is inside a word.
    #[error("{path}:{line}: a quote that does not close an argument")]
    Quote {
        /// The example.
        path: String,
        /// Its line, from 1.
        line: usize,
    },
    /// The scratch files of the run could not be written.
    #[error("{path}: cannot write the run's files under {scratch}: {source}")]
    Scratch {
        /// The example.
        path: String,
        /// The scratch directory.
        scratch: String,
        /// What writing said.
        #[source]
        source: io::Error,
    },
    /// The fake gateway could not start.
    #[error("{path}: {source}")]
    Gateway {
        /// The example.
        path: String,
        /// Why.
        #[source]
        source: GatewayError,
    },
    /// `hk` did not exit 0 with the gateway's answer on stdout and nothing on stderr.
    #[error(
        "{path}: hk exited {code}, expected 0 with {ANSWER} on stdout and nothing on stderr; stdout: {stdout:?}; stderr: {stderr:?}"
    )]
    Run {
        /// The example.
        path: String,
        /// Its exit code.
        code: u8,
        /// What it printed on stdout.
        stdout: String,
        /// What it printed on stderr.
        stderr: String,
    },
    /// The request `hk` sent is not the expected file's.
    #[error("{path}: hk sent {sent:?}; {expected_file} holds {expected:?}")]
    Request {
        /// The example.
        path: String,
        /// The expected file.
        expected_file: String,
        /// What `hk` sent, as the expected file writes it: every request, if not one.
        sent: String,
        /// What the expected file holds.
        expected: String,
    },
}

/// The arguments of the command line `line`, `hk` and the spaces taken off; `None` when a quote
/// does not close an argument.
fn words(line: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    let mut rest = line.trim_start_matches(' ');
    while !rest.is_empty() {
        let (word, after) = if let Some(quoted) = rest.strip_prefix('"') {
            let end = quoted.find('"')?;
            let after = &quoted[end + 1..];
            if !after.is_empty() && !after.starts_with(' ') {
                return None;
            }
            (&quoted[..end], after)
        } else {
            let end = rest.find(' ').unwrap_or(rest.len());
            let word = &rest[..end];
            if word.contains('"') {
                return None;
            }
            (word, &rest[end..])
        };
        out.push(word.to_owned());
        rest = after.trim_start_matches(' ');
    }
    Some(out)
}

/// The arguments of the one command of the example `text`, after `hk`.
fn command(path: &str, text: &str) -> Result<Vec<String>, HkExampleError> {
    let mut found: Option<(usize, &str)> = None;
    for (i, line) in text.lines().enumerate() {
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        if found.is_some() {
            return Err(HkExampleError::SecondCommand {
                path: path.to_owned(),
                line: i + 1,
            });
        }
        found = Some((i + 1, line));
    }
    let Some((line, text)) = found else {
        return Err(HkExampleError::NoCommand {
            path: path.to_owned(),
        });
    };
    let Some(args) = text.strip_prefix("hk ") else {
        return Err(HkExampleError::NotHk {
            path: path.to_owned(),
            line,
        });
    };
    words(args).ok_or_else(|| HkExampleError::Quote {
        path: path.to_owned(),
        line,
    })
}

/// The file at `file` as text, or why not.
fn read(path: &str, file: &Path) -> Result<String, HkExampleError> {
    std::fs::read_to_string(file).map_err(|source| HkExampleError::Read {
        path: path.to_owned(),
        file: file.display().to_string(),
        source,
    })
}

/// What `hk` printed and returned.
struct Ran {
    code: u8,
    stdout: String,
    stderr: String,
}

/// `hk` with `args` in this process: the real command table, nothing on stdin, `home` its home
/// and `uid` the user it runs as.
fn hk(args: &[String], home: &Path, uid: u32) -> Ran {
    let os: Vec<OsString> = args.iter().map(OsString::from).collect();
    let mut stdin = io::empty();
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let no_roots = Vec::<Vec<u8>>::new;
    let mac = Mac::system();
    let tailnet = Tailnet::system();
    let mut world = World {
        table: COMMANDS,
        stamp: stamp::version(),
        stdin: &mut stdin,
        stdout: &mut stdout,
        stderr: &mut stderr,
        home: Some(home.to_path_buf()),
        uid,
        stderr_terminal: false,
        oidc_url: None,
        oidc_token: None,
        web_roots: &no_roots,
        ssh: &ssh::System,
        mac: &mac,
        tailnet: &tailnet,
    };
    let code = run(&mut world, &os);
    Ran {
        code,
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
    }
}

/// Writes the CA and the token `hk` reads into `scratch`, and makes its home there; the user that
/// owns `scratch`, whom `hk` runs as.
fn prepare(scratch: &Path, ca_pem: &str) -> io::Result<u32> {
    std::fs::create_dir_all(scratch.join("home"))?;
    std::fs::write(scratch.join("ca.pem"), ca_pem)?;
    let token = scratch.join("token");
    std::fs::write(&token, TOKEN)?;
    std::fs::set_permissions(&token, std::fs::Permissions::from_mode(0o600))?;
    Ok(std::fs::metadata(scratch)?.uid())
}

/// Runs the example at `path` against the fake gateway, its files under `scratch` (a directory of
/// the run's own, made if it is not there), and compares its request with `<path>.expected`.
///
/// # Errors
/// [`HkExampleError`]: an example or expected file that cannot be read, an example that is not
/// one `hk` command, a run that cannot be set up, or a run whose exit, output or request is not
/// the expected one.
pub fn check(path: &Path, scratch: &Path) -> Result<(), HkExampleError> {
    let shown = path.display().to_string();
    let args = command(&shown, &read(&shown, path)?)?;
    let mut expected_path = path.as_os_str().to_owned();
    expected_path.push(".expected");
    let expected_path = Path::new(&expected_path);
    let expected = read(&shown, expected_path)?;
    let path = shown.clone();
    let gateway = Gateway::start().map_err(|source| HkExampleError::Gateway { path, source })?;
    let uid = prepare(scratch, &gateway.ca_pem).map_err(|source| HkExampleError::Scratch {
        path: shown.clone(),
        scratch: scratch.display().to_string(),
        source,
    })?;
    let mut all = vec![
        "--endpoint".to_owned(),
        format!("https://127.0.0.1:{}", gateway.port),
        "--ca-file".to_owned(),
        scratch.join("ca.pem").display().to_string(),
        "--token-file".to_owned(),
        scratch.join("token").display().to_string(),
    ];
    all.extend(args);
    let ran = hk(&all, &scratch.join("home"), uid);
    let answered = format!("{ANSWER}\n");
    if (ran.code, ran.stderr.as_str(), ran.stdout.as_str()) != (0, "", answered.as_str()) {
        return Err(HkExampleError::Run {
            path: shown,
            code: ran.code,
            stdout: ran.stdout,
            stderr: ran.stderr,
        });
    }
    let sent: String = gateway
        .seen()
        .iter()
        .map(|s| {
            format!(
                "{} {}\n{}\n",
                s.method,
                s.target,
                String::from_utf8_lossy(&s.body)
            )
        })
        .collect();
    if sent != expected {
        return Err(HkExampleError::Request {
            path: shown,
            expected_file: expected_path.display().to_string(),
            sent,
            expected,
        });
    }
    Ok(())
}
