//! The memory an inventory record says is installed: what `Enrollment.UpdateRecord` takes of it
//! (both fields or neither, 0 exactly when the other is), the audit line that names it, and the
//! records every `Enrollment` call answers with it (list, add, update, open), and what is answered
//! when the baseline store's reads fail and when its writes fail.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::{describe, memory_of};
use crate::alerts_notes::tests::{FlakyBaselines, Mode};
use crate::marks_support::{operator, rig, start};
use crate::testutil::{Log, Rig};

use proto::EnrollmentRefusal as Refusal;

/// 256 GiB, the memory of 16 modules of 16 GiB.
const BYTES: u64 = 274_877_906_944;

/// An add of the record `host` in the storage role with the data MAC `mac`.
fn add_of(host: &str, mac: &str) -> proto::AddRecordRequest {
    proto::AddRecordRequest {
        host_id: host.to_owned(),
        role: "storage".to_owned(),
        data_macs: vec![mac.to_owned()],
        ..proto::AddRecordRequest::default()
    }
}

/// An update of `host` that keeps its MAC `mac` and gives the memory `bytes` and `modules`.
fn update_of(
    host: &str,
    mac: &str,
    bytes: Option<u64>,
    modules: Option<u32>,
) -> proto::UpdateRecordRequest {
    proto::UpdateRecordRequest {
        host_id: host.to_owned(),
        data_macs: vec![mac.to_owned()],
        installed_memory_bytes: bytes,
        memory_modules: modules,
        ..proto::UpdateRecordRequest::default()
    }
}

/// The memory a record says: bytes and modules.
fn said(record: &proto::InventoryRecord) -> (u64, u32) {
    (record.installed_memory_bytes, record.memory_modules)
}

/// The installed memory the coordinator holds of `host` in its baselines: bytes and modules, 0 and
/// 0 when it holds none.
fn held(rig: &Rig, host: &str) -> (u64, u32) {
    rig.coordinator
        .health
        .baselines
        .get(host)
        .expect("read")
        .map_or((0, 0), |baseline| {
            (baseline.installed_memory_bytes, baseline.memory_modules)
        })
}

/// The records of `Enrollment.ListRecords` by host id, the memory each says.
fn listed(rig: &Rig) -> Vec<(String, (u64, u32))> {
    rig.coordinator
        .list_records(&operator(), proto::ListRecordsRequest::default())
        .expect("listed")
        .records
        .iter()
        .map(|record| (record.host_id.clone(), said(record)))
        .collect()
}

/// A rig whose baselines fail as the test says.
fn flaky(name: &str) -> (Rig, std::sync::Arc<FlakyBaselines>) {
    let mut rig = rig(name, "");
    let baselines = FlakyBaselines::new();
    rig.coordinator = start(&rig.dir, &rig.clock, "").with_baselines(baselines.clone());
    (rig, baselines)
}

/// Proves: a request gives no memory when it gives neither field, both when it gives both with
/// bytes that are 0 exactly when its modules are (0 and 0 clears), and is refused for one field
/// alone or for 0 bytes with modules or bytes with 0 modules.
///
/// Catches: a memory half set, which would leave a host judged against 16 modules of no size.
#[test]
fn a_request_gives_both_fields_of_the_memory_or_neither() {
    let of = |bytes, modules| memory_of(&update_of("db-1", "0c:c4:7a:00:00:02", bytes, modules));
    assert_eq!(of(None, None), Ok(None));
    assert_eq!(of(Some(BYTES), Some(16)), Ok(Some((BYTES, 16))));
    assert_eq!(of(Some(0), Some(0)), Ok(Some((0, 0))));
    for (bytes, modules) in [
        (Some(BYTES), None),
        (None, Some(16)),
        (Some(0), Some(16)),
        (Some(BYTES), Some(0)),
        (Some(0), None),
        (None, Some(0)),
    ] {
        assert_eq!(
            of(bytes, modules),
            Err(Refusal::InvalidRequest),
            "{bytes:?} {modules:?}"
        );
    }
}

