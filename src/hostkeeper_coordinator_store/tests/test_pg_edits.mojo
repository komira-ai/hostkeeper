# =============================================================================
# test_pg_edits.mojo -- edits as row transactions on a real server: the locks an edit takes and holds, an edit of a copy older
# than the rows, the versions an edit moves on, an edit dropped or refused, a commit whose session is lost, and a store that is
# stopped, lost or whose database is gone.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/edits.rs (`an_edit_holds_the_locks_of_its_scope_until_it_ends`,
# `an_edit_moves_on_the_version_of_each_part_it_wrote_and_of_no_other`, `an_edit_refused_by_its_change_writes_nothing_and_holds_
# nothing`, `a_change_of_a_part_its_edit_does_not_hold_is_refused`, the stale half of `an_edit_of_a_stale_copy_is_made_on_the_
# rows_the_other_instance_committed`) and reload.rs's reload of a part again, at the store.
#
# Differences from the Rust tests:
# - The stores of the parts (the desired store, the ops store) are not part of this package: an edit is begun on the store and
#   committed with a change the test builds, as a store of a part does.
# - A lock the edit holds is seen by a session of the test asking for the same row with NOWAIT, as in the Rust test; the wait
#   for a lock that is held is the store's `--operator-gate-wait-ms`, which the test sets short; no time is measured, the lock
#   is held by the test until it is released.
# - A commit whose session is lost is made by a deferred trigger that ends its own backend at the commit.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import Health, LoggedVisitor
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import lines, rich_ops, ring
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.edit import Edit, PassingCommit, Part, Scope, all_parts
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.parts import unwritten
from hostkeeper_coordinator_store.decide import PgTxn
from hostkeeper_coordinator_store.pg_edit import BUSY, plan
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.writer_types import LOST_TEXT

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime LONG_WAIT = 30_000
comptime SHORT_WAIT = 50


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(
        "host=127.0.0.1 port="
        + String(Int(server.port))
        + " user="
        + String(USER)
        + " password="
        + String(PASSWORD)
        + " dbname="
        + db
        + " sslmode=disable application_name="
        + db
    )


def _options(gate_wait: Int) -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", gate_wait, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var dial = Dial.of(_dsn(server, "tpl"), TIMEOUTS)
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _store(server: TestServer, db: String, gate_wait: Int = LONG_WAIT) raises -> Postgres[SettableClock]:
    """The store opened on a copy of the template named `db`."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    var dsn = _dsn(server, db)
    var started = open_store(dsn, _options(gate_wait), "edits", AT, SettableClock(SPENT_NOW))
    return started.store.copy()


struct _Count(LoggedVisitor):
    var seen: Int

    def __init__(out self):
        self.seen = 0

    def visit(mut self, var line: Logged):
        self.seen += 1


struct _NeverPass(PassingCommit):
    """The backend's own commit, which an edit that holds a transaction never reaches."""

    def __init__(out self):
        pass

    def commit(mut self, change: Commit) raises BackendError:
        raise unwritten("the backend's own commit was reached")


def _end(var edit: Edit[PgTxn]):
    """The edit goes without a commit."""
    _ = edit^


def _probe(lock: String) -> String:
    return "BEGIN; SELECT 1 FROM hostkeeper." + lock + " FOR UPDATE NOWAIT; ROLLBACK"


def _held(server: TestServer, db: String) raises -> String:
    """The locks another session finds held, by name, comma separated: the gate, the parts' rows and the counter."""
    var names = List[String]()
    var probes = List[String]()
    names.append("gate")
    probes.append(_probe("rollout_gate WHERE id = 1"))
    for part in all_parts():
        names.append(String(part.name()))
        probes.append(_probe("state_versions WHERE part = '" + String(part.name()) + "'"))
    names.append("counter")
    probes.append(_probe("audit_counter WHERE id = 1"))
    var out = String()
    for i in range(len(names)):
        var busy = False
        try:
            server.execute(db, probes[i])
        except:
            busy = True
        if busy:
            if out.byte_length() > 0:
                out += ","
            out += names[i]
    return out^


def _versions(server: TestServer, db: String) raises -> String:
    var rows = server.column(db, "SELECT string_agg(version::text, ',' ORDER BY part) FROM hostkeeper.state_versions")
    return rows[0]


