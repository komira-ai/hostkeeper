//! The hosts' capacity baselines as rows of `host_baselines` (migration `0034`;
//! `docs/design/host-health-alerts.md`, sections 4.3 and 9): the contract every store of the
//! baselines keeps, the same answers as the file store's, a row that is not a baseline refused by
//! its host, a store that is lost, and the release before beside the table. Nothing here reads a
//! clock.

use std::sync::{Arc, Mutex, PoisonError};

use super::{TestDatabase, off_runtime, versions_after, with_session};
use crate::baseline::{BaselineStore, HostBaseline};
use crate::baseline_files::FileBaselines;
use crate::baseline_store_tests::{Subject, baseline, conformance};
use crate::store::postgres::Postgres;
use crate::store::postgres::baseline_rows::PgBaselines;
use crate::store::postgres::migrate;
use crate::testutil::scratch;

/// The message of a write refused at once because the store is lost.
const WRITE_LOST: &str = "the writing session stopped";

/// The message of a read refused at once because the store is lost.
const READ_LOST: &str = "the reading session stopped";

/// A database with a store open on it, and the baselines over it.
fn rows() -> (TestDatabase, Postgres, PgBaselines) {
    let db = TestDatabase::new();
    let (store, _) = db.open("baseline-rows").expect("the store opens");
    let baselines = PgBaselines::new(store.clone());
    (db, store, baselines)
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
            .open("baseline-rows")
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
    fn live(&self) -> Arc<dyn BaselineStore> {
        let live = self
            .live
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        Arc::new(PgBaselines::new(live.unwrap_or_else(|| self.opened())))
    }

    fn restarted(&self) -> Arc<dyn BaselineStore> {
        Arc::new(PgBaselines::new(self.opened()))
    }
}

/// Proves: the table keeps the contract every store of the baselines keeps, a store started
/// again on the database included: a baseline is read back field for field, a host's key is
/// compared byte by byte, and a put replaces the row of its host alone.
///
/// Catches: a row that loses a field of the document, a key compared by a language's collation
/// that makes `host-a` and `host-A` one host, and an insert that fails on the host a coordinator
/// already holds.
#[test]
fn the_table_keeps_the_contract() {
    let subject = OnPostgres {
        database: TestDatabase::new(),
        live: Mutex::new(None),
    };
    conformance(&subject);
    subject.stop();
}

/// Proves: the file store and the table, given the same puts, answer the same `get` for each host
/// and the same `all`.
///
/// Catches: the two stores of the baselines parting, so that a coordinator moved from files to a
/// database (or back) judges a host against another baseline.
#[test]
fn the_file_and_the_table_give_the_same_answers() {
    let (_db, store, table) = rows();
    let dir = scratch("baseline-rows-alike");
    let file = FileBaselines::new(dir.path().join("desired.json.baselines"));
    let stores: [&dyn BaselineStore; 2] = [&table, &file];
    for held in stores {
        held.put("host-a", &baseline(1)).expect("written");
        held.put("host-b", &HostBaseline::default())
            .expect("written");
        held.put("host-a", &baseline(2)).expect("replaced");
    }
    for host in ["host-a", "host-b", "host-c"] {
        assert_eq!(table.get(host), file.get(host), "{host}");
    }
    assert_eq!(table.all(), file.all());
    assert_eq!(table.all().map(|hosts| hosts.len()), Ok(2));
    store.stop();
}

/// Proves: a row another coordinator wrote is read, and a put of this one replaces it whole: the
/// table holds one row per host, holding the last document written.
///
/// Catches: an insert that fails on the host's row another coordinator made, which would stop a
/// second coordinator's judging, and one that keeps the first document.
#[test]
fn a_row_another_coordinator_wrote_is_replaced_by_a_put() {
    let (db, store, baselines) = rows();
    PgBaselines::new(store.clone())
        .put("host-a", &baseline(1))
        .expect("the other coordinator's write");
    assert_eq!(baselines.get("host-a"), Ok(Some(baseline(1))));
    baselines.put("host-a", &baseline(2)).expect("replaced");
    assert_eq!(baselines.get("host-a"), Ok(Some(baseline(2))));
    assert_eq!(
        db.rows("SELECT host_id FROM host_baselines"),
        vec![vec![Some("host-a".to_owned())]]
    );
    store.stop();
}

