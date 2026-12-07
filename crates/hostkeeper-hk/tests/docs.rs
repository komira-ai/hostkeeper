//! The Markdown reference of `hk`, as `hostkeeper_hk::markdown` writes it from the command table.
//! It is a build output: the test writes it to `cli.md` in the target directory's `tmp`, and
//! compares it to no checked-in file.

use std::path::Path;

use hostkeeper_hk::markdown;
use hostkeeper_proto::ctl::COMMANDS;

/// The fixture's command table, which `build.rs` generated from tests/fixtures.
#[expect(
    dead_code,
    reason = "the generated file also holds the local-service and reserved-flag lists"
)]
mod fixture {
    use hostkeeper_proto::ctl::{Command, EnumValue, Field, FieldKind, Input, Label};

    include!(concat!(env!("OUT_DIR"), "/fixture_commands.rs"));
}

/// Proves: the reference names every command `hk` serves and none of the host API, says the exit
/// codes and the default of `--timeout-secs`, and follows the protos: the fixture's table, with a
/// method and a secret field of its own, makes another text that has them. Its text is written to
/// the target directory, never to `docs/`.
#[test]
fn the_cli_reference_follows_the_command_table() {
    let current = markdown(COMMANDS);
    let out = Path::new(env!("CARGO_TARGET_TMPDIR")).join("cli.md");
    std::fs::write(&out, &current).expect("write the reference");
    assert!(current.starts_with(
        "# hk\n\n<!-- Generated from the protos by `hostkeeper_hk::markdown`; never checked in. -->\n"
    ));
    for command in COMMANDS.iter().filter(|c| hostkeeper_hk::is_served(c)) {
        assert!(current.contains(&format!(
            "#### `hk {} {}`",
            command.service_command, command.method_command
        )));
    }
    assert!(!current.contains("hk coordinator heartbeat"));
    assert!(current.contains(
        "| 3 | the coordinator refused the caller: UNAUTHENTICATED or PERMISSION_DENIED | PERMISSION_DENIED, UNAUTHENTICATED |"
    ));
    assert!(current.contains("| `--timeout-secs` | SECONDS | 30 |"));
    // A proto change is a reference change.
    let fixture = markdown(fixture::COMMANDS);
    assert_ne!(fixture, current);
    assert!(fixture.contains("#### `hk widgets brand-new-method`"));
    assert!(fixture.contains("| `--password-file` | PATH | Read the secret `password` from this file; one trailing newline is dropped. The password. |"));
    assert!(fixture.contains("| `--password-stdin` |  | Read the secret `password` from stdin. |"));
    assert!(fixture.contains("Through `--request` only: `recovery_codes` (repeated string)."));
    assert!(!fixture.contains("beats"));
}
