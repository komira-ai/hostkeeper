//! Generated code is not committed: the Mojo libraries generated from `.proto` files
//! (`src/hostkeeper_proto`, `src/hostkeeper_enrollment_store`) are written by their generator in
//! the build, and the library is built from that output. komira's Mojo rules build a library of
//! another cell from a directory `generated/<name>/` of its package whenever that directory holds
//! a file, so a file committed there again would switch the library back to committed sources
//! that nothing keeps equal to the generator. No tracked file is under a directory named
//! `generated`, at any depth.

use crate::{repo_root, tracked_files};

/// The directory komira's Mojo rules build a generated library from when it is committed.
const GENERATED: &str = "generated";

/// The paths of `paths` (as `git ls-files` spells them, `/`-separated from the repository root)
/// that lie under a directory named exactly [`GENERATED`], in the order given. A file of that
/// name, or a directory whose name only contains it, is not such a directory.
fn under_generated(paths: &[String]) -> Vec<&str> {
    paths
        .iter()
        .map(String::as_str)
        .filter(|path| {
            path.rsplit_once('/')
                .is_some_and(|(dirs, _)| dirs.split('/').any(|dir| dir == GENERATED))
        })
        .collect()
}

/// Catches generator output committed again: a tracked file under a `generated/` directory
/// anywhere in the repository (such as `src/hostkeeper_proto/generated/hostkeeper_proto/`),
/// which the failure lists path by path.
#[test]
fn no_tracked_file_is_under_a_generated_directory() {
    let paths = tracked_files(&repo_root());
    assert!(
        paths.iter().any(|p| p == "src/hostkeeper_proto/BUCK"),
        "git ls-files did not list src/hostkeeper_proto/BUCK"
    );
    let found = under_generated(&paths);
    assert!(
        found.is_empty(),
        "generated code is a build output and is not committed; these tracked files are under a \
         `{GENERATED}/` directory:\n{}",
        found.join("\n")
    );
}

/// Catches a check that sees only one depth or one library, or that refuses names which are not
/// the directory: a file under `generated/` at the root, under a package, deeper in a part
/// directory, or alone in it (a placeholder that keeps the directory) is found; a file named
/// `generated`, a name holding the word (`generated.md`, `generated_sources/`, `regenerated/`)
/// and another spelling of it (`Generated/`) are not.
#[test]
fn a_file_under_a_generated_directory_at_any_depth_is_found_and_nothing_else() {
    let paths = [
        "generated/top.mojo",
        "src/hostkeeper_proto/generated/hostkeeper_proto/agent.mojo",
        "src/hostkeeper_enrollment_store/generated/hostkeeper_enrollment_store/_parts/store_p01.mojo",
        "src/hostkeeper_x/generated/.keep",
        "src/hostkeeper_x/generated",
        "docs/generated.md",
        "crates/x/src/generated.rs",
        "src/generated_sources/a.mojo",
        "src/regenerated/a.mojo",
        "src/Generated/a.mojo",
        "README.md",
    ]
    .map(str::to_owned);
    assert_eq!(
        under_generated(&paths),
        [
            "generated/top.mojo",
            "src/hostkeeper_proto/generated/hostkeeper_proto/agent.mojo",
            "src/hostkeeper_enrollment_store/generated/hostkeeper_enrollment_store/_parts/store_p01.mojo",
            "src/hostkeeper_x/generated/.keep",
        ]
    );
    assert_eq!(under_generated(&[]), Vec::<&str>::new());
}
