//! The rows the Mojo port of this store (`src/hostkeeper_coordinator_store`, its test
//! `test_pg_golden`) reads and writes in its tests: what the state tables hold after one fixed
//! commit sequence, as the SQL that puts it back, in `tests/fixtures/postgres_rows/rows.sql` (the
//! golden).
//!
//! The sequence goes through [`Backend::commit`] on a fresh database: the desired state of
//! `desired_with_release("2.0", 'c')`; the operations state of `rich_ops()` with the audit lines 1
//! to 3; the verdicts of `rich_verdicts()`; the accounts of `rich_accounts()`; the layout of
//! `rich_layout()`; then one spend of the id `j1` until 200 at 100.
//!
//! The golden is [`DUMP`], which the server itself writes: one query for each table, each row one
//! statement, the tables in the order of the list (a table a foreign key points at first), the rows
//! of a table in the byte order of their statements, a jsonb as its text. The Mojo test runs the
//! same texts on its own server, so rows its store wrote compare equal to the golden only when they
//! are the same bytes; both sides also load the golden into a migrated database and read it back.
//!
//! Left out, because the rows hold a random value, a clock reading or nothing the sequence wrote:
//! `lease` (the epoch and the holder), `instances` (a uuid and times), `tx_ledger` (a uuid and the
//! commit time), `schema_version` (the migrations' time), the column `set_seq` of `desired` (a
//! database sequence, which a start numbers again), `lab_placements` (the layout places every
//! subject on a sled, so the table stays empty), and the tables the migrations seed and the
//! sequence does not touch (`cluster_quiet`, `enrollment_serial`, `login_gate`, `rollout_gate`).

use super::{TestDatabase, with_session};
use crate::accounts::Accounts;
use crate::audit_file::{AuditLine, Logged};
use crate::desired;
use crate::layout::Layout;
use crate::ops::OpsState;
use crate::store::conformance_tests::{
    desired_with_release, lines, normal, rich_accounts, rich_layout, rich_ops, rich_verdicts,
};
use crate::store::postgres::migrate;
use crate::store::{Backend, Commit};
use crate::verdict_file;

/// The golden: the SQL that puts the sequence's rows back.
const GOLDEN: &str = include_str!("../../../../tests/fixtures/postgres_rows/rows.sql");

