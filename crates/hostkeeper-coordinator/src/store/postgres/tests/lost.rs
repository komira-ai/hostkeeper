//! A lost writing session, its revival, and what a commit of unknown outcome turned out to be.
//!
//! A test makes the loss by ending the store's sessions at the server (or, for a commit that is
//! in flight, a fault a writer meets at its `COMMIT`), and waits for a revival by running a job
//! on every writer's own thread behind it: the revival runs there, so the job returns after it.

use super::{TestDatabase, admin, off_runtime};
use crate::store::conformance_tests::{lines, rich_ops};
use crate::store::postgres::Postgres;
use crate::store::postgres::writer::{Fault, WriteFail};
use crate::store::{Backend, BackendError, Commit, Health};

const LOST: &str = "database:database: the database session is lost";

/// Waits for the jobs handed to every writer so far, a revival among them.
fn settle(store: &Postgres) {
    store.settle().expect("the writers run");
}

/// The database's clock now, in seconds.
fn database_now(db: &TestDatabase) -> i64 {
    db.rows("SELECT extract(epoch FROM now())::bigint")[0][0]
        .as_deref()
        .and_then(|now| now.parse().ok())
        .expect("the database's clock")
}

/// Makes a writer of `store` lose its session while the `COMMIT` of transaction `id`, begun at
/// `begun`, was in flight.
fn lose_unknown(store: &Postgres, id: &str, begun: i64) {
    let id = id.to_owned();
    store
        .on_writer(move |w| w.lose_unknown(&id, begun))
        .expect("the writer runs");
}

fn line(store: &Postgres, seq: u64) -> Result<(), BackendError> {
    store.commit(&Commit {
        audit: &lines(seq, seq),
        ..Commit::default()
    })
}

fn seqs(db: &TestDatabase) -> Vec<String> {
    db.rows("SELECT seq FROM audit ORDER BY seq")
        .into_iter()
        .flatten()
        .flatten()
        .collect()
}

/// Proves: after the store's sessions are ended and cannot be opened again (another session holds
/// the coordinator's lock exclusively) every write is refused at once as lost (a commit, a spend,
/// a load), the store says it is lost, a revival that the lock still stops changes nothing, one
/// after the lock is free opens the session again, and writes go on, nothing written meanwhile;
/// each commit made one row of the ledger.
///
/// Catches: a write that waits on a dead session, a revival that is never asked for, and a store
/// that comes back on another epoch.
#[test]
fn a_lost_session_is_revived() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("lost").expect("the store opens");
    line(&store, 1).expect("a commit while up");
    assert_eq!(store.health(), Health::Up);
    store.revive();
    settle(&store);
    assert_eq!(
        store.health(),
        Health::Up,
        "a revival of a session that is up does nothing"
    );

    let cut = db.cut();
    assert!(
        line(&store, 2).is_err(),
        "the commit finds the session gone"
    );
    assert_eq!(store.health(), Health::Lost);
    assert_eq!(line(&store, 3).expect_err("lost").to_string(), LOST);
    assert_eq!(store.load().expect_err("lost").to_string(), LOST);
    assert_eq!(store.spend("j", 10, 1).expect_err("lost").to_string(), LOST);
    assert_eq!(seqs(&db), vec!["1"]);
    assert!(!store.unsettled());

    let epoch = store.epoch();
    store.revive();
    settle(&store);
    assert_eq!(
        store.health(),
        Health::Lost,
        "a revival cannot open the session while the lock is held"
    );
    cut.heal();
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    assert_eq!(store.epoch(), epoch);
    line(&store, 4).expect("a commit once revived");
    assert_eq!(seqs(&db), vec!["1", "4"]);
    assert_eq!(store.last_seq(), 4);
    assert!(store.take_landings().is_empty());
    assert!(super::logged("store_unreachable"));
    assert!(super::logged("the database session is back"));
    assert_eq!(
        db.rows("SELECT count(*) FROM tx_ledger"),
        vec![vec![Some("2".to_owned())]],
        "each commit that landed made a row of the ledger, the refused ones none"
    );
}

