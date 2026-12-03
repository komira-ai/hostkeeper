//! Where a start keeps the hosts' capacity baselines: in the file beside the state file, or, with
//! neither a state file nor a database, in memory.

use super::baselines_of;
use crate::baseline_files::baselines_path;
use crate::baseline_store_tests::baseline;
use crate::testutil::scratch;

/// Proves: over files the baselines are the file beside the state file, which baselines chosen
/// again for the same state file read back; with neither a state file nor a database they are
/// kept in memory and write no file.
///
/// Catches: a start that keeps the baselines in memory over files, so a restart forgets every
/// host's high-water marks, and one that writes them to a file of no state file's.
#[test]
fn over_files_the_baselines_are_the_file_beside_the_state_file() {
    let dir = scratch("config-baselines");
    let state = dir.path().join("desired.json");
    baselines_of(None, Some(&state))
        .put("host-a", &baseline(1))
        .expect("written");
    assert!(baselines_path(&state).exists());
    let again = baselines_of(None, Some(&state));
    assert_eq!(again.get("host-a"), Ok(Some(baseline(1))));
    assert_eq!(again.all().map(|hosts| hosts.len()), Ok(1));

    let memory = baselines_of(None, None);
    memory.put("host-b", &baseline(2)).expect("written");
    assert_eq!(memory.get("host-b"), Ok(Some(baseline(2))));
    assert_eq!(
        std::fs::read_dir(dir.path())
            .expect("the directory")
            .count(),
        1,
        "only the file beside the state file"
    );
}
