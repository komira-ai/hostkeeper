//! What a host's daemon said it runs, in the database (migration `0006`, the table
//! `enrollment_host_running`): the enrollment store's `note_running` over the Postgres records
//! writes the record into its own table, an approval of the host takes it away, an export reads
//! it back and refuses one that does not decode, and the release before and this one run on each
//! other's databases.

use std::sync::Arc;

use hostkeeper_enrollment::enroll::records::{Records, pb};
use hostkeeper_enrollment::enroll::{EnrollmentStore, HostRunning, RunningService, StoreError};
use prost::Message as _;

use super::coordinator::approved;
use super::{SPENT_NOW, TestDatabase};
use super::{newest, with_session};
use crate::enrollment::tests::support::NOW;
use crate::store::postgres::{PgRecords, migrate, parts, records};

fn runs(version: &str) -> HostRunning {
    HostRunning {
        agent_name: "hostkeeper".to_owned(),
        agent_version: "0.2.0".to_owned(),
        services: vec![RunningService {
            service: "web".to_owned(),
            version: version.to_owned(),
            installer: "deb".to_owned(),
            updating: None,
        }],
    }
}

/// The records the table holds, by host id.
fn held(database: &TestDatabase) -> Vec<pb::Running> {
    let mut client = database.client();
    client
        .batch_execute("SET search_path TO hostkeeper")
        .expect("the search path");
    client
        .query(
            "SELECT running FROM enrollment_host_running ORDER BY host_id",
            &[],
        )
        .expect("the table reads")
        .iter()
        .map(|row| pb::Running::decode(row.get::<_, Vec<u8>>(0).as_slice()).expect("decodes"))
        .collect()
}

/// Proves: over Postgres, what a host runs is written into the table `enrollment_host_running`
/// and not into `enrollment_hosts`, whose columns are the ones `0001` and `0002` made and the
/// three of `0008` (the host's group, the group it moves from, its facts' generation); a host
/// id never approved writes nothing; the same record again runs no statement; a change replaces
/// the row; a store made again over the tables reads the record back and writes nothing for it;
/// and a new approval of the host id deletes the row.
///
/// Catches: a record kept in a column of `enrollment_hosts` (which would stop the release before
/// from running on the database), one written at every heartbeat, one lost across a restart,
/// and one that outlives the approval it was said under.
#[test]
fn what_a_host_runs_is_a_row_of_its_own_table_written_on_change_and_deleted_by_an_approval() {
    let database = TestDatabase::new();
    let (store, _) = database.open("records").expect("the store opens");
    let (enrollment, id) = approved(&store, "web-1");
    assert_eq!(
        database.rows(
            "SELECT column_name FROM information_schema.columns \
             WHERE table_name = 'enrollment_hosts' ORDER BY ordinal_position"
        ),
        [
            "host_id",
            "key_hash",
            "machine_id",
            "role",
            "services",
            "duplicate",
            "first_heartbeat_unix",
            "first_serving_unix",
            "host_group",
            "moving_from",
            "facts_generation"
        ]
        .map(|column| vec![Some(column.to_owned())])
    );

    let commits = database.commits();
    let never = hostkeeper_enrollment::names::HostId::parse("web-9").expect("a host id");
    enrollment
        .note_running(&never, &runs("1.0"), NOW + 30)
        .expect("noted");
    assert_eq!(database.commits(), commits, "a host never approved");
    assert_eq!(held(&database), Vec::<pb::Running>::new());

    enrollment
        .note_running(&id, &runs("1.0"), NOW + 60)
        .expect("noted");
    let first = held(&database);
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].at_unix, NOW + 60);
    assert_eq!(first[0].services[0].installer, "deb");
    let written = store.statements();
    enrollment
        .note_running(&id, &runs("1.0"), NOW + 90)
        .expect("noted");
    assert_eq!(store.statements(), written, "the second ran nothing");

    enrollment
        .note_running(&id, &runs("1.1"), NOW + 120)
        .expect("noted");
    let second = held(&database);
    assert_eq!(second.len(), 1, "replaced");
    assert_eq!(
        (second[0].at_unix, second[0].services[0].version.as_str()),
        (NOW + 120, "1.1")
    );

    let again = EnrollmentStore::new(Arc::new(PgRecords::over(&store)));
    let read = again.enrolled_host(&id).expect("read").expect("enrolled");
    assert_eq!(
        (read.running, read.running_unix),
        (Some(runs("1.1")), Some(NOW + 120))
    );
    let loaded = database.commits();
    again
        .note_running(&id, &runs("1.1"), NOW + 200)
        .expect("noted");
    assert_eq!(
        database.commits(),
        loaded,
        "a store made again writes nothing"
    );

    super::serving::approve_again(&again, &id);
    assert_eq!(held(&database), Vec::<pb::Running>::new(), "an approval");
    again
        .note_running(&id, &runs("1.1"), NOW + 300)
        .expect("noted");
    assert_eq!(held(&database)[0].at_unix, NOW + 300);
}

