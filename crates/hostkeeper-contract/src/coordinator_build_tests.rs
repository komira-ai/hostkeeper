use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::OsStringExt;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use hostkeeper_oidc::Roots;
use hostkeeper_testkit::Scratch;

use super::{ClockError, file_clock, main, no_root, own_roots, read, set, split};

fn words(args: &[&str]) -> Vec<OsString> {
    args.iter().map(OsString::from).collect()
}

/// A scratch directory of the test. A unit test has no `CARGO_TARGET_TMPDIR`: its binary is in
/// `<target>/<profile>/deps`, so the scratch is under `<target>/tmp`.
fn scratch(name: &str) -> Scratch {
    let exe = std::env::current_exe().expect("the test binary");
    let target = exe.ancestors().nth(3).expect("the target directory");
    Scratch::under(&target.join("tmp"), name).expect("a scratch directory")
}

/// Proves: `--clock-file FILE` is taken out of the arguments, wherever it is, and every other
/// argument is kept in its order for the coordinator's own parser.
///
/// Catches: a split that drops or reorders the coordinator's flags, or leaves the clock flag for
/// its parser, which refuses it.
#[test]
fn the_clock_file_is_split_out_of_the_arguments() {
    assert_eq!(
        split(words(&[
            "bin",
            "serve",
            "--clock-file",
            "c",
            "--state-file",
            "s"
        ])),
        Ok((
            PathBuf::from("c"),
            words(&["bin", "serve", "--state-file", "s"])
        ))
    );
    assert_eq!(
        split(words(&["bin", "--clock-file=c", "serve"])),
        Ok((PathBuf::from("c"), words(&["bin", "serve"])))
    );
}

/// Proves: only the first clock flag is the clock's; a second one is left for the coordinator's
/// parser, which refuses it as a flag it does not know.
///
/// Catches: a second clock file that silently wins over the first.
#[test]
fn a_second_clock_flag_is_left_to_the_coordinator() {
    assert_eq!(
        split(words(&["bin", "--clock-file", "a", "--clock-file", "b"])),
        Ok((PathBuf::from("a"), words(&["bin", "--clock-file", "b"])))
    );
}

/// Proves: arguments without the flag, the flag with no file after it, and a word that only
/// starts as the flag (`--clock-filex`) are refused or kept as they are, and an argument that
/// is not UTF-8 is kept for the coordinator's parser.
///
/// Catches: a test build that starts on the coordinator's own clock when the flag is missing,
/// or reads a longer flag as the clock's.
#[test]
fn the_clock_flag_is_required_with_a_file() {
    assert_eq!(split(words(&["bin", "serve"])), Err(ClockError::NoFlag));
    assert_eq!(
        split(words(&["bin", "serve", "--clock-file"])),
        Err(ClockError::NoValue)
    );
    assert_eq!(
        split(words(&["bin", "--clock-filex", "c"])),
        Err(ClockError::NoFlag)
    );
    let odd = OsString::from_vec(vec![0xff, 0xfe]);
    assert_eq!(
        split(vec![odd.clone(), OsString::from("--clock-file=c")]),
        Ok((PathBuf::from("c"), vec![odd]))
    );
    assert_eq!(
        ClockError::NoFlag.to_string(),
        "--clock-file <FILE> is required: the file of the seconds the coordinator's clock reads"
    );
    assert_eq!(ClockError::NoValue.to_string(), "--clock-file takes a file");
}

/// Proves: [`set`] writes the seconds [`read`] reads back, blanks allowed around the number, and
/// leaves no file beside the clock file.
///
/// Catches: a clock file written in place, which a read can see half written.
#[test]
fn a_set_clock_is_read_back() {
    let dir = scratch("clock-set");
    let file = dir.path().join("clock");
    set(&file, 2_000).expect("set");
    assert_eq!(read(&file), Ok(2_000));
    assert_eq!(
        fs::read_dir(dir.path()).expect("the directory").count(),
        1,
        "only the clock file is left"
    );
    fs::write(&file, " 7 \n").expect("a file");
    assert_eq!(read(&file), Ok(7));
}

/// Proves: a clock file that is not there, or holds no number, is refused naming the file and
/// what it holds.
///
/// Catches: a missing or garbled clock read as 0, which puts the coordinator back in its quiet
/// start without a word.
#[test]
fn a_clock_file_that_is_missing_or_no_number_is_refused_by_name() {
    let dir = scratch("clock-refused");
    let file = dir.path().join("clock");
    assert_eq!(
        read(&file).expect_err("missing").to_string(),
        format!(
            "cannot read the clock file {}: No such file or directory (os error 2)",
            file.display()
        )
    );
    fs::write(&file, "soon\n").expect("a file");
    assert_eq!(
        read(&file).expect_err("no number").to_string(),
        format!(
            "the clock file {} holds \"soon\\n\", not a number of seconds",
            file.display()
        )
    );
}

/// Proves: the clock reads the file each time: a new value set between two reads is the next
/// read's, and a file that cannot be read keeps the last value read.
///
/// Catches: a clock read once at the start, so the suite cannot move it, or one that falls to 0
/// while the file is being replaced.
#[test]
fn the_clock_reads_the_file_each_time_and_keeps_the_last_value() {
    let dir = scratch("clock-reads");
    let file = dir.path().join("clock");
    let clock = file_clock(file.clone(), 1_000);
    assert_eq!(
        clock(),
        Duration::from_secs(1_000),
        "no file yet: the first"
    );
    set(&file, 2_000).expect("set");
    assert_eq!(clock(), Duration::from_secs(2_000));
    set(&file, 2_045).expect("set");
    assert_eq!(clock(), Duration::from_secs(2_045));
    fs::remove_file(&file).expect("removed");
    assert_eq!(clock(), Duration::from_secs(2_045), "the last value read");
}

/// Proves: the test build refuses to start without a readable clock file, exit 2, and with one
/// it is the coordinator's binary, which refuses a flag it does not know with exit 2 too.
///
/// Catches: a test build that starts with no clock, or that parses flags of its own beyond the
/// clock's.
#[test]
fn the_test_build_needs_a_clock_file_and_is_the_coordinators_binary() {
    let dir = scratch("clock-main");
    let file = dir.path().join("clock");
    let at = file.display().to_string();
    assert_eq!(
        main(words(&["bin", "serve", "--clock-file", &at])),
        ExitCode::from(2),
        "no clock file"
    );
    assert_eq!(main(words(&["bin", "serve"])), ExitCode::from(2), "no flag");
    set(&file, 1_000).expect("set");
    assert_eq!(
        main(words(&[
            "bin",
            "serve",
            "--clock-file",
            &at,
            "--no-such-flag"
        ])),
        ExitCode::from(2),
        "the coordinator's usage error"
    );
}

/// Proves: the test build trusts one root of its own, a certificate it makes, so the
/// coordinator's start reads no store of the host's; and a root it cannot make is refused in
/// words that say so.
///
/// Catches: a test build that trusts the host's system store, whose coordinator does not start
/// on a host with none.
#[test]
fn the_test_build_trusts_one_root_of_its_own() {
    match own_roots() {
        Ok(Roots::Given(certs)) => assert_eq!(certs.len(), 1),
        other => panic!(
            "not one root of its own: {:?}",
            other.map(|_| "the system store")
        ),
    }
    assert_eq!(
        no_root(rcgen::Error::CouldNotParseCertificate).to_string(),
        format!(
            "cannot make the test build's root certificate: {}",
            rcgen::Error::CouldNotParseCertificate
        )
    );
}