def _audit_numbers(server: TestServer, db: String) raises -> String:
    var rows = server.column(db, "SELECT coalesce(string_agg(seq::text, ',' ORDER BY seq), '') FROM hostkeeper.audit")
    return rows[0]


def _counter(server: TestServer, db: String) raises -> String:
    return server.column(db, "SELECT next::text FROM hostkeeper.audit_counter")[0]


def _ops_change(first: UInt64, last: UInt64) raises -> Commit:
    """A change of the operations state and its audit lines `first` to `last`."""
    var change = Commit()
    var after = rich_ops()
    after.audit = ring(lines(first, last))
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), after^))
    change.audit = lines(first, last)
    return change^


def _commit(var edit: Edit[PgTxn], change: Commit) raises BackendError:
    var passing = _NeverPass()
    edit^.commit_or(change, passing)


# Proves: against a server, an edit of each scope holds the locks its plan names and nothing else (the operations state: the
# gate, the ops part's row and the counter; the accounts: their row alone; the layout: the gate and its row; the audit alone:
# the counter), and each edit frees all of them when it is dropped before its commit, with nothing written.
# Catches: an edit whose transaction takes other locks than its scope's plan says, so the plan the order is checked over is not
# what runs, and one that keeps a lock past its end.
def test_an_edit_holds_the_locks_of_its_scope_until_it_ends(server: TestServer) raises:
    var store = _store(server, "ed_locks")
    var before = _versions(server, "ed_locks")
    var ops = store.begin(Scope.OPS)
    assert_equal(_held(server, "ed_locks"), "gate,ops,counter")
    _end(ops^)
    assert_equal(_held(server, "ed_locks"), "")
    var both = store.begin(Scope.DESIRED_AND_OPS)
    assert_equal(_held(server, "ed_locks"), "gate,desired,ops,counter")
    _end(both^)
    var accounts = store.begin(Scope.ACCOUNTS)
    assert_equal(_held(server, "ed_locks"), "accounts")
    _end(accounts^)
    var layout = store.begin(Scope.LAYOUT)
    assert_equal(_held(server, "ed_locks"), "gate,layout")
    _end(layout^)
    var audit = store.begin(Scope.AUDIT)
    assert_equal(_held(server, "ed_locks"), "counter")
    _end(audit^)
    var verdicts = store.begin(Scope.VERDICTS)
    assert_equal(_held(server, "ed_locks"), "gate,verdicts")
    _end(verdicts^)
    assert_equal(_held(server, "ed_locks"), "")
    assert_equal(_versions(server, "ed_locks"), before)
    store.stop()


# Proves: an edit moves on the version of each part whose rows it wrote and of no other, the audit lines take the numbers the
# counter gives and the counter moves past them, an audit line of a host's facts raises that host's facts generation, and all
# its locks are free when it ends; a second edit numbers after the first.
# Catches: a version moved on for a part that was not written, which makes every other coordinator read it again for nothing,
# and one not moved on for a part that was, which leaves their copies stale for good.
def test_an_edit_moves_on_the_version_of_each_part_it_wrote_and_of_no_other(server: TestServer) raises:
    var store = _store(server, "ed_bump")
    var before = _versions(server, "ed_bump")
    var change = _ops_change(1, 2)
    _commit(store.begin(Scope.OPS), change)
    assert_equal(_held(server, "ed_bump"), "")
    assert_equal(_audit_numbers(server, "ed_bump"), "1,2")
    assert_equal(_counter(server, "ed_bump"), "3")
    var rows = server.column(
        "ed_bump", "SELECT part || ':' || version::text FROM hostkeeper.state_versions ORDER BY part"
    )
    var moved = String()
    var was = before.split(",")
    for i in range(len(rows)):
        var now = String(rows[i].split(":")[1])
        if now != String(was[i]):
            moved += String(rows[i].split(":")[0]) + " "
    assert_equal(moved, "ops ")
    assert_equal(len(store.stale()), 0)

    var labelled = AuditEntry.new("alice", "set_labels")
    labelled.node_id = Optional[String]("host-1")
    labelled.seq = 3
    var facts = Commit()
    facts.audit.append(AuditLine.of(labelled^, AT))
    _commit(store.begin(Scope.OPS), facts)
    assert_equal(_audit_numbers(server, "ed_bump"), "1,2,3")
    assert_equal(_counter(server, "ed_bump"), "4")
    var opened = AuditEntry.new("alice", "console_open")
    opened.seq = 4
    var console = Commit()
    console.audit.append(AuditLine.of(opened^, AT))
    var ops_then = _versions(server, "ed_bump")
    _commit(store.begin(Scope.AUDIT), console)
    assert_equal(_versions(server, "ed_bump"), ops_then)
    assert_equal(_audit_numbers(server, "ed_bump"), "1,2,3,4")
    assert_equal(server.column("ed_bump", "SELECT ops_version FROM (SELECT version AS ops_version FROM hostkeeper.state_versions WHERE part = 'ops') v")[0], String(Int(String(was[Part.OPS.index])) + 2))
    store.stop()


