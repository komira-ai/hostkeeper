//! `xtask deb-gzip` end to end: the verb is run as a process on a package in a directory and its
//! exit status, its words and the file it wrote are read. How a package is rewritten is tested
//! beside the verb, in the library (`deb_gzip/tests.rs`); this test holds the dispatch of the flags
//! and the exit statuses (1 for a file that is not a package, 2 for a usage error).

#[path = "../src/testdir.rs"]
mod testdir;

use std::io::Read;
use std::path::Path;
use std::process::{Command, Output};

use testdir::TestDir;

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_xtask"))
        .args(args)
        .output()
        .expect("run xtask")
}

/// An `ar` member `name` holding `body`, padded to an even length.
fn member(name: &str, body: &[u8]) -> Vec<u8> {
    let mut out = format!(
        "{name:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n",
        0,
        0,
        0,
        100_644,
        body.len()
    )
    .into_bytes();
    out.extend_from_slice(body);
    if body.len() % 2 == 1 {
        out.push(b'\n');
    }
    out
}

/// Proves: `deb-gzip --deb --out` writes the package with its `data.tar.zst` as a
/// `data.tar.gz` of the same tar and prints one line naming the rename, exit 0; a file that is
/// not a package exits 1 with the reason and the file on standard error; a missing `--out` is a
/// usage error (2).
///
/// Catches: a verb that is not reached by its name and flags, or whose failure exits 0, so the
/// build action that runs it passes with no package.
#[test]
fn deb_gzip_writes_the_gzip_package_and_exits_1_for_a_file_that_is_no_package() {
    let d = TestDir::under(Path::new(env!("CARGO_TARGET_TMPDIR")), "deb-gzip-cli");
    let tar = b"the data tar of a package";
    let zst =
        ruzstd::encoding::compress_to_vec(&tar[..], ruzstd::encoding::CompressionLevel::Fastest);
    let mut deb = b"!<arch>\n".to_vec();
    deb.extend(member("debian-binary", b"2.0\n"));
    deb.extend(member("data.tar.zst", &zst));
    let input = d.join("a.deb");
    std::fs::write(&input, deb).expect("the package");
    let out = d.join("a.gz.deb");
    let args = |deb: &Path| {
        vec![
            "deb-gzip".to_owned(),
            "--deb".to_owned(),
            deb.display().to_string(),
            "--out".to_owned(),
            out.display().to_string(),
        ]
    };
    let run_on = |deb: &Path| run(&args(deb).iter().map(String::as_str).collect::<Vec<_>>());

    let o = run_on(&input);
    assert_eq!(
        o.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&o.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&o.stdout),
        format!("deb-gzip: {}: data.tar.zst -> data.tar.gz\n", out.display())
    );
    let written = std::fs::read(&out).expect("the written package");
    let at = written
        .windows(11)
        .position(|w| w == b"data.tar.gz")
        .expect("a data.tar.gz member");
    let size: usize = String::from_utf8_lossy(&written[at + 48..at + 58])
        .trim()
        .parse()
        .expect("its size");
    let mut got = Vec::new();
    flate2::read::GzDecoder::new(&written[at + 60..at + 60 + size])
        .read_to_end(&mut got)
        .expect("gzip");
    assert_eq!(got, tar);

    let text = d.join("text.deb");
    std::fs::write(&text, b"text").expect("text");
    let o = run_on(&text);
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&o.stderr),
        format!(
            "xtask: deb-gzip: {text:?} is not a Debian package it can rewrite: it does not start with the ar magic `!<arch>`\n"
        )
    );

    let o = run(&["deb-gzip", "--deb", &input.display().to_string()]);
    assert_eq!(o.status.code(), Some(2));
}