/// Proves: a write that finds its writer's session ended is told it is lost, and the writer opens
/// a session again on its own thread at once: the store stays up with no revival, the next write
/// lands, and the refused one wrote nothing.
///
/// Catches: a store that stays lost until a revival after one write met a dead session, so every
/// write behind it is refused although the database is there.
#[test]
fn a_write_that_finds_the_session_gone_is_the_only_one_that_fails() {
    super::logging();
    let db = TestDatabase::new();
    // One writer, so the write after the failed one runs on the session the failure opened.
    let (store, _) = db
        .open_options(&super::pooled(1), "reopened")
        .expect("the store opens");
    line(&store, 1).expect("a commit while up");
    db.end_sessions();
    let failed = store
        .write(|tx| tx.execute("SELECT 1", &[]))
        .expect_err("the write finds the session gone");
    assert!(matches!(failed, WriteFail::Lost(_)), "{failed:?}");
    assert_eq!(store.health(), Health::Up);
    assert!(super::logged(
        "the database session was lost and is open again: only the write that found it gone failed"
    ));
    line(&store, 2).expect("the next write lands");
    assert_eq!(store.health(), Health::Up);
    assert_eq!(seqs(&db), vec!["1", "2"]);
    assert!(!store.unsettled());
}

/// Proves: a write that finds its session gone while the database takes no connections is told
/// it is lost, its writer cannot open the session again and says why (the database's refusal),
/// and the store is lost; once the database takes connections again, a revival brings it up and
/// the next write lands.
///
/// Catches: a writer that keeps a session it could not open again, so the store says it is up
/// while every write on it fails, and one that says nothing of why the session is not back.
#[test]
fn a_session_that_cannot_be_opened_again_at_once_leaves_the_store_lost() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db
        .open_options(&super::pooled(1), "refused-again")
        .expect("the store opens");
    let name = db.name().to_owned();
    let alter = move |sql: String| {
        off_runtime(move || {
            admin(None)
                .batch_execute(&sql)
                .expect("the setting changes")
        });
    };
    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS false"));
    db.end_sessions();

    let failed = store
        .write(|tx| tx.execute("SELECT 1", &[]))
        .expect_err("the write finds the session gone");
    assert!(matches!(failed, WriteFail::Lost(_)), "{failed:?}");
    assert_eq!(store.health(), Health::Lost);
    assert!(super::logged("; opened again: "));

    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS true"));
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    line(&store, 1).expect("a commit once revived");
    assert_eq!(seqs(&db), vec!["1"]);
}

/// Proves: a commit whose `COMMIT` landed but whose answer was lost is refused to its caller, is
/// unsettled until the revival, and is then settled as landed with its id and its audit lines,
/// taken once.
///
/// Catches: a change that is in the database but is told to the caller as not made, and then
/// forgotten.
#[test]
fn a_commit_that_landed_but_was_not_answered_is_settled_as_landed() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("landed").expect("the store opens");
    store.fault(Fault::LoseAfterCommit);
    let held = lines(1, 2);
    let before = Default::default();
    let after = rich_ops();
    let change = Commit {
        ops: Some((&before, &after)),
        audit: &held,
        ..Commit::default()
    };
    assert!(store.commit(&change).is_err());
    assert!(store.unsettled());
    assert_eq!(store.health(), Health::Lost);
    store.revive();
    settle(&store);
    assert!(!store.unsettled());
    assert_eq!(store.health(), Health::Up);
    let landing = store.take_landings().pop().expect("the commit is settled");
    assert!(landing.landed);
    assert_eq!(
        db.rows(&format!(
            "SELECT count(*) FROM tx_ledger WHERE id = '{}'",
            landing.id
        )),
        vec![vec![Some("1".to_owned())]],
        "the id is the row the transaction itself inserted, and settling made no second"
    );
    assert_eq!(landing.lines().len(), 2);
    assert_eq!(seqs(&db), vec!["1", "2"]);
    assert_eq!(
        db.rows("SELECT service FROM services ORDER BY service"),
        vec![vec![Some("kbf".to_owned())]]
    );
    assert!(store.take_landings().is_empty(), "a landing is taken once");
}

