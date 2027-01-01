//! No transaction of the store stays open across a wait that is not one of its own statements: a
//! session left idle inside a transaction is ended by the server
//! (`idle_in_transaction_session_timeout`), which loses the write it was making. An approval
//! that places the host, and a memory-first change whose marker write waits on its disk, each
//! wait outside any transaction and land.

use std::sync::Arc;
use std::time::Duration;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::coordinator::{DAEMON, Farm, waits};
use super::{AT, TestDatabase, admin};
use crate::enrollment::tests::support::{HostKey, enroll_request};
use crate::layout::{Kind, Subject};
use crate::marks_support::operator;
use crate::ops::{AuditEntry, OpsStore, Write};
use crate::store::postgres::dsn::Timeouts;
use crate::store::{Backend, Health};

/// Proves: over Postgres, with every session of the store ended by the server after two seconds
/// idle inside a transaction, an approval that names a rack places the host: the approval is
/// answered, the placement is in the layout and in the rows, the audit holds
/// `enroll_approve` and then `layout_place`, and the store is still up. The approval's own writes
/// (the enrollment's, the inventory record's, the audit line's) each queue for the rollout gate
/// for up to `--operator-gate-wait-ms`, longer than the idle timeout, so none of them may run
/// while the layout's transaction, which holds the gate, is open.
///
/// Catches: a layout edit open across the fleet's lock and the approval's own edits, which the
/// server ends as idle in its transaction, so the placement is lost and the session with it.
#[tokio::test]
async fn an_approval_with_a_placement_lands_under_the_idle_in_transaction_timeout() {
    let idle = Timeouts {
        statement: Duration::from_secs(2),
        lock: Duration::from_secs(1),
        ..waits()
    };
    let farm = Farm::enrolled_in_pool("pg-idle-approve", idle, 4);
    farm.rig
        .coordinator
        .layout()
        .change(|held| {
            let (held, row) = held.with_next_row()?;
            held.with_rack("", &row.id, 10)
        })
        .expect("a layout of one rack");
    let enrollment = Arc::clone(farm.enrollment.as_ref().expect("enrollment"));
    let key = HostKey::new();
    enrollment
        .enroll(enroll_request(&key, "m-2"))
        .expect("posted");
    let before = farm
        .rig
        .coordinator
        .ops()
        .audit_log()
        .expect("the log")
        .len();

    let approved = farm
        .rig
        .coordinator
        .enrollment_approve(
            &operator(),
            proto::ApproveRequest {
                request_id: key.key_hash().to_hex(),
                key_sha256: key.key_hash().to_hex(),
                host_id: "w1".to_owned(),
                role: DAEMON.to_owned(),
                reason: "built today".to_owned(),
                rack: "rack-1".to_owned(),
                placement_u: 5,
                placement_height_u: 2,
                ..Default::default()
            },
        )
        .expect("approved");

    assert_eq!(approved.host_id, "w1");
    let host = Subject {
        kind: Kind::Host,
        id: "w1".to_owned(),
    };
    let placed = farm
        .rig
        .coordinator
        .layout()
        .snapshot()
        .placement(&host)
        .map(|(_, placement)| (placement.rack.clone(), placement.u, placement.height_u));
    assert_eq!(placed, Some(("rack-1".to_owned(), 5, 2)));
    let stored = farm.store.load().expect("the rows load").layout;
    assert_eq!(
        stored.placement(&host).map(|(_, placement)| (
            placement.rack.clone(),
            placement.u,
            placement.height_u
        )),
        Some(("rack-1".to_owned(), 5, 2)),
        "the placement is in the rows"
    );
    let actions: Vec<String> = farm
        .rig
        .coordinator
        .ops()
        .audit_log()
        .expect("the log")
        .split_off(before)
        .into_iter()
        .map(|entry| entry.action)
        .collect();
    assert_eq!(actions, ["enroll_approve", "layout_place"]);
    assert_eq!(farm.store.health(), Health::Up);
}

/// Proves: a memory-first change (a halt) over Postgres lands when the write of its marker waits:
/// while the marker is written no session of the store is idle inside a transaction (each one
/// that is, the test ends, as the server's idle-in-transaction timeout would), the change is
/// committed with its audit line, nothing is left pending, no marker is left, and the store is
/// up.
///
/// Catches: a marker written, and its disk waited on, while the change's transaction is open and
/// holds the gate, so a slow disk loses the session and leaves the halt standing in memory only.
#[test]
fn a_memory_first_change_whose_marker_write_waits_lands() {
    let db = TestDatabase::new();
    let (store, loaded) = db.open("idle-marker").expect("the store opens");
    let dir = crate::testutil::scratch("idle-marker");
    let marker = dir.path().join("halt.marker");
    let ops = OpsStore::over(Arc::new(store.clone()), loaded.ops)
        .with_marker(marker.clone())
        .with_unix(Arc::new(|| AT));
    let name = db.name().to_owned();
    ops.when_marking(move || {
        let mut client = admin(None);
        client
            .execute(
                "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity \
                 WHERE datname = $1 AND state LIKE 'idle in transaction%'",
                &[&name],
            )
            .expect("each session idle in a transaction is ended");
    });

    let halted = ops.change(Write::Halt, AuditEntry::new("operator", "halt"), |_| {});

    assert!(halted.is_ok(), "{halted:?}");
    assert!(!ops.halt_unwritten(), "nothing is left pending");
    assert!(!marker.exists(), "no marker is left");
    assert_eq!(
        db.rows("SELECT by_name, action FROM audit ORDER BY seq"),
        vec![vec![Some("operator".to_owned()), Some("halt".to_owned())]]
    );
    assert_eq!(store.health(), Health::Up);
}