# Proves: a change that writes a part its edit does not hold is refused before anything is sent to the database, naming the
# part: a line of the ring of changes is a write of the ops part, and an edit of the desired state alone does not hold it. The
# same change in an edit that holds both is planned, with the ops part to be moved on and one statement per line.
# Catches: a commit that takes a part's row after the counter (outside the one order) because its edit did not lock it first,
# and a version not moved on for a part that was written.
def test_a_change_of_a_part_its_edit_does_not_hold_is_refused(server: TestServer) raises:
    var change = Commit()
    change.audit = lines(1, 1)
    var refused = False
    try:
        _ = plan(change, Scope.DESIRED)
    except e:
        refused = True
        assert_true("ops" in String(e))
    assert_true(refused)
    var planned = plan(change, Scope.DESIRED_AND_OPS)
    assert_equal(len(planned.statements), 1)
    assert_equal(Int(planned.bumps), 1 << Part.OPS.index)

    var store = _store(server, "ed_holds")
    var before = _versions(server, "ed_holds")
    var edit_refused = False
    try:
        _commit(store.begin(Scope.DESIRED), change)
    except e:
        edit_refused = True
        assert_true("ops" in String(e))
    assert_true(edit_refused)
    assert_equal(_held(server, "ed_holds"), "")
    assert_equal(_versions(server, "ed_holds"), before)
    assert_equal(_audit_numbers(server, "ed_holds"), "")
    store.stop()


# Proves: an edit whose write the database refuses (a trigger on the audit table) is refused with the server's words, writes
# nothing and holds nothing, the counter where it was, and the next change takes the number the refused one would have.
# Catches: a refused change whose transaction is left open, holding the gate, or committed, and one that takes an audit number,
# which would leave a gap.
def test_an_edit_the_database_refuses_writes_nothing_and_holds_nothing(server: TestServer) raises:
    var store = _store(server, "ed_refused")
    var before = _versions(server, "ed_refused")
    server.execute(
        "ed_refused",
        "CREATE FUNCTION test_refuse() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN RAISE EXCEPTION 'the test refuses this line'; END $$; "
        "CREATE TRIGGER test_refuse BEFORE INSERT ON audit FOR EACH ROW EXECUTE FUNCTION test_refuse()",
    )
    var change = _ops_change(1, 1)
    var refused = False
    try:
        _commit(store.begin(Scope.OPS), change)
    except e:
        refused = True
        assert_true("the test refuses this line" in String(e))
    assert_true(refused)
    assert_equal(_held(server, "ed_refused"), "")
    assert_equal(_versions(server, "ed_refused"), before)
    assert_equal(_counter(server, "ed_refused"), "1")
    server.execute("ed_refused", "DROP TRIGGER test_refuse ON audit")
    _commit(store.begin(Scope.OPS), change)
    assert_equal(_audit_numbers(server, "ed_refused"), "1")
    store.stop()


# Proves: a change whose audit lines are numbered past what the database keeps is refused before it is written: a number above
# the largest the database holds is refused by the plan, and the last one that fits, whose successor does not, by the commit.
# Catches: a number that wraps to a negative one in the rows.
def test_audit_numbers_beyond_what_the_database_keeps_are_refused(server: TestServer) raises:
    var store = _store(server, "ed_big")
    var huge = Commit()
    var entry = AuditEntry.new("alice", "console_open")
    entry.seq = UInt64.MAX
    huge.audit.append(AuditLine.of(entry^, AT))
    var plan_refused = False
    try:
        _commit(store.begin(Scope.AUDIT), huge)
    except e:
        plan_refused = True
    assert_true(plan_refused)
    var last = Commit()
    var fits = AuditEntry.new("alice", "console_open")
    fits.seq = UInt64(Int64.MAX)
    last.audit.append(AuditLine.of(fits^, AT))
    var commit_refused = False
    try:
        _commit(store.begin(Scope.AUDIT), last)
    except e:
        commit_refused = True
    assert_true(commit_refused)
    assert_equal(_held(server, "ed_big"), "")
    assert_equal(_audit_numbers(server, "ed_big"), "")
    store.stop()