/// Proves: the audit line names the memory an update set, in bytes and modules, and says
/// cleared when it set none.
#[test]
fn the_audit_line_names_the_memory_set_or_cleared() {
    assert_eq!(
        describe(BYTES, 16),
        "installed memory 274877906944 bytes in 16 modules"
    );
    assert_eq!(describe(0, 0), "installed memory cleared");
}

/// Proves: an update that gives the memory sets it, and the record it answers, `ListRecords`, and
/// the coordinator's own reading of the host's installed memory all say it, with the audit line
/// of the update naming it; an update that gives none leaves it as it was; an update of 0 and 0
/// clears it; and a record of another host says none throughout.
///
/// Catches: a memory the inventory takes and never says again, one an update of the MACs wipes,
/// and one a record answers for another host.
#[test]
fn an_update_sets_keeps_and_clears_the_installed_memory() {
    let rig = rig("inventory-memory-update", "");
    let mac = "0c:c4:7a:00:00:02";
    for request in [add_of("db-1", mac), add_of("db-2", "0c:c4:7a:00:00:03")] {
        rig.coordinator
            .add_record(&operator(), request)
            .expect("added");
    }

    let done = rig
        .coordinator
        .update_record(&operator(), update_of("db-1", mac, Some(BYTES), Some(16)))
        .expect("updated");
    assert_eq!(said(&done.record.expect("a record")), (BYTES, 16));
    let reason = done.entry.expect("an entry").reason.expect("a reason");
    assert!(
        reason.ends_with("; installed memory 274877906944 bytes in 16 modules"),
        "{reason}"
    );
    assert_eq!(held(&rig, "db-1"), (BYTES, 16));
    assert_eq!(
        listed(&rig),
        vec![
            ("db-1".to_owned(), (BYTES, 16)),
            ("db-2".to_owned(), (0, 0))
        ]
    );

    let kept = rig
        .coordinator
        .update_record(&operator(), update_of("db-1", mac, None, None))
        .expect("updated");
    assert_eq!(said(&kept.record.expect("a record")), (BYTES, 16));
    let reason = kept.entry.expect("an entry").reason.expect("a reason");
    assert!(!reason.contains("installed memory"), "{reason}");

    let cleared = rig
        .coordinator
        .update_record(&operator(), update_of("db-1", mac, Some(0), Some(0)))
        .expect("updated");
    assert_eq!(said(&cleared.record.expect("a record")), (0, 0));
    let reason = cleared.entry.expect("an entry").reason.expect("a reason");
    assert!(reason.ends_with("; installed memory cleared"), "{reason}");
    assert_eq!(held(&rig, "db-1"), (0, 0));
    assert_eq!(
        listed(&rig),
        vec![("db-1".to_owned(), (0, 0)), ("db-2".to_owned(), (0, 0))]
    );
}

/// Proves: `AddRecord` and `OpenRecord` answer the record with the memory the coordinator holds of
/// its host, as `UpdateRecord` and `ListRecords` do: a record added for a host whose memory was
/// set before it (a record removed and added again) says it at once, and so does the record an
/// open answers.
///
/// Catches: two of the four answers of a record left with the zeros the record had before it
/// could hold memory.
#[test]
fn add_and_open_answer_the_memory_the_host_holds() {
    let rig = rig("inventory-memory-add-open", "");
    rig.coordinator
        .set_installed_memory("db-1", BYTES, 16)
        .expect("set");
    let added = rig
        .coordinator
        .add_record(&operator(), add_of("db-1", "0c:c4:7a:00:00:02"))
        .expect("added");
    assert_eq!(said(&added.record.expect("a record")), (BYTES, 16));
    let opened = rig
        .coordinator
        .open_record(
            &operator(),
            proto::OpenRecordRequest {
                host_id: "db-1".to_owned(),
                approve_for_secs: 60,
                ..proto::OpenRecordRequest::default()
            },
        )
        .expect("opened");
    assert_eq!(said(&opened.record.expect("a record")), (BYTES, 16));
}