/// Proves: a commit that was lost before it landed (the session ended while its `COMMIT` ran) is
/// settled as not landed: nothing of it is in the database, and its audit lines are not given back.
///
/// Catches: a change taken into memory that the database does not hold.
#[test]
fn a_commit_that_did_not_land_is_settled_as_not_landed() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("not-landed").expect("the store opens");
    db.run(
        "CREATE FUNCTION test_die() RETURNS trigger LANGUAGE plpgsql AS $$ \
         BEGIN PERFORM pg_terminate_backend(pg_backend_pid(), 60000); \
         RETURN NULL; END $$; \
         CREATE CONSTRAINT TRIGGER test_die AFTER INSERT ON tx_ledger DEFERRABLE INITIALLY DEFERRED \
         FOR EACH ROW EXECUTE FUNCTION test_die()",
    )
    .expect("the trigger is set");
    assert!(line(&store, 1).is_err());
    assert!(store.unsettled());
    db.run("DROP TRIGGER test_die ON tx_ledger; DROP FUNCTION test_die()")
        .expect("the trigger is dropped");
    store.revive();
    settle(&store);
    let landing = store.take_landings().pop().expect("the commit is settled");
    assert!(!landing.landed);
    assert!(landing.lines().is_empty());
    assert_eq!(seqs(&db), Vec::<String>::new());
    assert_eq!(
        db.rows(&format!(
            "SELECT count(*) FROM tx_ledger WHERE id = '{}'",
            landing.id
        )),
        vec![vec![Some("1".to_owned())]],
        "settling took the id, so the transaction can never land"
    );
    line(&store, 2).expect("a commit once revived");
    assert_eq!(seqs(&db), vec!["2"]);
}

/// Proves: a coordinator that started after this one's session was ended, and so raised the
/// epoch, does not stop it: the session the writer opened again goes on writing beside the other.
///
/// Catches: a coordinator that exits when another starts, which makes a start-first update stop
/// the instance that is still serving.
#[test]
fn a_store_whose_epoch_was_raised_meanwhile_is_revived() {
    super::logging();
    let db = TestDatabase::new();
    // One writer, so the commit after the failed one runs on the session opened again.
    let (store, _) = db
        .open_options(&super::pooled(1), "first")
        .expect("the store opens");
    let epoch = store.epoch().expect("an epoch");
    db.end_sessions();
    assert!(line(&store, 1).is_err());
    assert_eq!(store.health(), Health::Up);
    let (other, _) = db.open("other").expect("another coordinator starts");
    assert_eq!(other.epoch(), Some(epoch + 1));
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    line(&store, 2).expect("a commit after the other started");
    line(&other, 3).expect("a commit of the other");
    assert_eq!(seqs(&db), vec!["2", "3"]);
}

/// A commit of unknown outcome of `id`, settled at a revival while another session's transaction
/// that inserted `id` is still in progress; that session then commits when `commit`, else rolls
/// back. Answers whether the settle found it landed. The revival waits for the other transaction
/// at the unique index, and the test ends it when it sees the revival wait, not after a time.
fn settled_behind_a_transaction_in_progress(commit: bool) -> bool {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("behind").expect("the store opens");
    let mut other = db.client();
    let id: String = other
        .query_one("SELECT gen_random_uuid()::text", &[])
        .expect("an id")
        .get(0);
    other
        .batch_execute(&format!(
            "BEGIN; INSERT INTO hostkeeper.tx_ledger (id, at_unix) VALUES ('{id}', 1)"
        ))
        .expect("the transaction is in progress");
    lose_unknown(&store, &id, database_now(&db));
    store.revive();
    let name = db.name().to_owned();
    let mut watcher = db.client();
    let mut seen = false;
    for _ in 0..200_000 {
        let waiting: i64 = watcher
            .query_one(
                "SELECT count(*) FROM pg_stat_activity \
                 WHERE datname = $1 AND wait_event_type = 'Lock' \
                 AND query LIKE 'INSERT INTO tx_ledger%'",
                &[&name],
            )
            .expect("the activity")
            .get(0);
        if waiting > 0 {
            seen = true;
            break;
        }
        std::thread::yield_now();
    }
    assert!(
        seen,
        "the revival never waited for the transaction in progress"
    );
    other
        .batch_execute(if commit { "COMMIT" } else { "ROLLBACK" })
        .expect("the transaction ends");
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    let landing = store.take_landings().pop().expect("the commit is settled");
    assert_eq!(landing.id, id);
    landing.landed
}