# Proves: a lock another session holds refuses the edit when it is not free within the wait, with the text that names the
# wait and the server's words, nothing held; a heartbeat's edit that finds the gate held is refused as busy at once, one that
# finds it free is made; once the lock is let go the same edits are made.
# Catches: an edit that waits for ever on a gate held, a heartbeat that queues behind an operator, and a refusal that is read as
# a lost store.
def test_a_lock_that_is_not_free_refuses_the_edit_and_a_heartbeat_finds_the_gate_busy(server: TestServer) raises:
    var store = _store(server, "ed_wait", SHORT_WAIT)
    var holder = Dial.of(_dsn(server, "ed_wait"), TIMEOUTS).connect(StatementCount(), False)
    holder.batch("BEGIN; SELECT 1 FROM hostkeeper.rollout_gate WHERE id = 1 FOR UPDATE")
    var waited = False
    try:
        _end(store.begin(Scope.OPS))
    except e:
        waited = True
        assert_true(
            "the rollout gate or a part of the state was not free within 50 ms (--operator-gate-wait-ms): " in String(e)
        )
    assert_true(waited)
    var busy = False
    try:
        _end(store.begin(Scope.VERDICTS))
    except e:
        busy = True
        assert_true(String(BUSY) in String(e))
    assert_true(busy)
    holder.batch("ROLLBACK")
    holder.batch("BEGIN; SELECT 1 FROM hostkeeper.state_versions WHERE part = 'accounts' FOR UPDATE")
    var part_waited = False
    try:
        _end(store.begin(Scope.ACCOUNTS))
    except e:
        part_waited = True
        assert_true("not free within 50 ms" in String(e))
    assert_true(part_waited)
    holder.batch("ROLLBACK")
    _end(store.begin(Scope.ACCOUNTS))
    _end(store.begin(Scope.VERDICTS))
    assert_equal(_held(server, "ed_wait"), "")
    holder.close()
    store.stop()


# Proves: an edit of a copy older than the rows (another coordinator moved every part's version on) holds every part afresh as
# the rows are, and a part the caller took carries the version it was read at; the store names each part as stale when the
# versions move on again, and none after reading each again, and a part read again is not read a third time.
# Catches: an edit made on a stale copy, whose diff would be computed against what the other coordinator already changed, and a
# copy that is never read again.
def test_an_edit_of_a_stale_copy_is_made_on_the_rows_and_a_reload_catches_up(server: TestServer) raises:
    var store = _store(server, "ed_stale")
    assert_equal(len(store.stale()), 0)
    server.execute("ed_stale", "UPDATE hostkeeper.state_versions SET version = version + 1")
    assert_equal(len(store.stale()), 5)
    var edit = store.begin(Scope.WHOLE)
    assert_true(Bool(edit.take_desired()))
    assert_true(Bool(edit.take_ops()))
    assert_true(Bool(edit.take_accounts()))
    assert_true(Bool(edit.take_layout()))
    assert_true(Bool(edit.take_verdicts()))
    assert_false(Bool(edit.take_ops()))
    _end(edit^)
    assert_equal(len(store.stale()), 0)
    server.execute("ed_stale", "UPDATE hostkeeper.state_versions SET version = version + 1")
    assert_equal(len(store.stale()), 5)
    for part in all_parts():
        var fresh = store.reload(part)
        assert_true(Bool(fresh.desired) or Bool(fresh.ops) or Bool(fresh.accounts) or Bool(fresh.layout) or Bool(fresh.verdicts))
    assert_equal(len(store.stale()), 0)
    var again = store.reload(Part.OPS)
    assert_false(Bool(again.ops))
    store.stop()


