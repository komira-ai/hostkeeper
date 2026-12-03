//! `backup` and `restore` over the hosts' capacity baselines a coordinator keeps beside its state
//! file (`<state-file>.baselines`).

use crate::backup::{StatePaths, backup, restore};
use crate::backup_tests::{backup_flags, files_under, restore_flags, targets_in};
use crate::baseline::BaselineStore;
use crate::baseline_files::{FileBaselines, baselines_path};
use crate::baseline_store_tests::baseline;
use crate::lock::FileLock;
use crate::testutil::scratch;

/// Proves: a backup of a state that holds baselines copies their file into the snapshot as
/// `state-baselines`, byte for byte, and a restore into empty targets puts it back beside the
/// restored state file, where the baselines over it answer every host, and a restored store takes
/// a new baseline.
///
/// Catches: the baselines left out of a backup, so a restored coordinator would judge every host
/// against nothing until each had reported again, and the high-water marks an operator
/// confirmed would be gone.
#[test]
fn a_backup_copies_the_baselines_and_a_restore_puts_them_back() {
    let dir = scratch("backup-baselines");
    let state = dir.path().join("state").join("desired.json");
    std::fs::create_dir_all(state.parent().expect("a parent")).expect("a directory");
    let kept = FileBaselines::new(baselines_path(&state));
    kept.put("host-a", &baseline(1)).expect("written");
    kept.put("host-b", &baseline(2)).expect("written");
    let paths = StatePaths {
        state_file: state.clone(),
        ops_file: None,
        enrollment_dir: None,
    };
    let written = std::fs::read(baselines_path(&state)).expect("the baselines' file");

    let snapshot = dir.path().join("snapshot");
    backup(&backup_flags(&paths, &snapshot), &FileLock).expect("a backup");
    assert_eq!(
        files_under(&snapshot).get("state-baselines"),
        Some(&written)
    );

    let target = scratch("backup-baselines-target");
    let restored = targets_in(&target);
    restore(&restore_flags(&snapshot, &restored), &FileLock).expect("restored");
    let path = baselines_path(&restored.state_file);
    assert_eq!(std::fs::read(&path).expect("the restored file"), written);
    let store = FileBaselines::new(path);
    assert_eq!(store.all(), kept.all());
    assert_eq!(store.get("host-b"), Ok(Some(baseline(2))));
    store
        .put("host-c", &baseline(3))
        .expect("written after the restore");
    assert_eq!(store.all().map(|hosts| hosts.len()), Ok(3));
}
