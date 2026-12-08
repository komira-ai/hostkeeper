//! When the hosts' services became unhealthy, as rows of `service_unhealthy` (migration `0035`;
//! `docs/design/host-health-alerts.md`, sections 5.1 and 9): the contract every store of the
//! seconds keeps, the same answers as the file store's, a second the table cannot hold, a store
//! that is lost, and the release before beside the table. Nothing here reads a clock.

use std::sync::{Arc, Mutex, PoisonError};

use super::{TestDatabase, off_runtime, versions_after, with_session};
use crate::service_health::tests::{Subject, conformance};
use crate::service_health::{Since, UnhealthyStore};
use crate::service_health_files::FileUnhealthy;
use crate::store::postgres::Postgres;
use crate::store::postgres::migrate;
use crate::store::postgres::service_unhealthy_rows::PgUnhealthy;
use crate::testutil::scratch;

/// A database with a store open on it, and the seconds over it.
fn rows() -> (TestDatabase, Postgres, PgUnhealthy) {
    let db = TestDatabase::new();
    let (store, _) = db.open("unhealthy-rows").expect("the store opens");
    let unhealthy = PgUnhealthy::new(store.clone());
    (db, store, unhealthy)
}

/// The database: started again by stopping the live store and opening another, which takes the
/// lock.
struct OnPostgres {
    database: TestDatabase,
    live: Mutex<Option<Postgres>>,
}

impl OnPostgres {
    fn opened(&self) -> Postgres {
        let mut live = self.live.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(old) = live.take() {
            old.stop();
        }
        let (store, _) = self
            .database
            .open("unhealthy-rows")
            .expect("the store opens");
        *live = Some(store.clone());
        store
    }

    fn stop(&self) {
        if let Some(store) = self
            .live
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        {
            store.stop();
        }
    }
}

impl Subject for OnPostgres {
    fn live(&self) -> Arc<dyn UnhealthyStore> {
        let live = self
            .live
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        Arc::new(PgUnhealthy::new(live.unwrap_or_else(|| self.opened())))
    }

    fn restarted(&self) -> Arc<dyn UnhealthyStore> {
        Arc::new(PgUnhealthy::new(self.opened()))
    }
}

/// Proves: the table keeps the contract every store of the seconds keeps, a store started again on
/// the database included: the first second written stands, hosts and services are compared byte by
/// byte, and an end removes its service alone.
///
/// Catches: an upsert that moves the second forward at every heartbeat (the alert would never be
/// raised), a key compared by a language's collation that makes `host-a` and `host-A` one host,
/// and an insert that fails on the row another coordinator wrote.
#[test]
fn the_table_keeps_the_contract() {
    let subject = OnPostgres {
        database: TestDatabase::new(),
        live: Mutex::new(None),
    };
    conformance(&subject);
    subject.stop();
}

/// Proves: the file store and the table, given the same beginnings and ends, answer the same for
/// each host and the same `all`.
///
/// Catches: the two stores parting, so that a coordinator moved from files to a database (or back)
/// counts a service from another second.
#[test]
fn the_file_and_the_table_give_the_same_answers() {
    let (_db, store, table) = rows();
    let dir = scratch("unhealthy-rows-alike");
    let file = FileUnhealthy::new(dir.path().join("desired.json.unhealthy"));
    let stores: [&dyn UnhealthyStore; 2] = [&table, &file];
    for held in stores {
        held.begin("host-a", "js-agent", 10).expect("begun");
        held.begin("host-a", "js-agent", 20).expect("held");
        held.begin("host-b", "tierstore", 30).expect("begun");
        held.begin("host-b", "js-agent", 40).expect("begun");
        held.end("host-b", "tierstore").expect("ended");
    }
    for host in ["host-a", "host-b", "host-c"] {
        assert_eq!(table.of_host(host), file.of_host(host), "{host}");
    }
    assert_eq!(table.all(), file.all());
    assert_eq!(table.all().map(|all| all.len()), Ok(2));
    store.stop();
}