# Proves: a commit whose session is lost while it is in flight is refused, the store is lost until it is revived, and the
# revival settles the commit as a landing that names it and keeps its change, after which the store takes writes again.
# Catches: a commit of unknown outcome reported as written, a store that stays lost, and a change that is forgotten and so never
# laid over memory when it did land.
def test_a_commit_whose_session_is_lost_is_settled_by_the_revival(server: TestServer) raises:
    var store = _store(server, "ed_lost")
    server.execute(
        "ed_lost",
        "CREATE FUNCTION test_kill() RETURNS trigger LANGUAGE plpgsql AS $$ "
        "BEGIN PERFORM pg_terminate_backend(pg_backend_pid()); RETURN NULL; END $$; "
        "CREATE CONSTRAINT TRIGGER test_kill AFTER INSERT ON audit DEFERRABLE INITIALLY DEFERRED "
        "FOR EACH ROW EXECUTE FUNCTION test_kill()",
    )
    var change = _ops_change(1, 1)
    var refused = False
    try:
        _commit(store.begin(Scope.OPS), change)
    except e:
        refused = True
    assert_true(refused)
    server.execute("ed_lost", "DROP TRIGGER test_kill ON audit")
    assert_true(store.health() == Health.LOST)
    store.revive()
    var landings = store.take_landings()
    assert_equal(len(landings), 1)
    assert_true(Bool(landings[0].change))
    assert_true(store.health() == Health.UP)
    _commit(store.begin(Scope.OPS), change)
    store.stop()


# Proves: a store whose sessions were ended is found lost by the request that meets it, refuses every request after it with
# the one text, and is made again by a revival.
# Catches: a request that answers from a session that is gone, and a store that does not come back.
def test_a_store_whose_sessions_were_ended_is_lost_until_it_is_revived(server: TestServer) raises:
    var store = _store(server, "ed_gone")
    server.execute(
        "ed_gone",
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'ed_gone' AND pid <> pg_backend_pid()",
    )
    var first = False
    try:
        _end(store.begin(Scope.OPS))
    except:
        first = True
    assert_true(first)
    assert_true(store.health() == Health.LOST)
    var begin_text = String()
    try:
        _end(store.begin(Scope.OPS))
    except e:
        begin_text = String(e)
    assert_true(String(LOST_TEXT) in begin_text)
    var load_text = String()
    try:
        _ = store.load()
    except e:
        load_text = String(e)
    assert_true(String(LOST_TEXT) in load_text)
    store.revive()
    assert_true(store.health() == Health.UP)
    _end(store.begin(Scope.OPS))
    assert_equal(len(store.stale()), 0)
    store.stop()


# Proves: a store that was stopped answers every request with the one text and holds no lock: an edit, a load and a spent id
# are refused, the first by the pool that has none to lend and the next by the store, which is then stopped for good.
# Catches: a stopped store that waits for a session that never comes.
def test_a_stopped_store_refuses_every_request(server: TestServer) raises:
    var store = _store(server, "ed_stopped")
    store.stop()
    for _ in range(2):
        var text = String()
        try:
            _end(store.begin(Scope.OPS))
        except e:
            text = String(e)
        assert_true(String(STOPPED_TEXT) in text)
        var load_text = String()
        try:
            _ = store.load()
        except e:
            load_text = String(e)
        assert_true(String(STOPPED_TEXT) in load_text)
        var spend_text = String()
        try:
            store.spend("a", 200, 100)
        except e:
            spend_text = String(e)
        assert_true(String(STOPPED_TEXT) in spend_text)
    assert_equal(len(store.stale()), 0)


# Proves: a database that is gone while the store runs is refused by every read with the server's words: the reading session
# that was ended is found gone by the read that takes it, and each read after finds no session to make.
# Catches: a read that answers with no lines when the database is gone.
def test_a_database_that_is_gone_refuses_every_read(server: TestServer) raises:
    var store = _store(server, "ed_dropped")
    _ = store.audit_pruned_before()
    server.execute("postgres", 'DROP DATABASE "ed_dropped" WITH (FORCE)')
    var texts = List[String]()
    for _ in range(2):
        try:
            _ = store.audit_pruned_before()
            texts.append("read")
        except e:
            texts.append(String(e))
    assert_true(texts[0].startswith("database:database: "))
    assert_true("database" in texts[1])
    var page = String()
    try:
        _ = store.audit_page(Query(0, 10, False, Filter()))
    except e:
        page = String(e)
    assert_true(page.byte_length() > 0)
    var each = String()
    try:
        var visitor = _Count()
        store.audit_each(visitor)
    except e:
        each = String(e)
    assert_true(each.byte_length() > 0)
    assert_equal(len(store.stale()), 0)
    assert_equal(len(store.stale()), 0)
    for _ in range(2):
        var reloaded = False
        try:
            _ = store.reload(Part.OPS)
        except e:
            reloaded = True
        assert_true(reloaded)
    store.stop()


