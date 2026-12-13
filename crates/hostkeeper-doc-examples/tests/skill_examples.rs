//! The `hk` examples of the skill (`src/hk_example.rs`): the committed ones run against the fake
//! gateway and send what their expected files say, and each way an example is wrong is refused
//! by name: a flag `hk` does not know, a request other than the expected one, a file that is not
//! one command, an expected file that is not there.
//!
//! Each example and expected file of a refusal is written by the test, by hand.

use std::io::{Read as _, Write as _};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use hostkeeper_doc_examples::gateway::{Gateway, Seen};
use hostkeeper_doc_examples::hk_example::{HkExampleError, check};
use hostkeeper_doc_examples::{Example, ExampleError, run};
use hostkeeper_testkit::Scratch;

/// The committed examples, `docs/examples/` of the repository.
fn committed(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../docs/examples")
        .join(name)
}

/// A new, empty directory of this test's own, removed when it is dropped.
fn scratch(name: &str) -> Scratch {
    Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch directory")
}

/// The example `text` as `name.hk` in `dir`, with `expected` as its expected file when given.
fn example(dir: &Scratch, name: &str, text: &str, expected: Option<&str>) -> PathBuf {
    let path = dir.path().join(format!("{name}.hk"));
    std::fs::write(&path, text).expect("the example");
    if let Some(expected) = expected {
        std::fs::write(dir.path().join(format!("{name}.hk.expected")), expected)
            .expect("the expected file");
    }
    path
}

/// The run's own directory under `dir`.
fn run_dir(dir: &Scratch) -> PathBuf {
    dir.path().join("run")
}

/// Catches: an example the skill links whose command `hk` refuses or sends otherwise than its
/// expected file says, and an example file the checker does not run.
#[test]
fn skill_example_runs() {
    let dir = scratch("skill-example-runs");
    for name in ["releases-converge.hk", "host-groups-move.hk"] {
        let path = committed(name);
        assert_eq!(
            Example::of(&path),
            Some(Example::HkCommand),
            "{name} is an hk example"
        );
        check(&path, &run_dir(&dir)).unwrap_or_else(|e| panic!("{name}: {e}"));
    }
    let mut err = Vec::new();
    let files = [
        committed("releases-converge.hk"),
        committed("host-groups-move.hk"),
    ];
    assert_eq!(run(&files, &run_dir(&dir), &mut err), 0);
    assert_eq!(String::from_utf8_lossy(&err), "");
}

/// Catches: an example whose flag is misspelt passing, as it would if the check compared only
/// the expected file or ignored the exit code. `hk` refuses the flag with exit 2 and sends
/// nothing.
#[test]
fn skill_example_wrong_flag_fails() {
    let dir = scratch("skill-example-wrong-flag");
    let path = example(
        &dir,
        "wrong-flag",
        "# The flag misspelt.\nhk releases converge --servcie hello\n",
        Some("POST /hostkeeper.operator.v1.Releases/Converge\n{\"service\":\"hello\"}\n"),
    );
    let refused = check(&path, &run_dir(&dir)).expect_err("a flag hk does not know");
    let HkExampleError::Run {
        code,
        stdout,
        stderr,
        ..
    } = &refused
    else {
        panic!("{refused:?}");
    };
    assert_eq!(*code, 2);
    assert_eq!(stdout, "");
    assert!(stderr.starts_with("hk: "), "{stderr}");
    assert!(stderr.contains("--servcie"), "{stderr}");
    assert!(
        refused.to_string().starts_with(&format!(
            "{}: hk exited 2, expected 0 with {{}} on stdout and nothing on stderr; stdout: \"\"; stderr: ",
            path.display()
        )),
        "{refused}"
    );
    // Through the program, the line names the example.
    let mut err = Vec::new();
    assert_eq!(
        run(std::slice::from_ref(&path), &run_dir(&dir), &mut err),
        1
    );
    let line = String::from_utf8_lossy(&err).into_owned();
    assert!(
        line.starts_with(&format!(
            "hostkeeper-doc-examples: {}: hk exited 2",
            path.display()
        )),
        "{line}"
    );
}

/// Catches: an expected file that says another request than the one `hk` sends (another field,
/// another order, another method) accepted.
#[test]
fn a_request_other_than_the_expected_one_is_refused() {
    let dir = scratch("skill-example-other-request");
    let expected = "POST /hostkeeper.operator.v1.Releases/Converge\n{\"service\":\"world\"}\n";
    let path = example(
        &dir,
        "other",
        "hk releases converge --service hello\n",
        Some(expected),
    );
    let refused = check(&path, &run_dir(&dir)).expect_err("another body");
    assert_eq!(
        refused.to_string(),
        format!(
            "{}: hk sent \"POST /hostkeeper.operator.v1.Releases/Converge\\n{{\\\"service\\\":\\\"hello\\\"}}\\n\"; \
             {}.expected holds \"POST /hostkeeper.operator.v1.Releases/Converge\\n{{\\\"service\\\":\\\"world\\\"}}\\n\"",
            path.display(),
            path.display()
        )
    );
}

/// Catches: an argument with spaces split into words, or a body that spans more than one read
/// of the gateway cut short.
#[test]
fn a_quoted_argument_is_one_word_and_a_long_body_arrives_whole() {
    let dir = scratch("skill-example-quoted");
    let reason = "a reason of many words ".repeat(400);
    let reason = reason.trim_end();
    let path = example(
        &dir,
        "quoted",
        &format!(
            "hk  host-groups  move --node-id web-04   --host-group \"\" --reason \"{reason}\"\n"
        ),
        Some(&format!(
            "POST /hostkeeper.operator.v1.HostGroups/Move\n{{\"nodeId\":\"web-04\",\"hostGroup\":\"\",\"reason\":\"{reason}\"}}\n"
        )),
    );
    check(&path, &run_dir(&dir)).expect("one word each, the body whole");
}

