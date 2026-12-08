//! When the hosts' services became unhealthy, over a file beside the state file: the contract
//! every store of the seconds keeps, the file's place and document, one read, a file that cannot
//! be read or written, and a file of a later release.

use std::path::Path;
use std::sync::Arc;

use super::{FileUnhealthy, unhealthy_path};
use crate::service_health::tests::{Subject, conformance};
use crate::service_health::{Since, UnhealthyStore};
use crate::testutil::scratch;

/// A file store: a restart of it reads the file again.
struct OnFile(std::path::PathBuf, Arc<FileUnhealthy>);

impl Subject for OnFile {
    fn live(&self) -> Arc<dyn UnhealthyStore> {
        self.1.clone()
    }

    fn restarted(&self) -> Arc<dyn UnhealthyStore> {
        Arc::new(FileUnhealthy::new(self.0.clone()))
    }
}

/// Proves: the file is `<state-file>.unhealthy`, beside the state file.
///
/// Catches: a file put where a backup does not look.
#[test]
fn the_file_is_beside_the_state_file() {
    assert_eq!(
        unhealthy_path(Path::new("/var/lib/hostkeeper-coordinator/state.json")),
        Path::new("/var/lib/hostkeeper-coordinator/state.json.unhealthy")
    );
}

/// Proves: the file store keeps the contract every store of the seconds keeps, a store started
/// again on the file included.
///
/// Catches: a second lost by a restart, so every unhealthy service would be counted again from
/// the coordinator's start.
#[test]
fn the_file_keeps_the_contract() {
    let dir = scratch("unhealthy-file-contract");
    let path = dir.path().join("desired.json.unhealthy");
    conformance(&OnFile(path.clone(), Arc::new(FileUnhealthy::new(path))));
}

/// Proves: no file holds no second; a beginning writes the document of the hosts, an end of the
/// host's last service removes the host from it, and a beginning or end that changes nothing
/// writes nothing.
///
/// Catches: a file rewritten by every heartbeat, and an empty host left in it for ever.
#[test]
fn a_beginning_and_an_end_write_the_hosts_document() {
    let dir = scratch("unhealthy-file-document");
    let path = dir.path().join("desired.json.unhealthy");
    let store = FileUnhealthy::new(path.clone());
    assert_eq!(store.all(), Ok(Since::new()));
    store.end("host-a", "js-agent").expect("nothing to end");
    assert!(!path.exists());
    store.begin("host-a", "js-agent", 7).expect("begun");
    assert_eq!(
        std::fs::read_to_string(&path).expect("written"),
        r#"{"hosts":{"host-a":{"js-agent":7}}}"#
    );
    std::fs::remove_file(&path).expect("removed");
    store.begin("host-a", "js-agent", 8).expect("held already");
    assert!(!path.exists(), "a beginning held already writes nothing");
    store.end("host-a", "js-agent").expect("ended");
    assert_eq!(
        std::fs::read_to_string(&path).expect("written"),
        r#"{"hosts":{}}"#
    );
}

/// Proves: the file is read once, at the first call: a change made to it afterwards by hand is
/// not read until the coordinator starts again.
///
/// Catches: a read of the file at every heartbeat.
#[test]
fn the_file_is_read_once() {
    let dir = scratch("unhealthy-file-once");
    let path = dir.path().join("desired.json.unhealthy");
    std::fs::write(&path, r#"{"hosts":{"host-a":{"js-agent":5}}}"#).expect("written");
    let store = FileUnhealthy::new(path.clone());
    assert_eq!(
        store.of_host("host-a"),
        Ok([("js-agent".to_owned(), 5)].into())
    );
    std::fs::write(&path, r#"{"hosts":{}}"#).expect("written");
    assert_eq!(
        store.of_host("host-a"),
        Ok([("js-agent".to_owned(), 5)].into())
    );
}

/// Proves: a file that is not such a document fails every call, naming the file, and is not
/// written over; one that cannot be read (a directory) fails the same way.
///
/// Catches: a damaged file read as no second and then replaced, which would hide what it held.
#[test]
fn a_file_that_cannot_be_read_fails_the_call_naming_it() {
    let dir = scratch("unhealthy-file-bad");
    let path = dir.path().join("desired.json.unhealthy");
    std::fs::write(&path, "not json").expect("written");
    let store = FileUnhealthy::new(path.clone());
    let failed = store.all().expect_err("refused");
    assert!(
        failed.starts_with(&format!("{}: ", path.display())),
        "{failed}"
    );
    assert!(store.begin("host-a", "js-agent", 1).is_err());
    assert_eq!(std::fs::read(&path).expect("kept"), b"not json");
    let directory = FileUnhealthy::new(dir.path().to_owned());
    assert!(
        directory
            .of_host("host-a")
            .expect_err("refused")
            .starts_with(&format!("{}: ", dir.path().display()))
    );
}

/// Proves: a beginning or an end that cannot be written (its directory is gone) fails and leaves
/// what the store held.
///
/// Catches: a second kept in memory that the file never got, which a restart would lose.
#[test]
fn a_write_that_fails_leaves_what_was_held() {
    let dir = scratch("unhealthy-file-unwritable");
    let path = dir.path().join("gone").join("desired.json.unhealthy");
    let store = FileUnhealthy::new(path);
    assert!(store.begin("host-a", "js-agent", 1).is_err());
    assert_eq!(store.all(), Ok(Since::new()));

    let held = dir.path().join("held");
    std::fs::create_dir(&held).expect("a directory");
    let path = held.join("desired.json.unhealthy");
    let store = FileUnhealthy::new(path);
    store.begin("host-a", "js-agent", 1).expect("begun");
    std::fs::remove_dir_all(&held).expect("removed");
    assert!(store.end("host-a", "js-agent").is_err());
    assert_eq!(
        store.of_host("host-a"),
        Ok([("js-agent".to_owned(), 1)].into())
    );
}

/// Proves: a file a later release wrote, with a key this one does not know beside `hosts`, is
/// read, and a file of no `hosts` holds no second.
///
/// Catches: a file the release before cannot read after a rollback.
#[test]
fn the_file_of_a_later_release_is_read() {
    let dir = scratch("unhealthy-file-later");
    let path = dir.path().join("desired.json.unhealthy");
    std::fs::write(&path, r#"{"hosts":{"host-a":{"js-agent":5}},"later":1}"#).expect("written");
    assert_eq!(
        FileUnhealthy::new(path.clone()).all(),
        Ok([("host-a".to_owned(), [("js-agent".to_owned(), 5)].into())].into())
    );
    std::fs::write(&path, "{}").expect("written");
    assert_eq!(FileUnhealthy::new(path).all(), Ok(Since::new()));
}
