//! The shared fixtures of the managed block of `authorized_keys`
//! (`tests/fixtures/shared/authorized_keys`), which the Mojo daemon's tests read too: each case
//! holds a file as found (`before`), the set sent (`keys`, one per line) and the file the writer
//! makes of them (`after`). Its README says what each case holds.

use std::fs;
use std::path::Path;

use hostkeeper_daemon::authorized_keys::{BEGIN, END, block_keys, merged};

/// Every case, by its directory's name.
const CASES: [&str; 4] = [
    "add_to_a_hand_file",
    "remove_the_block",
    "replace_the_block",
    "the_same_set",
];

fn part(case: &str, name: &str) -> Vec<u8> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/shared/authorized_keys")
        .join(case)
        .join(name);
    fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

fn keys(case: &str) -> Vec<String> {
    String::from_utf8(part(case, "keys"))
        .expect("the keys are text")
        .lines()
        .map(str::to_owned)
        .collect()
}

/// Whether `line` is the marker `marker`, without its `\n` and then a `\r`.
fn is_marker(line: &[u8], marker: &str) -> bool {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    line.strip_suffix(b"\r").unwrap_or(line) == marker.as_bytes()
}

/// The lines of `text` outside its one block, each without its `\n`.
fn hand_lines(text: &[u8]) -> Vec<Vec<u8>> {
    let mut inside = false;
    let mut kept = Vec::new();
    for line in text.split_inclusive(|byte| *byte == b'\n') {
        if is_marker(line, BEGIN) {
            inside = true;
        } else if is_marker(line, END) {
            inside = false;
        } else if !inside {
            kept.push(line.strip_suffix(b"\n").unwrap_or(line).to_vec());
        }
    }
    kept
}

/// Proves the committed shared fixtures `tests/fixtures/shared/authorized_keys/<case>/after`,
/// which the Mojo daemon's tests are held to, are exactly what this writer makes of `before` and
/// `keys`; that the block of `after` holds the keys as sent; and that every line outside the block
/// of `before` (a line that is not UTF-8, one that ends in a carriage return, a key with options, a
/// last line with no newline, a line that only starts with a marker's text) is in `after`, byte
/// for byte and in order.
///
/// Catches: a writer whose bytes drift from the files the other implementation is held to, and a
/// fixture edited by hand into a file this writer does not make.
#[test]
fn the_shared_fixtures_are_what_this_writer_makes() {
    for case in CASES {
        let before = part(case, "before");
        let after = part(case, "after");
        let keys = keys(case);
        assert_eq!(merged(&before, &keys), Ok(after.clone()), "{case}");
        assert_eq!(block_keys(&after), Ok(keys), "{case}");
        assert_eq!(hand_lines(&after), hand_lines(&before), "{case}");
    }
}

/// Proves every case directory under `tests/fixtures/shared/authorized_keys` is one of
/// [`CASES`], so a case added for the Mojo side alone is not left unchecked here.
///
/// Catches: a fixture case only one build is held to.
#[test]
fn every_shared_case_is_checked() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/shared/authorized_keys");
    let mut found: Vec<String> = fs::read_dir(&dir)
        .expect("the fixture directory")
        .filter_map(Result::ok)
        .filter(|entry| entry.path().is_dir())
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    found.sort();
    assert_eq!(found, CASES);
}