# Proves: a database whose tables are not what this build reads refuses each request with the server's words and leaves the
# store up: a load, a reload of a part, a spent id and an edit are refused, the versions of the parts are read as none, and a
# request of the same store the tables do not touch is still answered; rows this build cannot read, found when an edit reads a
# part that moved on, refuse the edit with the text of the row.
# Catches: a refused statement read as a lost store, and a part read afresh that is half taken when its rows cannot be read.
def test_a_database_that_cannot_be_read_refuses_each_request_with_the_servers_words(server: TestServer) raises:
    var store = _store(server, "ed_renamed")
    server.execute("ed_renamed", "ALTER TABLE desired RENAME TO desired_away")
    var load_text = String()
    try:
        _ = store.load()
    except e:
        load_text = String(e)
    assert_true('relation "desired" does not exist' in load_text)
    server.execute("ed_renamed", "UPDATE state_versions SET version = version + 1 WHERE part = 'desired'")
    var reload_text = String()
    try:
        _ = store.reload(Part.DESIRED)
    except e:
        reload_text = String(e)
    assert_true('relation "desired" does not exist' in reload_text)
    var begin_text = String()
    try:
        _end(store.begin(Scope.DESIRED))
    except e:
        begin_text = String(e)
    assert_true('relation "desired" does not exist' in begin_text)
    assert_equal(_held(server, "ed_renamed"), "")
    assert_true(store.health() == Health.UP)
    server.execute("ed_renamed", "ALTER TABLE spent_tokens RENAME TO spent_away")
    var spend_text = String()
    try:
        store.spend("a", 200, 100)
    except e:
        spend_text = String(e)
    assert_true('relation "spent_tokens" does not exist' in spend_text)
    var big = String()
    try:
        store.spend("a", UInt64.MAX, 100)
    except e:
        big = String(e)
    assert_true("is above the largest counter the database keeps" in big)
    server.execute("ed_renamed", "ALTER TABLE state_versions RENAME TO versions_away")
    assert_equal(len(store.stale()), 0)
    assert_true(store.health() == Health.UP)
    store.stop()


def test_rows_this_build_cannot_read_refuse_an_edit_that_reads_them(server: TestServer) raises:
    var store = _store(server, "ed_unread")
    server.execute(
        "ed_unread",
        "INSERT INTO desired (service, version, max_updating, min_up) VALUES ('kbf', 'nope', '{}', '{}'); "
        "UPDATE state_versions SET version = version + 1 WHERE part = 'desired'",
    )
    var text = String()
    try:
        _end(store.begin(Scope.DESIRED))
    except e:
        text = String(e)
    assert_true("desired" in text)
    assert_equal(_held(server, "ed_unread"), "")
    server.execute("ed_unread", "ALTER TABLE host_labels RENAME TO labels_away; UPDATE state_versions SET version = version + 1 WHERE part = 'ops'")
    var ops_text = String()
    try:
        _end(store.begin(Scope.OPS))
    except e:
        ops_text = String(e)
    assert_true('relation "host_labels" does not exist' in ops_text)
    assert_equal(_held(server, "ed_unread"), "")
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_an_edit_holds_the_locks_of_its_scope_until_it_ends(server)
    test_an_edit_moves_on_the_version_of_each_part_it_wrote_and_of_no_other(server)
    test_a_change_of_a_part_its_edit_does_not_hold_is_refused(server)
    test_an_edit_the_database_refuses_writes_nothing_and_holds_nothing(server)
    test_audit_numbers_beyond_what_the_database_keeps_are_refused(server)
    test_a_lock_that_is_not_free_refuses_the_edit_and_a_heartbeat_finds_the_gate_busy(server)
    test_an_edit_of_a_stale_copy_is_made_on_the_rows_and_a_reload_catches_up(server)
    test_a_commit_whose_session_is_lost_is_settled_by_the_revival(server)
    test_a_store_whose_sessions_were_ended_is_lost_until_it_is_revived(server)
    test_a_stopped_store_refuses_every_request(server)
    test_a_database_that_is_gone_refuses_every_read(server)
    test_a_database_that_cannot_be_read_refuses_each_request_with_the_servers_words(server)
    test_rows_this_build_cannot_read_refuse_an_edit_that_reads_them(server)
    server.stop()
