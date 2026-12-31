//! The programs under test of the privileged tests are taken by path (`shared/programs.rs`): with
//! no programs file each role is the program cargo built, a programs file names another build's,
//! and a path with no program there is refused by name. These need no root and run with the
//! pull-request set; the privileged tests that start the programs run as root in
//! `privileged.yml`, `pr-device.yml` and `release.yml`'s job `macos-device`.

#[path = "shared/programs.rs"]
mod programs;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use hostkeeper_testkit::Scratch;
use programs::{BESIDE_THE_TEST, PROGRAMS_FILE, ROLES, by_file, programs_file};

fn scratch(name: &str) -> Scratch {
    Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), name).expect("a scratch directory")
}

/// Proves: with no programs file, the coordinator, the daemon, hello and `pxe` under test are each
/// the program cargo built for the tests, and each is there to start.
///
/// Catches: a role whose default is not built with the tests, which every privileged test of it
/// would find only as root, after a merge.
#[test]
fn each_program_under_test_is_the_one_cargo_built_when_no_file_names_another() {
    let dir = scratch("programs-default");
    let file = dir.path().join("programs.toml");
    for (role, built) in ROLES {
        assert_eq!(by_file(&file, role), Ok(PathBuf::from(built)), "{role}");
    }
    assert_eq!(
        ROLES.map(|(role, _)| role),
        ["coordinator", "daemon", "hello", "pxe"]
    );
    assert_eq!(
        by_file(&file, "hello"),
        Ok(PathBuf::from(env!("CARGO_BIN_EXE_hello-e2e")))
    );
}

/// Proves: a programs file that names another build of the daemon is what the tests start, and
/// the roles it does not name keep the program cargo built.
///
/// Catches: a programs file that is read and ignored, so the privileged tests judge the Rust
/// build whatever the file says.
#[test]
fn a_programs_file_names_another_build_of_the_daemon() {
    let dir = scratch("programs-other");
    let other = dir.path().join("hostkeeper");
    fs::write(&other, "#!/bin/sh\n").expect("a program");
    fs::set_permissions(&other, fs::Permissions::from_mode(0o755)).expect("its mode");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("daemon = \"{}\"\n", other.display())).expect("the file");

    assert_eq!(by_file(&file, "daemon"), Ok(other));
    assert_eq!(by_file(&file, "coordinator"), Ok(PathBuf::from(ROLES[0].1)));
    assert_eq!(by_file(&file, "hello"), Ok(PathBuf::from(ROLES[2].1)));
}

/// Proves: a programs file that names another build of hello is what the tests install as hello's
/// program, and the daemon keeps the program cargo built.
///
/// Catches: a role `hello` that is not read from the programs file, so a run that judges another
/// build of hello (the Mojo one) would install the Rust test build whatever the file says.
#[test]
fn a_programs_file_names_another_build_of_hello() {
    let dir = scratch("programs-hello");
    let other = dir.path().join("hello");
    fs::write(&other, "#!/bin/sh\n").expect("a program");
    fs::set_permissions(&other, fs::Permissions::from_mode(0o755)).expect("its mode");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("hello = \"{}\"\n", other.display())).expect("the file");

    assert_eq!(by_file(&file, "hello"), Ok(other));
    assert_eq!(by_file(&file, "daemon"), Ok(PathBuf::from(ROLES[1].1)));
}

/// Proves: a programs file that names a path with no program there for the daemon is refused,
/// naming the role and the path.
///
/// Catches: a run that judges a build it cannot find by falling back to the Rust one.
#[test]
fn a_daemon_that_is_missing_is_refused_by_name() {
    let dir = scratch("programs-missing");
    let missing = dir.path().join("hostkeeper");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("daemon = \"{}\"\n", missing.display())).expect("the file");

    assert_eq!(
        by_file(&file, "daemon")
            .expect_err("no program there")
            .to_string(),
        format!(
            "the program under test `daemon` is not at {}: No such file or directory (os error \
             2)",
            missing.display()
        )
    );
}

/// Proves: a programs file beside the test binary is the one its tests read, and with none there
/// (or a directory of that name) the crate's is.
///
/// Catches: the VM test's package, whose programs file sits beside its binary, judged against the
/// paths the build baked in, which are not in the guest; and a test binary on a CI host reading
/// a file that is no programs file.
#[test]
fn a_programs_file_beside_the_test_binary_is_read_in_place_of_the_crates() {
    let dir = scratch("programs-beside");
    let exe = dir.path().join("hello_vm");
    assert_eq!(programs_file(&exe), PathBuf::from(PROGRAMS_FILE));
    fs::create_dir(dir.path().join(BESIDE_THE_TEST)).expect("a directory of that name");
    assert_eq!(programs_file(&exe), PathBuf::from(PROGRAMS_FILE));
    fs::remove_dir(dir.path().join(BESIDE_THE_TEST)).expect("removed");
    fs::write(dir.path().join(BESIDE_THE_TEST), "").expect("the file");
    assert_eq!(programs_file(&exe), dir.path().join(BESIDE_THE_TEST));
    assert_eq!(programs_file(Path::new("/")), PathBuf::from(PROGRAMS_FILE));
}