/// Catches: a file that is not one `hk` command run as if it were, or the line of the refusal
/// misnamed.
#[test]
fn an_example_that_is_not_one_hk_command_is_refused_at_its_line() {
    let dir = scratch("skill-example-shape");
    let cases = [
        (
            "comments",
            "# only\n\n   \n",
            "no command: every line is a comment or blank",
        ),
        (
            "two",
            "# two\nhk hosts list\nhk hosts list\n",
            "3: a second command; an example is one command",
        ),
        (
            "other",
            "\ncurl https://x\n",
            "2: the command does not start with `hk `",
        ),
        ("bare", "hk\n", "1: the command does not start with `hk `"),
        (
            "open",
            "hk host-groups move --reason \"open\n",
            "1: a quote that does not close an argument",
        ),
        (
            "inside",
            "hk host-groups move --reason=\"x\"\n",
            "1: a quote that does not close an argument",
        ),
        (
            "after",
            "hk host-groups move --reason \"x\"y\n",
            "1: a quote that does not close an argument",
        ),
    ];
    for (name, text, why) in cases {
        let path = example(&dir, name, text, Some("POST /x\n{}\n"));
        let refused = check(&path, &run_dir(&dir)).expect_err(name);
        let separator = if why.starts_with(char::is_numeric) {
            ":"
        } else {
            ": "
        };
        assert_eq!(
            refused.to_string(),
            format!("{}{separator}{why}", path.display()),
            "{name}"
        );
    }
}

/// Catches: an example with no expected file, or no example at all, passing or ending the run
/// unsaid.
#[test]
fn a_file_that_cannot_be_read_is_refused_by_name() {
    let dir = scratch("skill-example-unread");
    let path = example(&dir, "lone", "hk hosts list\n", None);
    let refused = check(&path, &run_dir(&dir)).expect_err("no expected file");
    assert!(
        refused.to_string().starts_with(&format!(
            "{}: cannot read {}.expected: ",
            path.display(),
            path.display()
        )),
        "{refused}"
    );
    let gone = dir.path().join("gone.hk");
    let refused = check(&gone, &run_dir(&dir)).expect_err("no example");
    assert!(
        matches!(refused, HkExampleError::Read { .. }),
        "{refused:?}"
    );
    // Through the crate's check, the refusal is the example's own.
    let refused = hostkeeper_doc_examples::check(&gone, &run_dir(&dir)).expect_err("no example");
    assert!(matches!(
        refused,
        ExampleError::Hk(HkExampleError::Read { .. })
    ));
}

/// Catches: a run whose files cannot be written (the scratch directory is a file) going on
/// without its CA and token.
#[test]
fn a_scratch_that_cannot_be_written_is_refused() {
    let dir = scratch("skill-example-scratch");
    let path = example(
        &dir,
        "s",
        "hk hosts list\n",
        Some("POST /hostkeeper.operator.v1.Hosts/List\n{}\n"),
    );
    let file = dir.path().join("a-file");
    std::fs::write(&file, "").expect("a file");
    let refused = check(&path, &file).expect_err("a file for a directory");
    assert!(
        refused.to_string().starts_with(&format!(
            "{}: cannot write the run's files under {}: ",
            path.display(),
            file.display()
        )),
        "{refused}"
    );
}

/// Catches: a fake gateway that stops answering after a connection that sent no request, or that
/// records a request it never had.
#[test]
fn the_gateway_answers_after_a_connection_that_sent_nothing() {
    let gateway = Gateway::start().expect("the fake gateway");
    let mut idle = TcpStream::connect(("127.0.0.1", gateway.port)).expect("a connection");
    idle.write_all(b"not tls\r\n\r\n").expect("written");
    let mut rest = Vec::new();
    // The server drops it: the read ends.
    let _ = idle.read_to_end(&mut rest);
    drop(idle);
    assert_eq!(gateway.seen(), Vec::<Seen>::new());
    let dir = scratch("skill-example-after-idle");
    let path = example(
        &dir,
        "after",
        "hk hosts list\n",
        Some("POST /hostkeeper.operator.v1.Hosts/List\n{}\n"),
    );
    check(&path, &run_dir(&dir)).expect("answered");
}

/// Catches: the program not running the examples it is given, or not saying so by its exit
/// status, as the docs build runs it (its temporary directory its own), or leaving its files.
#[test]
fn the_program_runs_the_examples_it_is_given() {
    let dir = scratch("skill-example-program");
    let run = |files: &[PathBuf]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_hostkeeper-doc-examples"));
        command
            .args(files)
            .env_clear()
            .env("TMPDIR", dir.path())
            .stdin(Stdio::null());
        #[expect(
            clippy::disallowed_methods,
            reason = "the coverage tool's own variable, passed on to the instrumented binary; no setting"
        )]
        let profile = std::env::var_os("LLVM_PROFILE_FILE");
        command.envs(profile.map(|p| ("LLVM_PROFILE_FILE", p)));
        command.output().expect("run hostkeeper-doc-examples")
    };
    let out = run(&[committed("releases-converge.hk")]);
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stderr), "");
    // The run's own directory under TMPDIR is gone once it ended.
    let left: Vec<_> = std::fs::read_dir(dir.path())
        .expect("the directory")
        .map(|e| e.expect("an entry").file_name())
        .collect();
    assert_eq!(left, Vec::<std::ffi::OsString>::new());
    let out = run(&[]);
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "usage: hostkeeper-doc-examples FILE...\n"
    );
}
