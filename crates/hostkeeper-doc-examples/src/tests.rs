//! The reader of each example file by its name, the committed examples accepted, a refusal of each
//! reader naming the file, and the program's exit statuses and lines.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};

use hostkeeper_testkit::Scratch;

use super::{Example, ExampleError, check, run};

/// The scratch directory given to a check of a file that is not an `hk` example, which never
/// touches it.
const NO_SCRATCH: &str = "no-scratch";

/// The committed examples, `docs/examples/` of the repository.
fn committed() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/examples")
}

/// A scratch directory of this test, beside the test binary.
fn scratch(name: &str) -> Scratch {
    let base = std::env::current_exe()
        .expect("the test binary")
        .parent()
        .expect("its directory")
        .join("hostkeeper-doc-examples-unit");
    Scratch::under(&base, name).expect("a scratch directory")
}

/// `text` written as `name` in `dir`.
fn write(dir: &Scratch, name: &str, text: &str) -> PathBuf {
    let path = dir.path().join(name);
    std::fs::write(&path, text).expect("write the file");
    path
}

#[test]
fn each_name_has_its_reader_and_no_other_name_has_one() {
    assert_eq!(
        Example::of(Path::new("a/hostkeeper.toml")),
        Some(Example::DaemonConfig)
    );
    assert_eq!(
        Example::of(Path::new("operator-keys.toml")),
        Some(Example::OperatorKeys)
    );
    assert_eq!(
        Example::of(Path::new("/x/host-prerequisites.toml")),
        Some(Example::HostPrerequisites)
    );
    assert_eq!(
        Example::of(Path::new("docs/examples/releases-converge.hk")),
        Some(Example::HkCommand)
    );
    assert_eq!(Example::of(Path::new("a/.hk")), None);
    assert_eq!(Example::of(Path::new("a/x.hk.expected")), None);
    assert_eq!(Example::of(Path::new("a/serve.toml")), None);
    assert_eq!(Example::of(Path::new("a/hostkeeper.toml/..")), None);
    assert_eq!(Example::of(Path::new("/")), None);
    assert_eq!(
        Example::of(Path::new(OsStr::from_bytes(b"a/\xff.toml"))),
        None
    );
}

#[test]
fn committed_examples_are_accepted_each_by_its_reader() {
    let root = committed();
    for (name, example) in [
        ("hostkeeper.toml", Example::DaemonConfig),
        ("host-prerequisites.toml", Example::HostPrerequisites),
        ("operator-keys.toml", Example::OperatorKeys),
    ] {
        assert_eq!(
            check(&root.join(name), Path::new(NO_SCRATCH)).expect(name),
            example
        );
    }
    let mut on_disk: Vec<String> = std::fs::read_dir(&root)
        .expect("docs/examples")
        .map(|entry| {
            entry
                .expect("an entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    on_disk.sort();
    assert_eq!(
        on_disk,
        [
            "host-groups-move.hk",
            "host-groups-move.hk.expected",
            "host-prerequisites.toml",
            "hostkeeper.toml",
            "mcp.json",
            "operator-keys.toml",
            "releases-converge.hk",
            "releases-converge.hk.expected",
        ]
    );
}

#[test]
fn unknown_name_is_refused_with_the_names_there_are() {
    let path = Path::new("docs/examples/serve.toml");
    let refused = check(path, Path::new(NO_SCRATCH)).expect_err("no reader");
    assert!(matches!(refused, ExampleError::UnknownName { .. }));
    assert_eq!(
        refused.to_string(),
        "docs/examples/serve.toml: no reader takes a file of this name; the names are \
         hostkeeper.toml, operator-keys.toml, host-prerequisites.toml and <name>.hk"
    );
}

#[test]
fn daemon_config_the_reader_refuses_names_the_file() {
    let dir = scratch("daemon-refused");
    let path = write(
        &dir,
        "hostkeeper.toml",
        "coordinator = \"https://coordinator.example\"\n",
    );
    let refused =
        check(&path, Path::new(NO_SCRATCH)).expect_err("no ca_sha256 and no trusted_signers");
    assert!(
        matches!(refused, ExampleError::DaemonConfig { .. }),
        "{refused:?}"
    );
    let prefix = format!("{}: the daemon config is refused: ", path.display());
    assert!(refused.to_string().starts_with(&prefix), "{refused}");
}

#[test]
fn daemon_config_that_cannot_be_read_is_a_read_error() {
    let dir = scratch("daemon-unread");
    let path = dir.path().join("hostkeeper.toml");
    std::fs::create_dir(&path).expect("a directory where the file would be");
    let refused = check(&path, Path::new(NO_SCRATCH)).expect_err("a directory");
    assert!(matches!(refused, ExampleError::Read { .. }), "{refused:?}");
    let prefix = format!("{}: cannot read the file: ", path.display());
    assert!(refused.to_string().starts_with(&prefix), "{refused}");
}

#[test]
fn operator_keys_the_reader_refuses_names_the_file_and_the_flag() {
    let dir = scratch("keys-refused");
    let path = write(
        &dir,
        "operator-keys.toml",
        "[host-groups.\"build\"]\nkeys = [\"not a key\"]\n",
    );
    let refused = check(&path, Path::new(NO_SCRATCH)).expect_err("not a key");
    assert!(
        matches!(refused, ExampleError::OperatorKeys { .. }),
        "{refused:?}"
    );
    let prefix = format!("{}: --operator-keys-file: ", path.display());
    assert!(refused.to_string().starts_with(&prefix), "{refused}");
}

#[test]
fn host_prerequisites_the_reader_refuses_names_the_file_and_the_flag() {
    let dir = scratch("prerequisites-refused");
    let path = write(
        &dir,
        "host-prerequisites.toml",
        "[host-groups.\"mac-build\"]\nprerequisites = [\"no-such-tool\"]\n",
    );
    let refused = check(&path, Path::new(NO_SCRATCH)).expect_err("an unknown prerequisite");
    assert!(
        matches!(refused, ExampleError::HostPrerequisites { .. }),
        "{refused:?}"
    );
    let prefix = format!("{}: --host-prerequisites-file: ", path.display());
    assert!(refused.to_string().starts_with(&prefix), "{refused}");
}

#[test]
fn run_with_no_file_is_usage_exit_2() {
    let mut err = Vec::new();
    assert_eq!(run(&[], Path::new(NO_SCRATCH), &mut err), 2);
    assert_eq!(
        String::from_utf8(err).expect("UTF-8"),
        "usage: hostkeeper-doc-examples FILE...\n"
    );
}

#[test]
fn run_of_the_committed_examples_is_exit_0_and_silent() {
    let root = committed();
    let files = [
        "hostkeeper.toml",
        "host-prerequisites.toml",
        "operator-keys.toml",
    ]
    .map(|n| root.join(n));
    let mut err = Vec::new();
    assert_eq!(run(&files, Path::new(NO_SCRATCH), &mut err), 0);
    assert!(err.is_empty());
}

#[test]
fn run_with_a_refused_file_is_exit_1_and_names_only_that_file() {
    let files = [
        committed().join("hostkeeper.toml"),
        PathBuf::from("x/serve.toml"),
    ];
    let mut err = Vec::new();
    assert_eq!(run(&files, Path::new(NO_SCRATCH), &mut err), 1);
    assert_eq!(
        String::from_utf8(err).expect("UTF-8"),
        "hostkeeper-doc-examples: x/serve.toml: no reader takes a file of this name; the names are \
         hostkeeper.toml, operator-keys.toml, host-prerequisites.toml and <name>.hk\n"
    );
}