/// Proves: a commit of unknown outcome whose transaction is still in progress on another session
/// when the revival looks is settled as landed once that transaction commits: the revival waits
/// for it instead of reading the ledger before it is there.
///
/// Catches: a settle by a plain read of the ledger, which finds nothing while the first backend is
/// still finishing its `COMMIT`, calls the commit lost, and lets a second coordinator redo it.
#[test]
fn a_settle_waits_for_the_transaction_in_progress_and_finds_it_landed() {
    assert!(settled_behind_a_transaction_in_progress(true));
}

/// Proves: the same wait, with the other transaction rolled back, settles the commit as not
/// landed.
///
/// Catches: a settle that calls a rolled-back transaction landed.
#[test]
fn a_settle_behind_a_transaction_that_rolls_back_finds_it_not_landed() {
    assert!(!settled_behind_a_transaction_in_progress(false));
}

/// Proves: a commit of unknown outcome that began longer ago than the ledger keeps its rows, and
/// whose row is gone, is not settled as not landed (the purge may have removed the row of a commit
/// that landed): the store stays lost with the commit unsettled and no row is made for it; and the
/// same old commit whose row is still there is settled as landed.
///
/// Catches: a settle that reads a purged row as "never landed", so a landed change is never taken
/// into memory and its pending change is committed twice.
#[test]
fn a_commit_older_than_the_ledger_keeps_is_not_settled_as_not_landed() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("old").expect("the store opens");
    let id = "00000000-0000-0000-0000-0000000000aa";
    lose_unknown(&store, id, 1);
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Lost);
    assert!(store.unsettled(), "the commit stays unsettled");
    assert!(store.take_landings().is_empty());
    assert_eq!(
        db.rows(&format!("SELECT count(*) FROM tx_ledger WHERE id = '{id}'")),
        vec![vec![Some("0".to_owned())]],
        "no row is made for a commit that may have landed"
    );
    db.run(&format!(
        "INSERT INTO tx_ledger (id, at_unix) VALUES ('{id}', 1)"
    ))
    .expect("the row is there");
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    let landing = store.take_landings().pop().expect("the commit is settled");
    assert!(landing.landed, "a row that is there is an answer");
}

/// Proves: a revival that finds the lock held exclusively by another session, or the database
/// unreachable, or refusing the session, or the ledger unwritable, leaves the store lost and tries
/// again at the next heartbeat; once the cause is gone the store is up again.
///
/// Catches: a store that gives up after one failed revival, or that comes up without the lock.
#[test]
fn a_revival_that_cannot_be_made_is_tried_again() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("again").expect("the store opens");
    // The sessions end and another session holds the lock, so the store is lost.
    let cut = db.cut();
    assert!(line(&store, 1).is_err());
    assert_eq!(store.health(), Health::Lost);
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Lost);
    cut.heal();

    // The database does not take connections.
    let name = db.name().to_owned();
    let alter = move |sql: String| {
        off_runtime(move || {
            admin(None)
                .batch_execute(&sql)
                .expect("the setting changes")
        });
    };
    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS false"));
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Lost);
    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS true"));

    // The database no longer makes commits durable.
    alter(format!(
        "ALTER DATABASE \"{name}\" SET synchronous_commit = off"
    ));
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Lost);
    alter(format!(
        "ALTER DATABASE \"{name}\" RESET synchronous_commit"
    ));

    // The ledger cannot be written, and a commit waits to be settled in it.
    lose_unknown(
        &store,
        "00000000-0000-0000-0000-000000000001",
        database_now(&db),
    );
    db.run("ALTER TABLE tx_ledger RENAME TO tx_ledger_away")
        .expect("the table is moved");
    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Lost);
    assert!(store.unsettled(), "the commit stays to be settled");
    db.run("ALTER TABLE tx_ledger_away RENAME TO tx_ledger")
        .expect("the table is back");

    store.revive();
    settle(&store);
    assert_eq!(store.health(), Health::Up);
    let landing = store.take_landings().pop().expect("the commit is settled");
    assert!(!landing.landed, "no transaction of that id ever began");
    line(&store, 2).expect("a commit once revived");
}

