//! The record fixtures of this crate (AGENTS.md B8): `fixtures/unknown-keys/placed.json` is what
//! `Store::save` writes, byte for byte, for a record holding every kind of key this release does
//! not know; the Mojo port of this crate reads the same file and writes it back the same way.

mod support;

use std::fs;
use std::path::Path;

use hostkeeper_placed::Store;
use support::World;

const FIXTURE: &str = include_str!("fixtures/unknown-keys/placed.json");
const STATE: &str = "/var/lib/hostkeeper";

/// Proves a `placed.json` with unknown keys, at the top level, in an entry and in a tombstone, is
/// read and written back as the file it was, byte for byte.
///
/// Catches: a record type that drops, reorders or reformats a key it does not know, or a fixture
/// that is not what this crate writes.
#[test]
fn the_unknown_keys_fixture_is_what_save_writes() {
    let world = World::new("fixtures-unknown-keys");
    fs::write(world.host("/var/lib/hostkeeper/placed.json"), FIXTURE).expect("the fixture");
    let record = Store::new(&world.fs, Path::new(STATE))
        .load()
        .expect("the fixture loads");
    assert_eq!(record.installer_of("web"), Some("apt"));
    assert_eq!(record.installer_of("hello"), Some("macos-pkg"));
    assert!(record.uninstalling.contains_key("gone"));
    assert!(record.uninstalling["old"].hook_done);

    fs::remove_file(world.host("/var/lib/hostkeeper/placed.json")).expect("remove the fixture");
    let lock = world.placer().lock().expect("the lock is free");
    Store::new(&world.fs, Path::new(STATE))
        .save(&record, &lock)
        .expect("saves");
    let written = world.placed_bytes().expect("placed.json is written");
    assert_eq!(String::from_utf8(written).expect("UTF-8"), FIXTURE);
}