/// Proves: a running record that does not decode is refused loudly, never read as a host that
/// ran nothing: a read of the host, and a write whose decision saw the host (which reads it again
/// before it writes), are refused with an error that names the host's row of the table, and
/// nothing is written; an export's read of the tables is refused the same way.
///
/// Catches: a record dropped when it does not decode, which the next heartbeat would write over
/// without a trace, a write that lands over it, and an export that writes the hosts back without
/// it.
#[test]
fn a_running_record_that_does_not_decode_is_refused_at_a_read_a_write_and_an_export() {
    let database = TestDatabase::new();
    let (store, _) = database.open("records").expect("the store opens");
    let (enrollment, id) = approved(&store, "web-1");
    enrollment
        .note_running(&id, &runs("1.0"), NOW + 60)
        .expect("noted");
    database
        .run("UPDATE enrollment_host_running SET running = '\\xff'::bytea")
        .expect("the row is damaged");
    let records = PgRecords::over(&store);
    let undecoded = "enrollment_host_running/web-1 is not a store file this release reads: the \
                     running record does not decode";
    let refused = records.host(&id).expect_err("refused");
    assert!(matches!(refused, StoreError::Corrupt { .. }), "{refused}");
    assert!(refused.to_string().contains(undecoded), "{refused}");
    let seen = pb::Host {
        host_id: id.to_string(),
        ..pb::Host::default()
    };
    let commits = database.commits();
    let refused = records
        .set_duplicate(&seen)
        .expect_err("a write over it is refused");
    assert!(matches!(refused, StoreError::Corrupt { .. }), "{refused}");
    assert!(refused.to_string().contains(undecoded), "{refused}");
    assert_eq!(
        database.rows("SELECT duplicate FROM enrollment_hosts"),
        [[Some("f".to_owned())]]
    );
    assert_eq!(
        database.commits(),
        commits + 1,
        "the refused write's own row"
    );
    let read = with_session(&database, |session| {
        records::read_all(session).expect("reads")
    });
    let refused = read.expect_err("refused");
    assert!(matches!(refused, StoreError::Corrupt { .. }), "{refused}");
}

/// Proves: `0006` does not stop the release before it (migrations `0001` to `0005`) on a database
/// this release migrated and holds a running record of: its runner is refused naming `0008`, the
/// first migration after its own that says `refuse`, not `0006`, which says `may-run`; the state
/// reads as this release loads it; and the write of a host row as that release makes it, naming
/// the columns `enrollment_hosts` had then, is refused by the table `0008` added columns to, which
/// is why `0008` says `refuse`. And the other way: this release starts on a database the release
/// before migrated, runs `0006` to `0008`, and reads its hosts with nothing run.
///
/// Catches: a running record that stops the previous coordinator by itself, a release before that
/// would write host rows the database now refuses, and a migration that this release does not run
/// on a database of the release before.
#[test]
fn the_release_before_starts_on_a_database_with_0006_and_this_one_on_its() {
    let database = TestDatabase::new();
    let (store, loaded) = database.open("this release").expect("the store opens");
    let (enrollment, id) = approved(&store, "web-1");
    enrollment
        .note_running(&id, &runs("1.0"), NOW + 60)
        .expect("noted");
    store.stop();
    let (ran, before_loaded) = with_session(&database, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..5]).expect("the release before's set");
        (
            migrate::apply(session, &before)
                .expect_err("the release before is refused")
                .to_string(),
            parts::load(session, SPENT_NOW).expect("the state reads").0,
        )
    });
    assert_eq!(
        ran,
        "the database's schema is newer than this coordinator (migration 8, host_groups)"
    );
    assert_eq!(before_loaded, loaded);
    // The release before's write of a host row, as it always made it, names fewer columns than
    // the row now has.
    let refused = database
        .run(
            "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, \
             duplicate, first_heartbeat_unix, first_serving_unix) \
             VALUES ('web-1', '\\x07', 'm-1', 'web', '{}', true, 5, NULL) \
             ON CONFLICT (host_id) DO UPDATE SET (host_id, key_hash, machine_id, role, services, \
             duplicate, first_heartbeat_unix, first_serving_unix) = ROW(EXCLUDED.*)",
        )
        .expect_err("the release before's write is refused");
    // 42601: the server's code for a column list that does not match its values.
    assert_eq!(
        refused.as_db_error().map(|e| e.code().code()),
        Some("42601"),
        "{refused:?}"
    );
    assert_eq!(held(&database).len(), 1, "its running record is left");

    let older = TestDatabase::new();
    let ran = with_session(&older, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..5]).expect("the release before's set");
        migrate::apply(session, &before).expect("the release before migrates")
    });
    assert_eq!(ran, vec![1, 2, 3, 4, 5]);
    let (store, _) = older.open("this release").expect("this release starts");
    let (enrollment, id) = approved(&store, "web-1");
    let read = enrollment
        .enrolled_host(&id)
        .expect("read")
        .expect("enrolled");
    assert_eq!((read.running, read.running_unix), (None, None));
    store.stop();
    assert_eq!(
        older.rows("SELECT version FROM schema_version ORDER BY version"),
        (1..=newest())
            .map(|n| vec![Some(n.to_string())])
            .collect::<Vec<_>>()
    );
}
