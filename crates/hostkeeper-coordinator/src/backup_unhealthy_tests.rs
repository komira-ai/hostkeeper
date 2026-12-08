//! `backup` and `restore` over when the hosts' services became unhealthy, which a coordinator keeps
//! beside its state file (`<state-file>.unhealthy`).

use crate::backup::{StatePaths, backup, restore};
use crate::backup_tests::{backup_flags, files_under, restore_flags, targets_in};
use crate::lock::FileLock;
use crate::service_health::UnhealthyStore;
use crate::service_health_files::{FileUnhealthy, unhealthy_path};
use crate::testutil::scratch;

/// Proves: a backup of a state that holds unhealthy services copies their file into the snapshot
/// as `state-unhealthy`, byte for byte, and a restore into empty targets puts it back beside the
/// restored state file, where the store over it answers each host's services with their seconds.
///
/// Catches: the file left out of a backup, so a restored coordinator would count every unhealthy
/// service from its first heartbeat after the restore, and raise `service_unhealthy` late.
#[test]
fn a_backup_copies_the_unhealthy_services_and_a_restore_puts_them_back() {
    let dir = scratch("backup-unhealthy");
    let state = dir.path().join("state").join("desired.json");
    std::fs::create_dir_all(state.parent().expect("a parent")).expect("a directory");
    let kept = FileUnhealthy::new(unhealthy_path(&state));
    kept.begin("host-a", "js-agent", 1_800_000_000)
        .expect("written");
    kept.begin("host-b", "tierstore", 1_800_000_060)
        .expect("written");
    let paths = StatePaths {
        state_file: state.clone(),
        ops_file: None,
        enrollment_dir: None,
    };
    let written = std::fs::read(unhealthy_path(&state)).expect("the file of the seconds");

    let snapshot = dir.path().join("snapshot");
    backup(&backup_flags(&paths, &snapshot), &FileLock).expect("a backup");
    assert_eq!(
        files_under(&snapshot).get("state-unhealthy"),
        Some(&written)
    );

    let target = scratch("backup-unhealthy-target");
    let restored = targets_in(&target);
    restore(&restore_flags(&snapshot, &restored), &FileLock).expect("restored");
    let path = unhealthy_path(&restored.state_file);
    assert_eq!(std::fs::read(&path).expect("the restored file"), written);
    let store = FileUnhealthy::new(path);
    assert_eq!(store.all(), kept.all());
    assert_eq!(
        store.of_host("host-b"),
        Ok([("tierstore".to_owned(), 1_800_000_060)].into())
    );
}
