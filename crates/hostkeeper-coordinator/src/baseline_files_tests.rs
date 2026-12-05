//! The baselines over their file: the contract every store keeps, a file that does not exist, the
//! file's form, a file that cannot be read or written refused by its path, and the file of a
//! later release read. No clock is read.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use hostkeeper_testkit::Scratch;

use super::{FileBaselines, baselines_path};
use crate::baseline::{BaselineStore, HostBaseline};
use crate::baseline_store_tests::{Subject, baseline, conformance};
use crate::testutil::scratch;

/// The file of the baselines in a directory of its own.
fn file(name: &str) -> (Scratch, PathBuf) {
    let dir = scratch(name);
    let path = baselines_path(&dir.path().join("desired.json"));
    (dir, path)
}

/// Writes `text` as the file at `path`.
fn write(path: &Path, text: &str) {
    std::fs::write(path, text).expect("a file is written");
}

/// The file: started again by opening it again.
struct OnFile {
    path: PathBuf,
    live: Arc<FileBaselines>,
    _dir: Scratch,
}

impl Subject for OnFile {
    fn live(&self) -> Arc<dyn BaselineStore> {
        self.live.clone()
    }

    fn restarted(&self) -> Arc<dyn BaselineStore> {
        Arc::new(FileBaselines::new(self.path.clone()))
    }
}

/// Proves: the file is the state file's name with `.baselines` added.
///
/// Catches: baselines written over another store's file.
#[test]
fn the_file_is_beside_the_state_file() {
    assert_eq!(
        baselines_path(Path::new("/var/lib/hostkeeper-coordinator/state.json")),
        Path::new("/var/lib/hostkeeper-coordinator/state.json.baselines")
    );
}

/// Proves: the file keeps the contract every store of the baselines keeps, a store opened again
/// on it included.
///
/// Catches: a file that loses a field of a baseline, mixes two hosts' keys, or is not read back
/// by the coordinator that starts again.
#[test]
fn the_file_keeps_the_contract() {
    let (dir, path) = file("baseline-files-contract");
    conformance(&OnFile {
        live: Arc::new(FileBaselines::new(path.clone())),
        path,
        _dir: dir,
    });
}

/// Proves: with no file the store holds nothing and makes no file by being read; a put makes the
/// file, which holds `{"hosts": {...}}` with the host's baseline under its id.
///
/// Catches: a missing file that is an error, which would stop a coordinator's first start, and a
/// file in another form than the one a coordinator started again reads.
#[test]
fn no_file_is_no_baseline_and_a_put_writes_the_hosts_document() {
    let (_dir, path) = file("baseline-files-form");
    let store = FileBaselines::new(path.clone());
    assert_eq!(store.get("host-a"), Ok(None));
    assert_eq!(store.all(), Ok(Default::default()));
    assert!(!path.exists());

    let held = baseline(2);
    store.put("host-a", &held).expect("written");
    let document: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).expect("the file")).expect("JSON");
    let hosts = document["hosts"].as_object().expect("a map of hosts");
    assert_eq!(hosts.keys().collect::<Vec<_>>(), ["host-a"]);
    assert_eq!(hosts["host-a"]["boot_id"], "boot-2");
    assert_eq!(hosts["host-a"]["high"]["cpus_present"], 2);
    assert_eq!(document.as_object().map(|map| map.len()), Some(1));
}

