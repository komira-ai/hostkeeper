//! The command tables of the Mojo `hk` (src/hostkeeper_hk, docs/design/mojo-hostkeeper.md, step
//! H28): the committed Mojo modules are what `hostkeeper_proto::ctl_mojo` writes for the real
//! table and for the fixture's, so the Mojo program has the commands, flags and help texts of
//! this one. On a difference the current text is written to the target directory's `tmp`, as the
//! golden files are, and its path said, so it can be copied over.

use std::path::{Path, PathBuf};

use hostkeeper_proto::ctl::{COMMANDS, Command};
use hostkeeper_proto::ctl_mojo::mojo_files;

/// The directory of the Mojo package's modules.
fn package_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../src/hostkeeper_hk/hostkeeper_hk")
}

/// The files of the module `module` that are committed: `<module>.mojo` and its numbered parts.
fn committed(module: &str) -> Vec<String> {
    let prefix = format!("{module}_");
    let mut names: Vec<String> = std::fs::read_dir(package_dir())
        .map(|dir| {
            dir.filter_map(Result::ok)
                .filter_map(|entry| entry.file_name().into_string().ok())
                .filter(|name| {
                    name == &format!("{module}.mojo")
                        || name
                            .strip_prefix(&prefix)
                            .and_then(|rest| rest.strip_suffix(".mojo"))
                            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
                })
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
}

/// The names of the stale files of the module: each written file that differs from the committed
/// one (its current text is written to the scratch directory), and each committed part no longer
/// written.
fn stale(table: &[Command], module: &str) -> Vec<String> {
    let files = mojo_files(table, module, module).expect("the table is written as Mojo");
    let mut stale = Vec::new();
    for file in &files {
        let written = std::fs::read_to_string(package_dir().join(&file.name)).unwrap_or_default();
        if written != file.text {
            let out = Path::new(env!("CARGO_TARGET_TMPDIR")).join(&file.name);
            std::fs::write(&out, &file.text).expect("write the current text");
            stale.push(format!("{}: {}", file.name, out.display()));
        }
    }
    let mut wanted: Vec<String> = files.into_iter().map(|f| f.name).collect();
    wanted.sort();
    for name in committed(module) {
        if !wanted.contains(&name) {
            stale.push(format!("{name}: no longer written; remove it"));
        }
    }
    stale
}

/// Proves: the Mojo modules `commands` (the real table) and `fixture_commands` (the table of
/// tests/fixtures) are exactly what the generator writes for this crate's two tables, with no
/// part left over. Catches an RPC, a flag or a doc of the protos that reaches this `hk` and not
/// the Mojo one, and a committed file edited by hand.
#[test]
fn the_mojo_command_tables_are_the_rust_tables() {
    let mut all = stale(COMMANDS, "commands");
    all.extend(stale(crate::rig::fixture::COMMANDS, "fixture_commands"));
    assert!(all.is_empty(), "stale Mojo command tables: {all:#?}");
}