/// Proves: a second past what the table's `bigint` holds is refused whole, naming it, and nothing
/// is written; a negative second written by hand fails the reads, naming the host and the service.
///
/// Catches: a second wrapped into a negative number, which would make every service unhealthy since
/// before the epoch and raise it critical at once.
#[test]
fn a_second_the_table_cannot_hold_is_refused() {
    let (db, store, unhealthy) = rows();
    assert_eq!(
        unhealthy.begin("host-a", "js-agent", u64::MAX),
        Err(format!(
            "the second {} is past what the database holds",
            u64::MAX
        ))
    );
    assert_eq!(unhealthy.all(), Ok(Since::new()));
    db.run(
        "INSERT INTO service_unhealthy (host_id, service, since_unix) \
         VALUES ('host-x', 'js-agent', -1)",
    )
    .expect("a row");
    let negative =
        "the second js-agent of host-x became unhealthy is negative in the database: -1".to_owned();
    assert_eq!(unhealthy.of_host("host-x"), Err(negative.clone()));
    assert_eq!(unhealthy.all(), Err(negative));
    store.stop();
}

/// Proves: over a store that is lost, a beginning, an end and the reads each return the store's
/// error, and the row written before stands.
///
/// Catches: a write answered as done that the table does not hold, and a read that answers no
/// unhealthy service for a store it could not read.
#[test]
fn a_lost_store_writes_and_reads_nothing() {
    let (db, store, unhealthy) = rows();
    unhealthy.begin("host-a", "js-agent", 1).expect("begun");
    store.stop();
    off_runtime(move || {
        let lost = "the writing session stopped".to_owned();
        let unread = "the reading session stopped".to_owned();
        assert_eq!(unhealthy.begin("host-a", "tierstore", 2), Err(lost.clone()));
        assert_eq!(unhealthy.end("host-a", "js-agent"), Err(lost));
        assert_eq!(unhealthy.of_host("host-a"), Err(unread.clone()));
        assert_eq!(unhealthy.all(), Err(unread));
    });
    assert_eq!(
        db.rows("SELECT count(*) FROM service_unhealthy"),
        vec![vec![Some("1".to_owned())]]
    );
}

/// Proves: the store's debug form shows no connection detail.
///
/// Catches: a debug print of the store that leaks the database's connection string.
#[test]
fn the_debug_form_shows_no_connection_detail() {
    let (_db, store, unhealthy) = rows();
    assert_eq!(format!("{unhealthy:?}"), "PgUnhealthy { .. }");
    store.stop();
}

/// Proves (B8, both ways, for `0035`): the release before (migrations `0001` to `0034`) runs on a
/// database this release migrated and holds unhealthy services, running nothing and leaving them;
/// this release, started on a database the release before migrated, runs `0035` and every later
/// migration, and makes the table empty.
///
/// Catches: a `0035` that is not `may-run`, which would turn a rollback into a restore, and a
/// table the start does not make.
#[test]
fn the_release_before_runs_on_a_database_with_0035_and_this_one_on_its() {
    let (db, store, unhealthy) = rows();
    unhealthy.begin("host-a", "js-agent", 1).expect("begun");
    store.stop();
    let ran = with_session(&db, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..34]).expect("the release before's set");
        migrate::apply(session, &before).expect("the release before is accepted")
    });
    assert_eq!(ran, Vec::<i32>::new());
    assert_eq!(
        db.rows("SELECT count(*) FROM service_unhealthy"),
        vec![vec![Some("1".to_owned())]]
    );

    let old = TestDatabase::new();
    with_session(&old, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..34]).expect("the release before's set");
        migrate::apply(session, &before).expect("the release before migrates");
    });
    assert_eq!(
        old.rows(
            "SELECT count(*) FROM pg_class WHERE relkind = 'r' AND relname = 'service_unhealthy'"
        ),
        vec![vec![Some("0".to_owned())]],
        "the release before has no such table"
    );
    let (store, _) = old.open("this release").expect("this release starts on it");
    assert_eq!(PgUnhealthy::new(store.clone()).all(), Ok(Since::new()));
    store.stop();
    assert_eq!(
        old.rows("SELECT version FROM schema_version WHERE version > 34 ORDER BY version"),
        versions_after(34),
        "0035 ran, and every later migration after it"
    );
}
