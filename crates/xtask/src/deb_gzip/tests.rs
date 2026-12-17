use std::io::Read;

use super::*;
use crate::testdir::TestDir;

fn scratch(name: &str) -> TestDir {
    let beside = std::env::current_exe().expect("test binary");
    TestDir::under(
        &beside.parent().expect("deps").join("xtask-deb-gzip-unit"),
        name,
    )
}

/// The header of an `ar` member `name` of `size` bytes, dated 1700000000, owned by 0 and 0, mode
/// 100644, as `dpkg-deb` writes one.
fn header(name: &str, size: usize) -> Vec<u8> {
    let text = format!(
        "{name:<16}{:<12}{:<6}{:<6}{:<8}{size:<10}`\n",
        1_700_000_000, 0, 0, 100_644
    );
    assert_eq!(text.len(), HEADER, "{text:?}");
    text.into_bytes()
}

/// An `ar` archive of `members`, each padded to an even length.
fn ar(members: &[(&str, &[u8])]) -> Vec<u8> {
    let mut out = MAGIC.to_vec();
    for (name, body) in members {
        push_member(&mut out, &header(name, body.len()), body);
    }
    out
}

fn zstd(bytes: &[u8]) -> Vec<u8> {
    ruzstd::encoding::compress_to_vec(bytes, ruzstd::encoding::CompressionLevel::Fastest)
}

fn gunzip(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(bytes)
        .read_to_end(&mut out)
        .expect("gzip");
    out
}

/// The members of the `ar` archive `bytes`: each one's header and body.
fn members(bytes: &[u8]) -> Vec<(Vec<u8>, Vec<u8>)> {
    let mut rest = bytes.strip_prefix(MAGIC).expect("magic");
    let mut out = Vec::new();
    while !rest.is_empty() {
        let head = rest[..HEADER].to_vec();
        let size: usize = String::from_utf8_lossy(&head[SIZE])
            .trim()
            .parse()
            .expect("size");
        out.push((head, rest[HEADER..HEADER + size].to_vec()));
        rest = rest.get(HEADER + size + size % 2..).unwrap_or_default();
    }
    out
}

const CONTROL_TAR: &[u8] = b"the control tar, odd";
const DATA_TAR: &[u8] = b"the data tar, as dpkg-deb wrote it";

/// A package as Ubuntu builds one: `debian-binary`, then its control and data tars as zstd.
fn ubuntu_deb() -> Vec<u8> {
    ar(&[
        ("debian-binary", b"2.0\n"),
        ("control.tar.zst", &zstd(CONTROL_TAR)),
        ("data.tar.zst", &zstd(DATA_TAR)),
    ])
}

/// Proves: each zstd member becomes a gzip member of the same tar, named `.gz` in its place, with
/// the original's time, owner, group and mode and the new size; `debian-binary` is copied as it is
/// and the order is kept; the renames are said in order.
///
/// Catches: a member dropped or reordered (dpkg reads `debian-binary` first), a header that
/// loses its mode or time, a size that is the zstd's, or a tar that is not the package's.
#[test]
fn every_zstd_member_becomes_gzip_of_the_same_tar_in_its_place() {
    let (out, renamed) = repack(&ubuntu_deb()).expect("repack");
    assert_eq!(
        renamed,
        [
            "control.tar.zst -> control.tar.gz",
            "data.tar.zst -> data.tar.gz"
        ]
    );
    let got = members(&out);
    assert_eq!(got.len(), 3);
    assert_eq!(got[0], (header("debian-binary", 4), b"2.0\n".to_vec()));
    for ((head, body), (name, tar)) in got[1..]
        .iter()
        .zip([("control.tar.gz", CONTROL_TAR), ("data.tar.gz", DATA_TAR)])
    {
        assert_eq!(*head, header(name, body.len()));
        assert_eq!(gunzip(body), tar);
    }
}

/// Proves: one package gives the same bytes every time (the gzip carries no time or name), and
/// a package with no zstd member is written unchanged, with nothing renamed.
///
/// Catches: a package whose bytes change from build to build, so its action is never cached.
#[test]
fn the_output_is_the_same_for_the_same_package_and_a_package_without_zstd_is_unchanged() {
    let deb = ubuntu_deb();
    assert_eq!(repack(&deb), repack(&deb));
    let (gz, _) = repack(&deb).expect("repack");
    assert_eq!(repack(&gz), Ok((gz.clone(), Vec::new())));
}

