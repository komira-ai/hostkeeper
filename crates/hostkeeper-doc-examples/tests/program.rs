//! The program `hostkeeper-doc-examples` as the docs site's build runs it: the committed example
//! files are accepted, exit 0 and nothing on stderr; no file at all is usage, exit 2. The program
//! reads no setting from the environment (an `hk` example's run takes only the system's temporary
//! directory), so each run keeps the test's environment (and with it the profile file a coverage
//! run names, which counts the lines of `main.rs`).

use std::path::Path;
use std::process::Command;

#[test]
fn committed_examples_exit_0() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/examples");
    let out = Command::new(env!("CARGO_BIN_EXE_hostkeeper-doc-examples"))
        .args(
            [
                "hostkeeper.toml",
                "host-prerequisites.toml",
                "operator-keys.toml",
            ]
            .map(|n| root.join(n)),
        )
        .output()
        .expect("the program runs");
    assert_eq!(
        out.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stderr), "");
}

#[test]
fn no_file_is_usage_exit_2() {
    let out = Command::new(env!("CARGO_BIN_EXE_hostkeeper-doc-examples"))
        .output()
        .expect("the program runs");
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "usage: hostkeeper-doc-examples FILE...\n"
    );
}