/// The dump, one query for each table, each row one statement. The Mojo test runs these texts.
const DUMP: [&str; 33] = [
    "SELECT s FROM (SELECT format('INSERT INTO api_tokens (name, record) VALUES \
     (%L, %L);', name, record) AS s FROM api_tokens) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO assignments (service, scope, \
     target, entry) VALUES (%L, %L, %L, %L);', service, scope, target, entry) AS \
     s FROM assignments) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO audit (seq, at_unix, by_name, \
     action, service, node_id, reason, host_group, api_token) VALUES (%L, %L, %L, \
     %L, %L, %L, %L, %L, %L);', seq, at_unix, by_name, action, service, node_id, \
     reason, host_group, api_token) AS s FROM audit) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('UPDATE audit_counter SET next = %L WHERE id = \
     1;', next) AS s FROM audit_counter) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO bad_versions (service, version, \
     by_force, position) VALUES (%L, %L, %L, %L);', service, version, by_force, \
     position) AS s FROM bad_versions) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO desired (service, version, \
     max_updating, min_up, release_digest, release_index, generation, write_id, \
     replaced_version, replaced_min_up, set_for) VALUES (%L, %L, %L, %L, %L, %L, \
     %L, %L, %L, %L, %L);', service, version, max_updating, min_up, \
     release_digest, release_index, generation, write_id, replaced_version, \
     replaced_min_up, set_for) AS s FROM desired) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO desired_digests (service, version, \
     release) VALUES (%L, %L, %L);', service, version, release) AS s FROM \
     desired_digests) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO exclusions (service, node_id, \
     reason, position) VALUES (%L, %L, %L, %L);', service, node_id, reason, \
     position) AS s FROM exclusions) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO failure_acks (service, node_id, \
     report, position) VALUES (%L, %L, %L, %L);', service, node_id, report, \
     position) AS s FROM failure_acks) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO halt_reports (service, node_id, \
     kind, target, report, position) VALUES (%L, %L, %L, %L, %L, %L);', service, \
     node_id, kind, target, report, position) AS s FROM halt_reports) AS q ORDER \
     BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO halts (service, node_id, \
     check_name, target, origin, report) VALUES (%L, %L, %L, %L, %L, %L);', \
     service, node_id, check_name, target, origin, report) AS s FROM halts) AS q \
     ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO holds (service, scope, target, \
     reason, by_name, at_unix, position) VALUES (%L, %L, %L, %L, %L, %L, %L);', \
     service, scope, target, reason, by_name, at_unix, position) AS s FROM holds) \
     AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO host_labels (node_id, key, value) \
     VALUES (%L, %L, %L);', node_id, key, value) AS s FROM host_labels) AS q \
     ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO inventory (host_id, role, \
     data_macs, bmc_mac, serial, notes, platform, by_name, at_unix, position, \
     approve_until_unix, used_request_id, used_unix, host_group) VALUES (%L, %L, \
     %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', host_id, role, data_macs, \
     bmc_mac, serial, notes, platform, by_name, at_unix, position, \
     approve_until_unix, used_request_id, used_unix, host_group) AS s FROM \
     inventory) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_cluster (id, record) VALUES \
     (%L, %L);', id, record) AS s FROM lab_cluster) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_devices (id, record) VALUES \
     (%L, %L);', id, record) AS s FROM lab_devices) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_racks (id, record) VALUES (%L, \
     %L);', id, record) AS s FROM lab_racks) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_rows (id, record) VALUES (%L, \
     %L);', id, record) AS s FROM lab_rows) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_sled_items (subject, record) \
     VALUES (%L, %L);', subject, record) AS s FROM lab_sled_items) AS q ORDER BY \
     s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO lab_sleds (id, record) VALUES (%L, \
     %L);', id, record) AS s FROM lab_sleds) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO maintenance_runs (run_id, kinds, \
     host_ids, host_group, window_start_unix, window_end_unix, batch, \
     drain_deadline_secs, take_last_host, reason, by_name, scheduled_unix, \
     cancelled_unix, position, xcode_sha256) VALUES (%L, %L, %L, %L, %L, %L, %L, \
     %L, %L, %L, %L, %L, %L, %L, %L);', run_id, kinds, host_ids, host_group, \
     window_start_unix, window_end_unix, batch, drain_deadline_secs, \
     take_last_host, reason, by_name, scheduled_unix, cancelled_unix, position, \
     xcode_sha256) AS s FROM maintenance_runs) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO maintenance_hosts (run_id, \
     host_id, host_group, step, since_unix, kinds, applied, skipped_because, \
     reason, position, offered_again, baked_beats, queued, order_try) VALUES (%L, \
     %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', run_id, host_id, \
     host_group, step, since_unix, kinds, applied, skipped_because, reason, \
     position, offered_again, baked_beats, queued, order_try) AS s FROM \
     maintenance_hosts) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO min_versions (service, scope, \
     target, version) VALUES (%L, %L, %L, %L);', service, scope, target, version) \
     AS s FROM min_versions) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO releases (service, version, \
     targets, release_index_digest) VALUES (%L, %L, %L, %L);', service, version, \
     targets, release_index_digest) AS s FROM releases) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO rollouts (service, version, \
     entered, paused_by, paused_reason) VALUES (%L, %L, %L, %L, %L);', service, \
     version, entered, paused_by, paused_reason) AS s FROM rollouts) AS q ORDER \
     BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO rollout_done (service, node_id) \
     VALUES (%L, %L);', service, node_id) AS s FROM rollout_done) AS q ORDER BY s \
     COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO services (service, last_good, \
     halt_generation, force_generation, uninstall_generation, force, repository, \
     trusted_publishers) VALUES (%L, %L, %L, %L, %L, %L, %L, %L);', service, \
     last_good, halt_generation, force_generation, uninstall_generation, force, \
     repository, trusted_publishers) AS s FROM services) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO spent_tokens (jti, until_unix) \
     VALUES (%L, %L);', jti, until_unix) AS s FROM spent_tokens) AS q ORDER BY s \
     COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('UPDATE state_versions SET version = %L WHERE \
     part = %L;', version, part) AS s FROM state_versions) AS q ORDER BY s \
     COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO uninstall_intents (service, \
     node_id, generation) VALUES (%L, %L, %L);', service, node_id, generation) AS \
     s FROM uninstall_intents) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO users (name, record) VALUES (%L, \
     %L);', name, record) AS s FROM users) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO verdict_counted (service, \
     position, node_id, report) VALUES (%L, %L, %L, %L);', service, position, \
     node_id, report) AS s FROM verdict_counted) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO verdict_standing (service, \
     node_id, report) VALUES (%L, %L, %L);', service, node_id, report) AS s FROM \
     verdict_standing) AS q ORDER BY s COLLATE ucs_basic",
];