/// Proves: members of odd and even length are each padded as `ar` pads them, in the input and in
/// the output, and a last member without its padding byte is read; a name with the `/` GNU's ar
/// ends it with is read without it.
///
/// Catches: a member after an odd one read from the wrong offset, or an output that dpkg cannot
/// walk.
#[test]
fn odd_members_are_padded_and_a_last_member_may_lack_its_padding() {
    let gnu = ar(&[
        ("debian-binary", b"2.0\n"),
        ("data.tar.zst/", &zstd(b"odd")),
    ]);
    let (out, renamed) = repack(&gnu).expect("repack");
    assert_eq!(renamed, ["data.tar.zst -> data.tar.gz"]);
    let got = members(&out);
    assert_eq!(got[1].0, header("data.tar.gz", got[1].1.len()));
    assert_eq!(gunzip(&got[1].1), b"odd");
    assert_eq!(out.len() % 2, 0);

    let padded = ar(&[("a", b"one"), ("b", b"four"), ("c", b"three")]);
    assert_eq!(padded.last(), Some(&b'\n'));
    assert_eq!(repack(&padded), Ok((padded.clone(), Vec::new())));
    let unpadded = &padded[..padded.len() - 1];
    assert_eq!(repack(unpadded), Ok((padded.clone(), Vec::new())));
}

/// Proves: each way a file is not a package this verb can rewrite is refused with what is wrong:
/// no magic, a header cut short, a header without its end mark, a size that is not a number, a
/// member cut short, a `.zst` member that is not zstd and one whose zstd is cut short.
///
/// Catches: a broken pin written out as a package the runner then fails on far from its cause.
#[test]
fn each_broken_package_is_refused_with_what_is_wrong() {
    assert_eq!(
        repack(b"not ar"),
        Err("it does not start with the ar magic `!<arch>`".to_owned())
    );
    let mut cut = MAGIC.to_vec();
    cut.extend_from_slice(&header("debian-binary", 4)[..30]);
    assert_eq!(
        repack(&cut),
        Err("a member's header is cut short".to_owned())
    );

    let mut unmarked = MAGIC.to_vec();
    let mut head = header("debian-binary", 4);
    head[59] = b'x';
    unmarked.extend(head);
    unmarked.extend_from_slice(b"2.0\n");
    assert_eq!(
        repack(&unmarked),
        Err("a member's header has no end mark".to_owned())
    );

    let mut sized = MAGIC.to_vec();
    let mut head = header("debian-binary", 4);
    head[SIZE].copy_from_slice(b"four      ");
    sized.extend(head);
    assert_eq!(
        repack(&sized),
        Err("the member debian-binary's size \"four      \" is not a number".to_owned())
    );

    let mut short = MAGIC.to_vec();
    short.extend(header("debian-binary", 40));
    short.extend_from_slice(b"2.0\n");
    assert_eq!(
        repack(&short),
        Err("the member debian-binary is cut short".to_owned())
    );

    let not_zstd = ar(&[("data.tar.zst", b"plain")]);
    let why = repack(&not_zstd).expect_err("not zstd");
    assert!(
        why.starts_with("the member data.tar.zst: not zstd: "),
        "{why}"
    );

    let whole = zstd(&[7_u8; 4096]);
    let cut_zstd = ar(&[("data.tar.zst", &whole[..whole.len() - 8])]);
    let why = repack(&cut_zstd).expect_err("cut zstd");
    assert!(
        why.starts_with("the member data.tar.zst: its zstd cannot be read: "),
        "{why}"
    );
}

/// Proves: `run` writes the package to `--out` and says what it renamed, or that it copied a
/// package with no zstd member; a package that cannot be read, one that is not a package and an
/// output that cannot be written each fail naming the file.
///
/// Catches: a verb that reports success without writing, or an error that does not say which
/// file.
#[test]
fn run_writes_the_package_and_names_the_file_it_could_not_read_or_write() {
    let d = scratch("run");
    let deb = d.join("in.deb");
    let out = d.join("out.deb");
    std::fs::write(&deb, ubuntu_deb()).expect("in");
    assert_eq!(
        run(&deb, &out),
        Ok(format!(
            "deb-gzip: {}: control.tar.zst -> control.tar.gz, data.tar.zst -> data.tar.gz",
            out.display()
        ))
    );
    assert_eq!(
        std::fs::read(&out).expect("out"),
        repack(&ubuntu_deb()).expect("repack").0
    );
    let again = d.join("again.deb");
    assert_eq!(
        run(&out, &again),
        Ok(format!(
            "deb-gzip: {}: no zstd member, copied as it is",
            again.display()
        ))
    );

    let missing = d.join("missing.deb");
    assert!(matches!(run(&missing, &out), Err(Error::Read { path, .. }) if path == missing));
    let text = d.join("text.deb");
    std::fs::write(&text, b"text").expect("text");
    assert_eq!(
        run(&text, &out),
        Err(Error::NotDeb {
            path: text.clone(),
            why: "it does not start with the ar magic `!<arch>`".to_owned()
        })
    );
    let nowhere = d.join("absent").join("out.deb");
    assert!(matches!(run(&deb, &nowhere), Err(Error::Write { path, .. }) if path == nowhere));
}