/// Proves: a statement the server refuses (a body that fails, a deferred check that fails at the
/// `COMMIT`) is a refusal that keeps the session and writes nothing, and a transaction answers
/// what its body reads.
///
/// Catches: a refused statement that loses the session, or leaves half a transaction.
#[test]
fn a_refused_statement_keeps_the_session_and_writes_nothing() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("refused").expect("the store opens");
    let failed = store
        .write(|tx| tx.execute("INSERT INTO no_such_table VALUES (1)", &[]))
        .expect_err("the statement is refused");
    assert!(matches!(failed, WriteFail::Refused(_)));
    assert_eq!(
        failed.why(),
        "ERROR: relation \"no_such_table\" does not exist (SQLSTATE 42P01)"
    );
    let deferred = store
        .write(|tx| {
            tx.execute(
                "INSERT INTO enrollment_issued \
                 (request_id, round, serial, host_id, not_after, certificate_der) \
                 VALUES ('\\x01', 1, 1, 'h', 1, '\\x02')",
                &[],
            )
        })
        .expect_err("the commit is refused");
    assert!(matches!(deferred, WriteFail::Refused(_)));
    assert!(
        deferred
            .why()
            .starts_with("ERROR: insert or update on table \"enrollment_issued\"")
    );
    assert_eq!(store.health(), Health::Up);
    let answer = store
        .write(|tx| {
            tx.query_one("SELECT 1", &[])?;
            let row = tx.query_one("SELECT 7::int", &[])?;
            Ok(row.get::<_, i32>(0))
        })
        .expect("a transaction reads");
    assert_eq!(answer, 7);
    assert_eq!(
        db.rows("SELECT count(*) FROM enrollment_issued"),
        vec![vec![Some("0".to_owned())]]
    );
    assert!(store.statements() > 0);
}

/// Proves: a writer whose session is gone answers a transaction handed to it as lost, and a store
/// that is stopped answers every call that its sessions stopped, without a panic.
///
/// Catches: a call on a stopped store that waits for ever or panics.
#[test]
fn a_stopped_store_answers_that_its_sessions_stopped() {
    super::logging();
    let db = TestDatabase::new();
    // One writer, so the one a call takes is the one the failed commit lost.
    let (store, _) = db
        .open_options(&super::pooled(1), "stopped")
        .expect("the store opens");
    let cut = db.cut();
    assert!(line(&store, 1).is_err());
    let direct = store
        .on_writer(|w| w.transact(None, |_| Ok(())))
        .expect("the writer runs");
    assert_eq!(
        direct.expect_err("no session").why(),
        "the database session is lost"
    );
    assert!(
        store
            .on_writer(|w| w.session().is_none())
            .expect("the writer")
    );
    // The second store takes the lock, which the cut holds.
    cut.heal();

    let (second, _) = {
        store.stop();
        db.open("second").expect("the second opens")
    };
    second.stop();
    let failed = second.write(|_| Ok(())).expect_err("stopped");
    assert_eq!(failed.why(), "the writing session stopped");
    assert_eq!(
        crate::store::Backend::health(&second),
        crate::store::Health::Lost,
        "a store whose writer is gone is lost, and its alert stands"
    );
    assert_eq!(
        second.read(|_| Ok(())).expect_err("stopped"),
        "the reading session stopped"
    );
    assert_eq!(
        second.load().expect_err("stopped").to_string(),
        "database:database: the writing session stopped"
    );
    assert!(second.on_writer(|_| ()).is_none());
    second.stop();
}

