//! The coordinator under test is a program taken by path: a process of its own, started from the
//! path its role resolves to, answering over loopback, and refused by name when that path holds
//! no program.

use std::fs;
use std::path::Path;

use hostkeeper_testkit::Scratch;

use crate::programs;
use crate::support::{Coordinator, Group, Spec};

/// Proves: the coordinator the scenarios call is the program at the path of the role
/// `coordinator`, running as a process other than the test's, and it answers the operator's call
/// over its loopback listener: the group the operator puts is listed.
///
/// Catches: a harness that runs the coordinator inside the test binary again, so the suite cannot
/// judge another build of it, or one that starts a program other than the one its path names.
#[tokio::test]
async fn the_coordinator_under_test_is_a_process_of_its_own_from_its_path() {
    let coordinator = Coordinator::start("by-path-coordinator", Spec::default()).await;
    assert_eq!(coordinator.program(), programs::under_test("coordinator"));
    assert_ne!(coordinator.pid(), std::process::id());
    coordinator.put_group(Group::new("by-path", &[])).await;
    assert!(
        coordinator
            .operator()
            .group_generation("by-path")
            .await
            .is_some(),
        "the group the operator put is listed"
    );
}

/// Proves: a programs file that names a path with no program there for the role `coordinator`
/// is refused before anything starts, naming the role and the path.
///
/// Catches: a suite that falls back to the Rust build when the named build is missing, so it
/// passes while judging the wrong program.
#[test]
fn a_coordinator_program_that_is_missing_is_refused_by_name() {
    let dir = Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), "by-path-missing")
        .expect("a scratch directory");
    let missing = dir.path().join("hostkeeper-coordinator");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("coordinator = \"{}\"\n", missing.display())).expect("the file");

    assert_eq!(
        programs::by_file(&file, "coordinator")
            .expect_err("no program there")
            .to_string(),
        format!(
            "the program under test `coordinator` is not at {}: No such file or directory (os \
             error 2)",
            missing.display()
        )
    );
}