/// Proves: a memory that breaks its rule (one field alone, 0 with a count, a count with 0) is
/// `invalid_request` and changes nothing: the record, the audit and the memory stay as they were,
/// even when the MACs and notes of the same request are good and new.
///
/// Catches: the MACs of a refused update kept, or the memory half set before the refusal.
#[test]
fn an_update_with_an_unsound_memory_changes_nothing() {
    let rig = rig("inventory-memory-refused", "");
    let mac = "0c:c4:7a:00:00:02";
    rig.coordinator
        .add_record(&operator(), add_of("db-1", mac))
        .expect("added");
    rig.coordinator
        .set_installed_memory("db-1", BYTES, 16)
        .expect("set");
    let audited = rig.coordinator.ops.state().audit.len();
    for (bytes, modules) in [(Some(BYTES), None), (None, Some(8)), (Some(0), Some(8))] {
        let mut request = update_of("db-1", "0c:c4:7a:00:00:09", bytes, modules);
        request.notes = "moved".to_owned();
        assert_eq!(
            rig.coordinator.update_record(&operator(), request).err(),
            Some(Refusal::InvalidRequest),
            "{bytes:?} {modules:?}"
        );
    }
    assert_eq!(rig.coordinator.ops.state().audit.len(), audited);
    assert_eq!(held(&rig, "db-1"), (BYTES, 16));
    let records = rig
        .coordinator
        .list_records(&operator(), proto::ListRecordsRequest::default())
        .expect("listed")
        .records;
    assert_eq!(
        (records[0].data_macs.clone(), records[0].notes.as_str()),
        (vec![mac.to_owned()], "")
    );
}

/// Proves: a baseline store that cannot be read gives the records no memory, and says so in a
/// warning, instead of refusing the list; the memory is back once the store reads again.
///
/// Catches: `Enrollment.ListRecords` refused because the baselines could not be read, which would
/// hide the inventory behind the capacity judge's table.
#[test]
fn records_say_no_memory_while_the_baselines_cannot_be_read() {
    let (rig, baselines) = flaky("inventory-memory-reads");
    let log = Log::default();
    let _guard = log.install();
    rig.coordinator
        .add_record(&operator(), add_of("db-1", "0c:c4:7a:00:00:02"))
        .expect("added");
    rig.coordinator
        .set_installed_memory("db-1", BYTES, 16)
        .expect("set");

    baselines.fail(Mode::ReadsFail);
    assert_eq!(listed(&rig), vec![("db-1".to_owned(), (0, 0))]);
    assert!(
        log.text()
            .contains("the installed memory of the records is not known"),
        "{}",
        log.text()
    );

    baselines.fail(Mode::Whole);
    assert_eq!(listed(&rig), vec![("db-1".to_owned(), (BYTES, 16))]);
}

/// Proves: when the memory cannot be written, the update is `store_failed`, and the record's
/// change (its notes, its audit entry) stands, as the proto says of a call that could not finish.
///
/// Catches: a memory that fails to be kept answered as done, and a record change rolled back
/// halfway.
#[test]
fn a_memory_that_cannot_be_kept_is_store_failed_with_the_record_changed() {
    let (rig, baselines) = flaky("inventory-memory-writes");
    let mac = "0c:c4:7a:00:00:02";
    rig.coordinator
        .add_record(&operator(), add_of("db-1", mac))
        .expect("added");
    baselines.fail(Mode::WritesFail);
    let mut request = update_of("db-1", mac, Some(BYTES), Some(16));
    request.notes = "rack 4".to_owned();
    assert_eq!(
        rig.coordinator.update_record(&operator(), request).err(),
        Some(Refusal::StoreFailed)
    );
    let records = rig
        .coordinator
        .list_records(&operator(), proto::ListRecordsRequest::default())
        .expect("listed")
        .records;
    assert_eq!(records[0].notes, "rack 4");
    assert_eq!(said(&records[0]), (0, 0));
    assert_eq!(
        rig.coordinator
            .ops
            .state()
            .audit
            .last()
            .map(|entry| entry.action.as_str()),
        Some("record_update")
    );
}
