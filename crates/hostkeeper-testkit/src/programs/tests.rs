use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use super::{ProgramError, program};
use crate::Scratch;

/// A scratch directory of the test. A unit test has no `CARGO_TARGET_TMPDIR`: its binary is in
/// `<target>/<profile>/deps`, so the scratch is under `<target>/tmp`.
fn scratch(name: &str) -> Scratch {
    let exe = std::env::current_exe().expect("the test binary");
    let target = exe.ancestors().nth(3).expect("the target directory");
    Scratch::under(&target.join("tmp"), name).expect("a scratch directory")
}

/// Writes an executable file at `dir/name` and answers its path.
fn executable(dir: &Path, name: &str) -> PathBuf {
    let path = dir.join(name);
    fs::write(&path, "#!/bin/sh\n").expect("a program");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("its mode");
    path
}

/// The text of `path`, as a `&str` for the roles table.
fn text(path: &Path) -> String {
    path.display().to_string()
}

/// Proves: with no programs file, each role is the default the suite names (the program cargo
/// built), checked to be there.
///
/// Catches: a resolver that needs a file to run at all, so the suite fails in CI where no file
/// is written.
#[test]
fn the_default_is_taken_when_there_is_no_file() {
    let dir = scratch("default");
    let built = text(&executable(dir.path(), "coordinator-built"));
    let roles = [("coordinator", built.as_str())];
    let file = dir.path().join("programs.toml");

    assert_eq!(
        program(&file, &roles, "coordinator"),
        Ok(PathBuf::from(&built))
    );
}

/// Proves: a programs file that names another path for a role is what the suite starts, and a
/// role it does not name keeps its default.
///
/// Catches: a file that is read and ignored, so the suite always judges the Rust build.
#[test]
fn a_file_names_another_path_for_a_role() {
    let dir = scratch("override");
    let built = text(&executable(dir.path(), "coordinator-built"));
    let daemon = text(&executable(dir.path(), "daemon-built"));
    let other = executable(dir.path(), "coordinator-other");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("coordinator = \"{}\"\n", other.display())).expect("the file");
    let roles = [("coordinator", built.as_str()), ("daemon", daemon.as_str())];

    assert_eq!(program(&file, &roles, "coordinator"), Ok(other));
    assert_eq!(program(&file, &roles, "daemon"), Ok(PathBuf::from(&daemon)));
}

/// Proves: a relative path in the file is read beside the file, not beside the test's working
/// directory.
///
/// Catches: a path resolved against wherever the test runner happens to run.
#[test]
fn a_relative_path_in_the_file_is_read_beside_the_file() {
    let dir = scratch("relative");
    let built = text(&executable(dir.path(), "built"));
    fs::create_dir(dir.path().join("mojo")).expect("a directory");
    let other = executable(&dir.path().join("mojo"), "coordinator");
    let file = dir.path().join("programs.toml");
    fs::write(&file, "coordinator = \"mojo/coordinator\"\n").expect("the file");

    assert_eq!(
        program(&file, &[("coordinator", built.as_str())], "coordinator"),
        Ok(other)
    );
}

/// Proves: a path in the file where there is no program is refused, naming the role and the
/// path, with the words of the system's error.
///
/// Catches: a suite that starts nothing, or the wrong program, and fails later with a refused
/// connection that says nothing of the path.
#[test]
fn a_missing_program_is_refused_by_name() {
    let dir = scratch("missing");
    let built = text(&executable(dir.path(), "built"));
    let missing = dir.path().join("no-such-coordinator");
    let file = dir.path().join("programs.toml");
    fs::write(&file, format!("coordinator = \"{}\"\n", missing.display())).expect("the file");

    let refused = program(&file, &[("coordinator", built.as_str())], "coordinator")
        .expect_err("a missing program");
    assert_eq!(
        refused.to_string(),
        format!(
            "the program under test `coordinator` is not at {}: No such file or directory \
             (os error 2)",
            missing.display()
        )
    );
}

/// Proves: a default that is not there (a build that did not make the program) is refused by
/// name too.
///
/// Catches: a default path trusted without a look, which fails as a spawn error far from the
/// cause.
#[test]
fn a_missing_default_is_refused_by_name() {
    let dir = scratch("missing-default");
    let missing = text(&dir.path().join("not-built"));
    let file = dir.path().join("programs.toml");

    assert_eq!(
        program(&file, &[("daemon", missing.as_str())], "daemon")
            .expect_err("a missing default")
            .to_string(),
        format!(
            "the program under test `daemon` is not at {missing}: No such file or directory \
             (os error 2)"
        )
    );
}