/// Proves: the file is read once: a change made to it after the first call is not seen, while the
/// store's own puts are.
///
/// Catches: a store that reads the file at every call, which would take a baseline back to what
/// the file held while a heartbeat judged it.
#[test]
fn the_file_is_read_once() {
    let (_dir, path) = file("baseline-files-once");
    let store = FileBaselines::new(path.clone());
    store.put("host-a", &baseline(1)).expect("written");
    write(&path, r#"{"hosts": {}}"#);
    assert_eq!(store.get("host-a"), Ok(Some(baseline(1))));
    store.put("host-b", &baseline(2)).expect("written");
    assert_eq!(store.all().map(|hosts| hosts.len()), Ok(2));
}

/// Proves: a file that is not JSON, one whose `hosts` is not a map of baselines, and a path that
/// is a directory are each an error of `get`, `all` and `put` that begins with the file's path;
/// a put on such a file does not overwrite it; and once the file is fixed the next call reads it.
///
/// Catches: a damaged file read as no baselines, which a put would then write over for good, and
/// an error that does not name the file.
#[test]
fn a_file_that_cannot_be_read_fails_the_call_naming_it_and_is_not_written_over() {
    let (dir, path) = file("baseline-files-damaged");
    let at = format!("{}: ", path.display());
    let store = FileBaselines::new(path.clone());

    for damaged in ["not json", r#"{"hosts": 3}"#, r#"{"hosts": {"host-a": 7}}"#] {
        write(&path, damaged);
        let why = store
            .get("host-a")
            .expect_err("a file that is not a document");
        assert!(why.starts_with(&at), "{why}");
        let why = store.all().expect_err("a file that is not a document");
        assert!(why.starts_with(&at), "{why}");
        let why = store
            .put("host-a", &HostBaseline::default())
            .expect_err("a file that is not a document");
        assert!(why.starts_with(&at), "{why}");
        assert_eq!(std::fs::read_to_string(&path).expect("the file"), damaged);
    }

    write(&path, r#"{"hosts": {"host-a": {"boot_id": "b1"}}}"#);
    assert_eq!(
        store.get("host-a").map(|held| held.map(|b| b.boot_id)),
        Ok(Some("b1".to_owned()))
    );

    let directory = FileBaselines::new(dir.path().to_owned());
    let why = directory
        .all()
        .expect_err("a directory is not a file of baselines");
    assert!(
        why.starts_with(&format!("{}: ", dir.path().display())),
        "{why}"
    );
}

/// Proves: a put that cannot be written is an error naming the file, and what the store held
/// before stands, in memory and in the file; the next put, once the cause is gone, writes both
/// baselines.
///
/// Catches: a put that is kept in memory but not on disk, so a restart takes the baseline back,
/// and a failed write that is silent.
#[test]
fn a_put_that_cannot_be_written_leaves_what_was_held() {
    let (dir, path) = file("baseline-files-unwritable");
    let store = FileBaselines::new(path.clone());
    store.put("host-a", &baseline(1)).expect("written");
    let written = std::fs::read(&path).expect("the file");

    let mut temporary = path.clone().into_os_string();
    temporary.push(".new");
    let temporary = PathBuf::from(temporary);
    std::fs::create_dir(&temporary).expect("a directory where the temporary file goes");
    let why = store
        .put("host-b", &baseline(2))
        .expect_err("the temporary file cannot be replaced");
    assert!(why.contains(&path.display().to_string()), "{why}");
    assert_eq!(store.get("host-b"), Ok(None));
    assert_eq!(store.get("host-a"), Ok(Some(baseline(1))));
    assert_eq!(std::fs::read(&path).expect("the file"), written);

    std::fs::remove_dir(&temporary).expect("the directory is removed");
    store.put("host-b", &baseline(2)).expect("written");
    assert_eq!(
        FileBaselines::new(path).all().map(|hosts| hosts.len()),
        Ok(2)
    );

    let missing = dir.path().join("no-such-directory").join("baselines");
    let why = FileBaselines::new(missing.clone())
        .put("host-a", &baseline(1))
        .expect_err("the directory is missing");
    assert!(why.contains(&missing.display().to_string()), "{why}");
}

/// Proves: a file a later release wrote is read: a key of the document or of a baseline this
/// release does not know is ignored, a field the file lacks is its default, and a document with
/// no `hosts` holds none.
///
/// Catches: a release that refuses a file with one more key, which would turn a rollback into a
/// start that fails (AGENTS.md B8).
#[test]
fn the_file_of_a_later_release_is_read() {
    let (_dir, path) = file("baseline-files-later");
    write(
        &path,
        r#"{"hosts": {"host-a": {"boot_id": "b1", "later_field": [1, 2]}}, "later_key": true}"#,
    );
    let store = FileBaselines::new(path.clone());
    assert_eq!(
        store.get("host-a"),
        Ok(Some(HostBaseline {
            boot_id: "b1".to_owned(),
            ..HostBaseline::default()
        }))
    );
    write(&path, "{}");
    assert_eq!(FileBaselines::new(path).all(), Ok(Default::default()));
}