/// Proves: the reading session is made when a read first needs it, is dropped when a read finds
/// it gone and made again by the next read, and a read that cannot connect says why in the
/// server's words.
///
/// Catches: a reader that stays dead after one lost connection.
#[test]
fn the_reading_session_is_made_again_after_it_is_lost() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("reader").expect("the store opens");
    let one = |store: &Postgres| {
        store.read(|session| Ok(session.query_one("SELECT 1::int", &[])?.get::<_, i32>(0)))
    };
    assert_eq!(one(&store), Ok(1));
    db.end_sessions();
    // The writer is gone too; the reader finds out at its next read.
    assert!(one(&store).is_err());
    assert_eq!(one(&store), Ok(1));

    db.end_sessions();
    assert!(one(&store).is_err());
    let name = db.name().to_owned();
    let alter = move |sql: String| {
        off_runtime(move || {
            admin(None)
                .batch_execute(&sql)
                .expect("the setting changes")
        });
    };
    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS false"));
    let refused = one(&store).expect_err("no connection");
    assert!(refused.starts_with("FATAL: "), "{refused}");
    alter(format!("ALTER DATABASE \"{name}\" ALLOW_CONNECTIONS true"));
    alter(format!(
        "ALTER DATABASE \"{name}\" SET synchronous_commit = off"
    ));
    assert_eq!(
        one(&store).expect_err("not durable"),
        "the database has synchronous_commit off; the coordinator acknowledges what is committed, so a commit must be on disk when it returns"
    );
    alter(format!(
        "ALTER DATABASE \"{name}\" RESET synchronous_commit"
    ));
    assert_eq!(one(&store), Ok(1));
}

/// Proves: a session lost while a refused statement is rolled back is lost, not refused: the
/// caller is told it is lost, the writer opens the session again at once so the store stays up,
/// and the next write lands.
///
/// Catches: a refusal that keeps a session the server has already ended.
#[test]
fn a_session_lost_in_a_rollback_is_lost() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("rollback").expect("the store opens");
    // A statement is refused with a plain error, and the server ends the session before the
    // rollback that follows: the server is asked to end it, and to answer when it has.
    let failed = store
        .write(|tx| {
            let pid: i32 = tx.query_one("SELECT pg_backend_pid()", &[])?.get(0);
            let refused = tx
                .query_one("SELECT 1/0", &[])
                .expect_err("a plain refusal");
            let ended: bool = admin(None)
                .query_one("SELECT pg_terminate_backend($1, 10000)", &[&pid])
                .expect("the session is ended")
                .get(0);
            assert!(ended);
            Err::<(), _>(refused)
        })
        .expect_err("the statement fails");
    assert!(matches!(failed, WriteFail::Lost(_)), "{failed:?}");
    assert_eq!(store.health(), Health::Up);
    line(&store, 1).expect("a commit once the session is open again");
    assert_eq!(seqs(&db), vec!["1"]);
}

/// Proves: an ordinary commit deletes the ledger's rows that began more than
/// `LEDGER_KEEP_SECS` (an hour) before it, both one long gone and one a minute past the hour,
/// and keeps a row a minute old and its own: the ledger holds exactly those two after it.
///
/// Catches: a purge that never runs, so the ledger grows with every commit, and one that deletes
/// rows still inside the hour, so a recent commit of unknown outcome is settled as not landed.
#[test]
fn a_commit_deletes_the_ledger_rows_older_than_an_hour_and_keeps_the_rest() {
    super::logging();
    let db = TestDatabase::new();
    let (store, _) = db.open("purge").expect("the store opens");
    let long_gone = "00000000-0000-0000-0000-0000000000b1";
    let past_the_hour = "00000000-0000-0000-0000-0000000000b2";
    let recent = "00000000-0000-0000-0000-0000000000b3";
    db.run(&format!(
        "DELETE FROM tx_ledger; \
         INSERT INTO tx_ledger (id, at_unix) VALUES \
         ('{long_gone}', 1), \
         ('{past_the_hour}', extract(epoch FROM now())::bigint - 3660), \
         ('{recent}', extract(epoch FROM now())::bigint - 60)"
    ))
    .expect("the ledger holds only the seeded rows");

    line(&store, 1).expect("an ordinary commit");

    let ids: Vec<Option<String>> = db
        .rows("SELECT id::text FROM tx_ledger ORDER BY at_unix, id")
        .into_iter()
        .flatten()
        .collect();
    assert_eq!(ids.len(), 2, "the recent row and the commit's own: {ids:?}");
    assert_eq!(ids[0].as_deref(), Some(recent), "the recent row is kept");
    assert!(
        ids[1]
            .as_deref()
            .is_some_and(|id| ![long_gone, past_the_hour, recent].contains(&id)),
        "the other row is the commit's own: {ids:?}"
    );
}