/// Proves: a file that is not executable is refused by name.
///
/// Catches: a program copied without its mode, which fails with a permission error at spawn.
#[test]
fn a_program_that_is_not_executable_is_refused_by_name() {
    let dir = scratch("not-executable");
    let plain = dir.path().join("coordinator");
    fs::write(&plain, "not a program").expect("a file");
    fs::set_permissions(&plain, fs::Permissions::from_mode(0o644)).expect("its mode");
    let plain = text(&plain);

    assert_eq!(
        program(
            &dir.path().join("programs.toml"),
            &[("coordinator", plain.as_str())],
            "coordinator"
        ),
        Err(ProgramError::NotExecutable {
            role: "coordinator".to_owned(),
            path: PathBuf::from(&plain),
        })
    );
    assert_eq!(
        ProgramError::NotExecutable {
            role: "coordinator".to_owned(),
            path: PathBuf::from(&plain),
        }
        .to_string(),
        format!("the program under test `coordinator` at {plain} is not executable")
    );
}

/// Proves: a directory is refused as a program, by name.
///
/// Catches: a path to the build's output directory instead of the program in it.
#[test]
fn a_directory_is_refused_as_a_program() {
    let dir = scratch("directory");
    let path = text(dir.path());

    let refused = program(
        &dir.path().join("programs.toml"),
        &[("daemon", path.as_str())],
        "daemon",
    )
    .expect_err("a directory");
    assert_eq!(
        refused.to_string(),
        format!("the program under test `daemon` at {path} is not a file")
    );
}

/// Proves: a file that names a role the suite does not have is refused, naming the file, the
/// role and the roles the suite has.
///
/// Catches: a misspelt role (`cordinator`) that is ignored, so the suite judges the Rust build
/// while its caller thinks it judges another.
#[test]
fn a_role_the_suite_does_not_have_is_refused_by_name() {
    let dir = scratch("unknown-role");
    let built = text(&executable(dir.path(), "built"));
    let file = dir.path().join("programs.toml");
    fs::write(&file, "cordinator = \"/bin/true\"\n").expect("the file");

    let refused = program(
        &file,
        &[("coordinator", built.as_str()), ("daemon", built.as_str())],
        "coordinator",
    )
    .expect_err("an unknown role");
    assert_eq!(
        refused.to_string(),
        format!(
            "{} names `cordinator`, which is no program under test of this suite (its \
             programs: coordinator, daemon)",
            file.display()
        )
    );
}

/// Proves: asking for a role the suite's table does not have is refused, naming the roles it
/// has.
///
/// Catches: a suite that asks for one role by a name its table spells another way and gets
/// no program.
#[test]
fn asking_for_a_role_the_table_does_not_have_is_refused_by_name() {
    let dir = scratch("not-a-role");
    let built = text(&executable(dir.path(), "built"));

    assert_eq!(
        program(
            &dir.path().join("programs.toml"),
            &[("coordinator", built.as_str())],
            "daemon"
        )
        .expect_err("not a role")
        .to_string(),
        "`daemon` is no program under test of this suite (its programs: coordinator)"
    );
}

/// Proves: a file that is not TOML is refused, naming the file.
///
/// Catches: a broken file read as empty, so every role silently keeps its default.
#[test]
fn a_file_that_is_not_toml_is_refused_naming_the_file() {
    let dir = scratch("not-toml");
    let built = text(&executable(dir.path(), "built"));
    let file = dir.path().join("programs.toml");
    fs::write(&file, "coordinator = \n").expect("the file");

    let refused = program(&file, &[("coordinator", built.as_str())], "coordinator")
        .expect_err("not TOML")
        .to_string();
    let head = format!("{} is not a table of programs: ", file.display());
    assert!(refused.starts_with(&head), "{refused}");
}

/// Proves: a role whose value is not a string is refused, naming the file and the role.
///
/// Catches: a value such as `coordinator = 1` read as no override.
#[test]
fn a_value_that_is_not_a_string_is_refused_naming_the_role() {
    let dir = scratch("not-a-string");
    let built = text(&executable(dir.path(), "built"));
    let file = dir.path().join("programs.toml");
    fs::write(&file, "coordinator = 1\n").expect("the file");

    assert_eq!(
        program(&file, &[("coordinator", built.as_str())], "coordinator")
            .expect_err("not a string")
            .to_string(),
        format!("{}: `coordinator` is not a path (a string)", file.display())
    );
}

/// Proves: a programs file that is there but cannot be read is refused, naming it.
///
/// Catches: an unreadable file taken for an absent one, so the defaults run instead of the
/// programs it names.
#[test]
fn a_file_that_cannot_be_read_is_refused_naming_it() {
    let dir = scratch("unreadable");
    let built = text(&executable(dir.path(), "built"));
    let file = dir.path().join("programs.toml");
    fs::create_dir(&file).expect("a directory where the file is");

    assert_eq!(
        program(&file, &[("coordinator", built.as_str())], "coordinator")
            .expect_err("unreadable")
            .to_string(),
        format!(
            "cannot read {}: Is a directory (os error 21)",
            file.display()
        )
    );
}