/// Proves: a row whose document is not a baseline, written by hand, fails `get` and `all` with a
/// message naming the host, and `get` of another host is not affected; a document with only some
/// of the fields is read with the rest at their defaults.
///
/// Catches: a damaged row read as no baseline, which the next judging would write over, and a
/// document with a missing field that is refused, which a later release's rows would meet.
#[test]
fn a_row_that_is_not_a_baseline_is_refused_naming_its_host() {
    let (db, store, baselines) = rows();
    db.run("INSERT INTO host_baselines (host_id, doc) VALUES ('host-x', 'not json')")
        .expect("a row");
    let why = baselines.get("host-x").expect_err("not a baseline");
    assert!(
        why.starts_with("the baseline of host-x in the database is not a baseline: "),
        "{why}"
    );
    let why = baselines.all().expect_err("not a baseline");
    assert!(
        why.starts_with("the baseline of host-x in the database is not a baseline: "),
        "{why}"
    );
    assert_eq!(baselines.get("host-y"), Ok(None));

    db.run("UPDATE host_baselines SET doc = '{\"boot_id\": \"b1\", \"later\": 1}'")
        .expect("a row of a later release");
    assert_eq!(
        baselines.get("host-x"),
        Ok(Some(HostBaseline {
            boot_id: "b1".to_owned(),
            ..HostBaseline::default()
        }))
    );
    store.stop();
}

/// Proves: over a store that is lost, a put, a get and an all each return the store's error, and
/// the row written before stands.
///
/// Catches: a put answered as written that the table does not hold (the host would be judged
/// against the old baseline for ever), and a read that answers no baseline for a store it could
/// not read.
#[test]
fn a_lost_store_writes_and_reads_nothing() {
    let (db, store, baselines) = rows();
    baselines.put("host-a", &baseline(1)).expect("written");
    store.stop();
    off_runtime(move || {
        assert_eq!(
            baselines.put("host-a", &baseline(2)),
            Err(WRITE_LOST.to_owned())
        );
        assert_eq!(baselines.get("host-a"), Err(READ_LOST.to_owned()));
        assert_eq!(baselines.all(), Err(READ_LOST.to_owned()));
    });
    assert_eq!(
        db.rows("SELECT count(*) FROM host_baselines"),
        vec![vec![Some("1".to_owned())]]
    );
}

/// Proves: the baselines' debug form shows no connection detail.
///
/// Catches: a debug print of the store that leaks the database's connection string.
#[test]
fn the_debug_form_shows_no_connection_detail() {
    let (_db, store, baselines) = rows();
    assert_eq!(format!("{baselines:?}"), "PgBaselines { .. }");
    store.stop();
}

/// Proves (B8, both ways, for `0034`): the release before (migrations `0001` to `0033`) runs on a
/// database this release migrated and holds baselines, running nothing and leaving them; this
/// release, started on a database the release before migrated, runs `0034` and every later
/// migration, and makes the table empty.
///
/// Catches: a `0034` that is not `may-run`, which would turn a rollback into a restore, and a
/// table the start does not make.
#[test]
fn the_release_before_runs_on_a_database_with_0034_and_this_one_on_its() {
    let (db, store, baselines) = rows();
    baselines.put("host-a", &baseline(1)).expect("written");
    store.stop();
    let ran = with_session(&db, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..33]).expect("the release before's set");
        migrate::apply(session, &before).expect("the release before is accepted")
    });
    assert_eq!(ran, Vec::<i32>::new());
    assert_eq!(
        db.rows("SELECT count(*) FROM host_baselines"),
        vec![vec![Some("1".to_owned())]]
    );

    let old = TestDatabase::new();
    with_session(&old, |session| {
        let before = migrate::checked(&migrate::SHIPPED[..33]).expect("the release before's set");
        migrate::apply(session, &before).expect("the release before migrates");
    });
    assert_eq!(
        old.rows(
            "SELECT count(*) FROM pg_class WHERE relkind = 'r' AND relname = 'host_baselines'"
        ),
        vec![vec![Some("0".to_owned())]],
        "the release before has no such table"
    );
    let (store, _) = old.open("this release").expect("this release starts on it");
    assert_eq!(
        PgBaselines::new(store.clone()).all(),
        Ok(Default::default())
    );
    store.stop();
    assert_eq!(
        old.rows("SELECT version FROM schema_version WHERE version > 33 ORDER BY version"),
        versions_after(33),
        "0034 ran, and every later migration after it"
    );
}