/// What the sequence commits: the states the builders give.
struct Held {
    desired: desired::Held,
    ops: OpsState,
    verdicts: verdict_file::Held,
    accounts: Accounts,
    layout: Layout,
    audit: Vec<AuditLine>,
}

fn held() -> Held {
    let audit = lines(1, 3);
    let mut ops = rich_ops();
    ops.audit = audit
        .iter()
        .map(|line| line.clone().into_logged().entry)
        .collect();
    Held {
        desired: desired_with_release("2.0", 'c'),
        ops,
        verdicts: rich_verdicts(),
        accounts: rich_accounts(),
        layout: rich_layout(),
        audit,
    }
}

/// Runs the sequence on `store`.
fn write(store: &impl Backend, held: &Held) {
    let commit = |change: Commit<'_>| store.commit(&change).expect("the commit is taken");
    commit(Commit {
        desired: Some((&desired::Held::default(), &held.desired)),
        ..Commit::default()
    });
    commit(Commit {
        ops: Some((&OpsState::default(), &held.ops)),
        audit: &held.audit,
        ..Commit::default()
    });
    commit(Commit {
        verdicts: Some((&verdict_file::Held::default(), &held.verdicts)),
        ..Commit::default()
    });
    commit(Commit {
        accounts: Some((&Accounts::default(), &held.accounts)),
        ..Commit::default()
    });
    commit(Commit {
        layout: Some((&Layout::default(), &held.layout)),
        ..Commit::default()
    });
    store.spend("j1", 200, 100).expect("the id is spent");
}

/// What the tables of `db` hold, as the SQL that puts it back.
fn dump(db: &TestDatabase) -> String {
    let mut text = String::new();
    for query in DUMP {
        for row in db.rows(query) {
            text.push_str(row[0].as_deref().unwrap_or_default());
            text.push('\n');
        }
    }
    text
}

// Catches a change of the rows the store writes (a column's text, the rules of a part's version,
// the audit lines, the spent id) that leaves the golden behind: the Mojo port reads the golden and
// writes rows that must dump as it, so the golden must be replaced in the same change.
#[test]
fn the_golden_rows_are_what_the_rust_store_writes() {
    let db = TestDatabase::new();
    let (store, _) = db.open("golden").expect("the store opens");
    write(&store, &held());
    store.stop();
    let got = dump(&db);
    assert!(
        got == GOLDEN,
        "tests/fixtures/postgres_rows/rows.sql is not what the store writes.\n\
         golden:\n{GOLDEN}\nwritten (replace the golden with this):\n{got}"
    );
}

// Catches a reader of the store that no longer reads the rows of the golden as the states, audit
// lines and spent id the builders give: the Mojo test loads the same rows and asserts the same.
#[test]
fn the_golden_rows_load_into_the_rust_store() {
    let db = TestDatabase::new();
    with_session(&db, |session| {
        let all = migrate::checked(&migrate::SHIPPED).expect("the shipped migrations");
        migrate::apply(session, &all).expect("the database migrates");
    });
    db.run(GOLDEN).expect("the golden rows load");
    assert_eq!(dump(&db), GOLDEN, "the loaded rows dump as the golden");
    let (store, _) = db.open("golden").expect("the store opens");
    let held = held();
    let back = store.load().expect("the state loads").alike();
    assert_eq!(back.desired, held.desired, "the desired state");
    assert_eq!(
        normal(back.ops),
        normal(held.ops.clone()),
        "the operations state"
    );
    assert_eq!(back.verdicts, held.verdicts, "the verdicts");
    assert_eq!(back.accounts, held.accounts, "the accounts");
    assert_eq!(back.layout, held.layout, "the layout");
    assert_eq!(back.spent, [("j1".to_owned(), 200)], "the spent id");
    let mut seen: Vec<Logged> = Vec::new();
    store
        .audit_each(&mut |logged| seen.push(logged))
        .expect("the audit lines are read");
    let want: Vec<Logged> = held.audit.into_iter().map(AuditLine::into_logged).collect();
    assert_eq!(seen, want, "the audit lines");
    store.stop();
}
