# =============================================================================
# test_pg_decide.mojo -- a heartbeat's deciding transaction on a real server: the gate a beat never waits for, every input read
# afresh under it, the stores' changes made in it landing with it or not at all, the orders written back each on the row as
# read, the compare-and-set of a stage, and the writes that end a decision.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/decide.rs, test for test (`a_beat_finds_the_gate_held_and_decides_
# nothing`, `a_decision_reads_every_input_afresh_under_the_gate`, `the_changes_made_in_a_decision_land_with_it_or_not_at_all`,
# `one_host_never_has_two_orders`, `the_try_of_an_ended_order_is_kept_as_the_highest`, `a_stage_is_claimed_by_a_compare_and_set_
# on_the_plans_row`, `a_write_that_fails_ends_the_decision`, `an_edit_outside_the_decisions_parts_and_a_failed_claim_are_
# refused`, `a_decision_that_cannot_read_or_reach_the_database_holds_nothing`, `a_desired_change_in_a_decision_lands_with_it_
# and_is_read_again`, `a_second_decision_waits_for_the_decisions_session`).
#
# Not ported: deciding.rs and the coordinator tests of gate.rs, which run the coordinator's own services over two stores (the
# heartbeat handlers, the halt and the verdict files of H9 and later steps); the store half of gate.rs (an edit that waits for
# the gate, a wait that runs out, the part's lock) is in test_pg_edits.mojo.
#
# Differences from the Rust tests:
# - The stores of the parts (the desired store, the ops store) are not part of this package: a change a store makes in a
#   decision is an edit begun with `begin_in` and committed with a change the test builds, as a store of a part does.
# - A store has no seat of its own here (the lead's `Postgres` holds one): each store of a test has a `Seat`, which the test
#   gives `decide`, `begin_in` and `claim`.
# - The session of the test that holds a lock is a client session of its own; nothing sleeps and no time is measured: the second
#   decision's wait is seen by the pool's count, polled with a bound.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from fork_join import ForkJoinBody, fork_join
from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine
from hostkeeper_coordinator_store.backend import Health
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import ring
from hostkeeper_coordinator_store.decide import ENDED, PgDecision, Seat, begin_in, claim, decide
from hostkeeper_coordinator_store.decision import Decision, Opened, OrderRow, StageClaim, TryRow, Replaced, Writes
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.edit import PassingCommit, Part, Scope
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.ops_state import HostOps, OpsState
from hostkeeper_coordinator_store.parts import unwritten
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.store_core import Core
from hostkeeper_coordinator_store.writer_types import LOST_TEXT

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime LONG_WAIT = 30_000
comptime SHORT_WAIT = 50
comptime _TRIES = 5000
comptime _NAP = 0.002

comptime HOLD_GATE = "BEGIN; SELECT 1 FROM hostkeeper.rollout_gate WHERE id = 1 FOR UPDATE"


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


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the template."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _open(server: TestServer, db: String, holder: String, gate_wait: Int = LONG_WAIT) raises -> Postgres[SettableClock]:
    """A store opened on the database `db` (a coordinator of its own)."""
    var started = open_store(_dsn(server, db), _options(gate_wait), holder, AT, SettableClock(SPENT_NOW))
    return started.store.copy()


def _store(server: TestServer, db: String, gate_wait: Int = LONG_WAIT) raises -> Postgres[SettableClock]:
    _clone(server, db)
    return _open(server, db, "a", gate_wait)


def _one(server: TestServer, db: String, sql: String) raises -> String:
    return server.column(db, sql)[0]


def _counter(server: TestServer, db: String) raises -> String:
    return _one(server, db, "SELECT next::text FROM hostkeeper.audit_counter")


def _version(server: TestServer, db: String, part: String) raises -> String:
    return _one(server, db, "SELECT version::text FROM hostkeeper.state_versions WHERE part = '" + part + "'")


def _labels(server: TestServer, db: String) raises -> String:
    """The labels the database holds, as host/key/value, comma separated."""
    return _one(
        server,
        db,
        "SELECT coalesce(string_agg(node_id || '/' || key || '/' || value, ',' ORDER BY node_id, key), '') FROM"
        " hostkeeper.host_labels",
    )


def _orders(server: TestServer, db: String) raises -> String:
    """The orders the rows hold, as host/service/target, comma separated."""
    return _one(
        server,
        db,
        "SELECT coalesce(string_agg(host_id || '/' || service || '/' || target, ',' ORDER BY host_id), '') FROM"
        " hostkeeper.fleet_orders",
    )


def _gate_is_free(server: TestServer, db: String) -> Bool:
    """Whether another session takes the gate without waiting."""
    try:
        server.execute(db, "BEGIN; SELECT 1 FROM hostkeeper.rollout_gate WHERE id = 1 FOR UPDATE NOWAIT; ROLLBACK")
    except:
        return False
    return True


struct _NeverPass(PassingCommit):
    """The backend's own commit, which an edit that holds a transaction never reaches."""

    def __init__(out self):
        pass

    def commit(mut self, change: Commit) raises BackendError:
        raise unwritten("the backend's own commit was reached")


def _deciding(core: ArcPointer[Core], seat: Seat) raises -> Decision[PgDecision]:
    """The decision that opens now, which the test expects to open."""
    var opened = decide(core, seat)
    assert_equal(opened.kind, Opened[PgDecision].DECIDING)
    var one = opened.take_decision()
    return one.take()


def _labelled(first: UInt64, host: String, key: String, value: String) -> Commit:
    """The change of an operator's `set_labels` of `host`, its audit line numbered `first`."""
    var entry = AuditEntry.new("alice", "set_labels")
    entry.node_id = Optional[String](host.copy())
    entry.seq = first
    var held = List[AuditLine]()
    held.append(AuditLine.of(entry^, AT))
    var after = OpsState()
    var labels = HostOps()
    _ = labels.labels.insert(key, value)
    _ = after.hosts.insert(host, labels^)
    after.audit = ring(held)
    var change = Commit()
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), after^))
    change.audit = held^
    return change^


def _label(core: ArcPointer[Core], seat: Seat, host: String, key: String, value: String) raises -> UInt64:
    """Labels `host` as an edit of the store does, joined to its decision when it holds one: the number of its audit line."""
    var edit = begin_in(core, seat, Scope.OPS)
    var first = edit.next_seq().value()
    _ = edit.take_ops()
    var passing = _NeverPass()
    edit^.commit_or(_labelled(first, host, key, value), passing)
    return first


def _order(host: String, service: String, target: String, at_unix: Int64) -> OrderRow:
    return OrderRow(host.copy(), service.copy(), target.copy(), Optional[String](), at_unix, 1)


def _claim(group: Optional[String], from_stage: Optional[UInt64], to: UInt64, version: String = "2.0") -> StageClaim:
    return StageClaim(group.copy(), "web", version.copy(), from_stage, to)


# Proves: a decision asks for the gate without waiting: held by another transaction, the decision is refused at once and holds
# nothing; once it is free, the decision opens, and opens again once the first is dropped.
# Catches: a beat that queues at the gate behind a decision or an operator's edit (every beat of the fleet would wait for one
# hold), or one that decides without it.
def test_a_beat_finds_the_gate_held_and_decides_nothing(server: TestServer) raises:
    var store = _store(server, "dc_busy")
    var seat = Seat()
    var holder = Dial.of(_dsn(server, "dc_busy"), TIMEOUTS).connect(StatementCount(), False)
    holder.batch(HOLD_GATE)
    var busy = decide(store.core(), seat)
    assert_equal(busy.kind, Opened[PgDecision].BUSY)
    assert_false(Bool(busy.take_decision()))
    holder.batch("ROLLBACK")
    _ = _deciding(store.core(), seat)
    var again = decide(store.core(), seat)
    assert_equal(again.kind, Opened[PgDecision].DECIDING)
    _ = again^
    assert_true(_gate_is_free(server, "dc_busy"))
    holder.close()
    store.stop()


# Proves: a part another coordinator holds a lock of is waited for only as long as the store's wait for its locks: a decision
# that finds a part's row held is refused with the text of the wait, nothing held, and decides once it is free.
# Catches: a decision that waits for ever on an operator's part lock, and one whose refusal keeps the gate.
def test_a_decision_whose_part_is_not_free_in_time_is_refused_and_holds_nothing(server: TestServer) raises:
    var store = _store(server, "dc_part", SHORT_WAIT)
    var seat = Seat()
    var holder = Dial.of(_dsn(server, "dc_part"), TIMEOUTS).connect(StatementCount(), False)
    holder.batch("BEGIN; SELECT 1 FROM hostkeeper.state_versions WHERE part = 'ops' FOR UPDATE")
    var refused = False
    try:
        _ = decide(store.core(), seat)
    except e:
        refused = True
        assert_true("not free within 50 ms (--operator-gate-wait-ms)" in String(e))
    assert_true(refused)
    holder.batch("ROLLBACK")
    assert_true(_gate_is_free(server, "dc_part"))
    _ = _deciding(store.core(), seat)
    holder.close()
    store.stop()


# Proves: under the gate a decision reads afresh each part another coordinator changed since this one's copy, and the fleet's
# rows: the database's clock, the quiet time, the orders, bakes and tries, and the beats another instance heard (not those this
# one heard itself, the beat of a host as the bytes it was kept as); what it took is recorded, so the store no longer finds it
# stale.
# Catches: a decision that decides from a cache another coordinator's commit made stale (an order past a halt it raised), or
# that misses a row of the fleet's.
def test_a_decision_reads_every_input_afresh_under_the_gate(server: TestServer) raises:
    _clone(server, "dc_reads")
    var a = _open(server, "dc_reads", "a")
    var b = _open(server, "dc_reads", "b")
    var seat_a = Seat()
    var seat_b = Seat()
    _ = _label(a.core(), seat_a, "d1", "rack", "r1")
    assert_equal(len(b.stale()), 1)
    var own = b.instance().id
    server.execute(
        "dc_reads",
        "INSERT INTO fleet_hosts (host_id, role, beat, seen_unix, sent_unix, instance) VALUES"
        " ('h1', 'daemon', '\\x7b7d', 10, 9, 'another'), ('h2', 'daemon', '\\x7b7d', 10, 9, '"
        + own
        + "'); INSERT INTO fleet_bakes (host_id, service, target, beats, at_unix) VALUES ('h1', 'web', '2.0', 3, 10);"
        " INSERT INTO fleet_orders (host_id, service, target, uninstall_id, at_unix, try) VALUES ('h1', 'web', '2.0',"
        " NULL, 10, 4); INSERT INTO fleet_tries (host_id, service, try) VALUES ('h1', 'web', 3); UPDATE cluster_quiet SET"
        " until_unix = 99",
    )
    var decision = _deciding(b.core(), seat_b)
    var ops = decision.take_ops()
    assert_true(Bool(ops))
    assert_equal(ops.value().state.hosts.get("d1").value().labels.get("rack").value(), "r1")
    assert_false(Bool(decision.take_desired()), "the desired part did not move on")
    assert_false(Bool(decision.take_verdicts()), "the verdicts did not move on")
    var rows = decision.rows()
    assert_true(rows.now_unix > 1_000_000_000, "the database's clock")
    assert_equal(rows.quiet_until, 99)
    assert_equal(len(rows.hosts), 1, "h2 was heard by the reader itself")
    assert_equal(rows.hosts[0].host_id, "h1")
    assert_equal(rows.hosts[0].role, "daemon")
    assert_equal(rows.hosts[0].seen_unix, 10)
    assert_equal(rows.hosts[0].sent_unix, 9)
    assert_equal(rows.hosts[0].instance, "another")
    assert_equal(len(rows.hosts[0].beat), 2)
    assert_equal(rows.hosts[0].beat[0], 0x7B)
    assert_equal(rows.hosts[0].beat[1], 0x7D)
    assert_equal(len(rows.bakes), 1)
    assert_equal(rows.bakes[0].beats, 3)
    assert_equal(rows.orders[0].order_try, 4)
    assert_false(Bool(rows.orders[0].uninstall_id))
    assert_equal(rows.tries[0].order_try, 3)
    _ = decision^
    assert_equal(len(b.stale()), 0, "what the decision took, the store holds")
    a.stop()
    b.stop()


# Proves: the changes a store makes while it holds a decision are written in the decision's transaction, numbered on from the
# audit counter, and land with the orders at its end; a decision dropped before its end lands none of them; a store with no
# decision open makes its edit as ever.
# Catches: a store's change committed apart from the decision (a halt or a stage acknowledged although the decision rolled back),
# or a decision whose orders land without its changes.
def test_the_changes_made_in_a_decision_land_with_it_or_not_at_all(server: TestServer) raises:
    _clone(server, "dc_land")
    var a = _open(server, "dc_land", "a")
    var seat_a = Seat()
    var counter = _counter(server, "dc_land")
    var version = _version(server, "dc_land", "ops")
    var decision = _deciding(a.core(), seat_a)
    var line = _label(a.core(), seat_a, "d1", "rack", "r1")
    assert_equal(String(line), counter)
    _ = decision^
    assert_equal(_labels(server, "dc_land"), "", "a dropped decision lands nothing")
    assert_equal(_counter(server, "dc_land"), counter)
    assert_equal(_version(server, "dc_land", "ops"), version)
    var b = _open(server, "dc_land", "b")
    var seat_b = Seat()
    var second = _deciding(b.core(), seat_b)
    var again = _label(b.core(), seat_b, "d1", "rack", "r2")
    assert_equal(String(again), counter)
    var writes = Writes()
    writes.given.append(_order("h1", "web", "2.0", 10))
    second^.finish(writes)
    assert_equal(_labels(server, "dc_land"), "d1/rack/r2")
    assert_equal(_orders(server, "dc_land"), "h1/web/2.0")
    assert_equal(_counter(server, "dc_land"), String(line + 1))
    assert_equal(_version(server, "dc_land", "ops"), String(Int(version) + 1))
    var own = _label(a.core(), seat_a, "d2", "rack", "r3")
    assert_equal(own, line + 1, "an edit of a store with no decision open is its own")
    assert_equal(_labels(server, "dc_land"), "d1/rack/r2,d2/rack/r3")
    a.stop()
    b.stop()


# Proves: the orders a decision writes back are each conditional on the row as it read it: an order inserted by another writer
# after the read refuses the decision's order of the same host (the host's key: one update at a time), and so does a row
# replaced since; an ended order already gone is no refusal. A refused decision writes nothing.
# Catches: a second order of one host, or an order written over one another writer changed.
def test_one_host_never_has_two_orders(server: TestServer) raises:
    var store = _store(server, "dc_orders")
    var seat = Seat()
    var decision = _deciding(store.core(), seat)
    # Another writer that took no gate, which no coordinator is: the key is the backstop.
    server.execute(
        "dc_orders",
        "INSERT INTO fleet_orders (host_id, service, target, uninstall_id, at_unix, try) VALUES ('h1', 'db', '5.0', NULL,"
        " 10, 1)",
    )
    var given = Writes()
    given.given.append(_order("h1", "web", "2.0", 10))
    var refused = False
    try:
        decision^.finish(given)
    except e:
        refused = True
        assert_true(
            "the order row of the host h1 is not as this decision read it: nothing is ordered" in String(e)
        )
    assert_true(refused)
    assert_equal(_orders(server, "dc_orders"), "h1/db/5.0")
    var second = _deciding(store.core(), seat)
    var replaced = Writes()
    replaced.replaced.append(Replaced(_order("h1", "db", "4.0", 10), _order("h1", "db", "6.0", 20)))
    var stale_row = False
    try:
        second^.finish(replaced)
    except e:
        stale_row = True
        assert_true("not as this decision read it" in String(e))
    assert_true(stale_row, "the row is not as read")
    var third = _deciding(store.core(), seat)
    var moved = _order("h1", "db", "6.0", 20)
    moved.uninstall_id = Optional[String]("uninstall-1")
    var writes = Writes()
    writes.ended.append(_order("h2", "web", "2.0", 10))
    writes.replaced.append(Replaced(_order("h1", "db", "5.0", 10), moved^))
    third^.finish(writes)
    assert_equal(_orders(server, "dc_orders"), "h1/db/6.0")
    assert_equal(_one(server, "dc_orders", "SELECT uninstall_id FROM hostkeeper.fleet_orders"), "uninstall-1")
    var last = _deciding(store.core(), seat)
    var gone = Writes()
    gone.ended.append(_order("h1", "db", "6.0", 20))
    last^.finish(gone)
    assert_equal(_orders(server, "dc_orders"), "", "an ended order is deleted")
    store.stop()


# Proves: a decision keeps the try of an order that ended as the highest of its host and service, never lowering one another
# decision kept.
# Catches: a try lost when the order ends (the next order of another coordinator reuses it and the host refuses it as stale), or
# one lowered.
def test_the_try_of_an_ended_order_is_kept_as_the_highest(server: TestServer) raises:
    var store = _store(server, "dc_tries")
    var seat = Seat()
    for order_try in [5, 3]:
        var writes = Writes()
        writes.tries.append(TryRow("h1", "web", Int64(order_try)))
        var decision = _deciding(store.core(), seat)
        decision^.finish(writes)
    assert_equal(_one(server, "dc_tries", "SELECT try::text FROM hostkeeper.fleet_tries"), "5")
    store.stop()


# Proves: a stage is entered by a compare-and-set on the plan's row: from the stage the decision read it at only, or, when it
# read no plan at the version, only while there is none; for the rollout file's plans and a host group's alike. Outside a
# decision a claim takes (the edit that writes the stage holds the gate). A stage that is not a counter is refused, and does not
# end the decision.
# Catches: a stage entered twice by two decisions that both read it at the stage before (two `rollout_advance` lines), or a stage
# entered over another decision's.
def test_a_stage_is_claimed_by_a_compare_and_set_on_the_plans_row(server: TestServer) raises:
    var store = _store(server, "dc_claim")
    var seat = Seat()
    server.execute(
        "dc_claim",
        "INSERT INTO rollouts (service, version, entered) VALUES ('web', '2.0', 1); INSERT INTO host_groups (name,"
        " generation, policy, by_name, at_unix) VALUES ('g', 1, '{}', 'alice', 1); INSERT INTO group_rollouts (host_group,"
        " service, version, entered) VALUES ('g', 'web', '2.0', 1)",
    )
    assert_true(claim(store.core(), seat, _claim(Optional[String](), Optional[UInt64](5), 6)), "outside a decision")
    var decision = _deciding(store.core(), seat)
    var groups = List[Optional[String]]()
    groups.append(Optional[String]())
    groups.append(Optional[String]("g"))
    for group in groups:
        assert_true(claim(store.core(), seat, _claim(group, Optional[UInt64](1), 2)))
        assert_false(claim(store.core(), seat, _claim(group, Optional[UInt64](1), 2)), "moved on")
        assert_false(claim(store.core(), seat, _claim(group, Optional[UInt64](), 1)), "a plan at it")
    assert_true(
        claim(store.core(), seat, _claim(Optional[String]("g"), Optional[UInt64](), 1, "3.0")), "no plan at 3.0 yet"
    )
    var too_big = False
    try:
        _ = claim(store.core(), seat, _claim(Optional[String](), Optional[UInt64](1), UInt64.max))
    except e:
        too_big = True
        assert_true("is above the largest counter the database keeps" in String(e))
    assert_true(too_big)
    var too_far = False
    try:
        _ = claim(store.core(), seat, _claim(Optional[String](), Optional[UInt64](UInt64.max), 1))
    except e:
        too_far = True
    assert_true(too_far)
    decision^.finish(Writes())
    assert_equal(
        _one(
            server,
            "dc_claim",
            "SELECT string_agg(entered::text, ',') FROM (SELECT entered FROM hostkeeper.rollouts UNION ALL SELECT entered"
            " FROM hostkeeper.group_rollouts) AS plans",
        ),
        "2,2",
    )
    store.stop()


# Proves: a write of a decision that fails ends it: every later change of it, a claim and its end are refused, and nothing it
# wrote lands; the parts it held are read again; the gate is free afterwards.
# Catches: a decision that answers an order after one of its changes was refused (the order lands without the halt or the stage
# it was decided with).
def test_a_write_that_fails_ends_the_decision(server: TestServer) raises:
    var store = _store(server, "dc_fails")
    var seat = Seat()
    server.execute(
        "dc_fails",
        "CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'refused by the test'; END$$;"
        " CREATE TRIGGER refuse BEFORE INSERT ON audit FOR EACH ROW EXECUTE FUNCTION refuse()",
    )
    var decision = _deciding(store.core(), seat)
    var refused = False
    try:
        _ = _label(store.core(), seat, "d1", "rack", "r1")
    except e:
        refused = True
        assert_true("refused by the test" in String(e), "its audit line is refused")
    assert_true(refused)
    server.execute("dc_fails", "DROP TRIGGER refuse ON audit")
    var over = False
    try:
        _ = begin_in(store.core(), seat, Scope.OPS)
    except e:
        over = True
        assert_true("refused by the test" in String(e), "the decision is over: the first failure is what it says")
    assert_true(over)
    var claimed = False
    try:
        _ = claim(store.core(), seat, _claim(Optional[String](), Optional[UInt64](), 1))
    except e:
        claimed = True
        assert_true(String(ENDED) in String(e))
    assert_true(claimed)
    var finished = False
    try:
        decision^.finish(Writes())
    except e:
        finished = True
        assert_true("refused by the test" in String(e))
    assert_true(finished)
    assert_equal(_labels(server, "dc_fails"), "")
    assert_equal(len(store.stale()), 3, "every part the decision held is read again")
    assert_true(_gate_is_free(server, "dc_fails"))
    _ = _deciding(store.core(), seat)
    store.stop()


# Proves: an edit joined to a decision after it ended (the decision was dropped between the edit's begin and its commit) is
# refused with the text of the end, and writes nothing; a change that writes a part the joined edit does not hold, and an audit
# number past what the database keeps, are refused before any write and leave the decision as it was.
# Catches: an edit that writes to a transaction that is gone, a change refused for its content that ends the decision, and a
# number wrapped to a negative counter.
def test_an_edit_joined_to_a_decision_that_ended_or_asked_too_much_is_refused(server: TestServer) raises:
    var store = _store(server, "dc_joined")
    var seat = Seat()
    var decision = _deciding(store.core(), seat)
    var edit = begin_in(store.core(), seat, Scope.VERDICTS)
    var both = begin_in(store.core(), seat, Scope.OPS)
    var passing = _NeverPass()
    var holds_no_ops = Commit()
    holds_no_ops.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), OpsState()))
    var entry = AuditEntry.new("alice", "set_labels")
    entry.seq = 1
    holds_no_ops.audit.append(AuditLine.of(entry^, AT))
    var outside = False
    try:
        edit^.commit_or(holds_no_ops, passing)
    except e:
        outside = True
        assert_true("the change writes the part ops its edit does not hold" in String(e))
    assert_true(outside)
    var past = AuditEntry.new("alice", "x")
    past.seq = UInt64(Int64.max)
    var too_far = Commit()
    too_far.audit.append(AuditLine.of(past^, AT))
    var beyond = False
    try:
        both^.commit_or(too_far, passing)
    except e:
        beyond = True
        assert_true("is above the largest counter the database keeps" in String(e))
    assert_true(beyond)
    var late = begin_in(store.core(), seat, Scope.OPS)
    _ = decision^
    var ended = False
    try:
        late^.commit_or(_labelled(1, "d1", "rack", "r1"), passing)
    except e:
        ended = True
        assert_true(String(ENDED) in String(e))
    assert_true(ended)
    assert_equal(_labels(server, "dc_joined"), "")
    assert_true(_gate_is_free(server, "dc_joined"))
    store.stop()


# Proves: an edit begun while a decision is open, of a part the decision does not hold (the accounts), is refused rather than
# made outside it; a claim that fails ends the decision.
# Catches: an edit that would wait for the gate its own decision holds, or a decision that goes on after its claim failed.
def test_an_edit_outside_the_decisions_parts_and_a_failed_claim_are_refused(server: TestServer) raises:
    var store = _store(server, "dc_outside")
    var seat = Seat()
    var decision = _deciding(store.core(), seat)
    var outside = False
    try:
        _ = begin_in(store.core(), seat, Scope.ACCOUNTS)
    except e:
        outside = True
        assert_true("a heartbeat's decision does not hold the part accounts" in String(e))
    assert_true(outside)
    server.execute("dc_outside", "ALTER TABLE group_rollouts RENAME TO group_rollouts_gone")
    var failed = False
    try:
        _ = claim(store.core(), seat, _claim(Optional[String]("g"), Optional[UInt64](1), 2))
    except e:
        failed = True
        assert_true("group_rollouts" in String(e))
    assert_true(failed)
    var ended = False
    try:
        decision^.finish(Writes())
    except e:
        ended = True
    assert_true(ended)
    store.stop()


# Proves: a decision whose reads fail is refused and holds nothing: the gate is free after it; a store whose sessions the
# server ended decides nothing, as a store that is lost.
# Catches: a decision that holds the gate after it failed (every beat of the fleet would find it busy), or one made on a lost
# session.
def test_a_decision_that_cannot_read_or_reach_the_database_holds_nothing(server: TestServer) raises:
    var store = _store(server, "dc_read")
    var seat = Seat()
    server.execute("dc_read", "ALTER TABLE fleet_bakes RENAME TO fleet_bakes_gone")
    var unread = False
    try:
        _ = decide(store.core(), seat)
    except e:
        unread = True
        assert_true("fleet_bakes" in String(e))
    assert_true(unread)
    assert_true(_gate_is_free(server, "dc_read"))
    server.execute("dc_read", "ALTER TABLE fleet_bakes_gone RENAME TO fleet_bakes")
    server.execute(
        "postgres",
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'dc_read' AND pid <> pg_backend_pid()",
    )
    var reached = False
    try:
        _ = decide(store.core(), seat)
    except e:
        reached = True
    assert_true(reached)
    var lost = False
    try:
        _ = decide(store.core(), seat)
    except e:
        lost = True
        assert_true(String(LOST_TEXT) in String(e), "the store is lost")
    assert_true(lost)
    assert_true(store.health() == Health.LOST)
    store.stop()


# Proves: a pool that is stopped decides nothing and says the store is stopped for good, which every decision after it says too.
# Catches: a decision that waits for a writer of a stopped pool for ever.
def test_a_stopped_store_decides_nothing(server: TestServer) raises:
    var store = _store(server, "dc_stopped")
    var seat = Seat()
    store.stop()
    var stopped = False
    try:
        _ = decide(store.core(), seat)
    except e:
        stopped = True
        assert_true(String(STOPPED_TEXT) in String(e))
    assert_true(stopped)
    var again = False
    try:
        _ = decide(store.core(), seat)
    except e:
        again = True
        assert_true(String(STOPPED_TEXT) in String(e))
    assert_true(again)


# Proves: a decision that wrote nothing and has nothing to write writes nothing: its end rolls the transaction back, the row of the
# ledger it began with is gone and the gate is free.
# Catches: a heartbeat that decides nothing and commits a row of the ledger every beat of the fleet.
def test_a_decision_that_decides_nothing_writes_nothing(server: TestServer) raises:
    var store = _store(server, "dc_nothing")
    var seat = Seat()
    var ledger = _one(server, "dc_nothing", "SELECT count(*)::text FROM hostkeeper.tx_ledger")
    var versions = _one(server, "dc_nothing", "SELECT string_agg(version::text, ',' ORDER BY part) FROM hostkeeper.state_versions")
    var decision = _deciding(store.core(), seat)
    decision^.finish(Writes())
    assert_equal(_one(server, "dc_nothing", "SELECT count(*)::text FROM hostkeeper.tx_ledger"), ledger)
    assert_equal(
        _one(server, "dc_nothing", "SELECT string_agg(version::text, ',' ORDER BY part) FROM hostkeeper.state_versions"),
        versions,
    )
    assert_true(_gate_is_free(server, "dc_nothing"))
    store.stop()


# Proves: a desired change made in a decision (a rollback's, which writes no audit line) lands with the decision and takes its
# queue number there; the coordinator's copy of the desired state is then read again (its number is the rows'), while its ops
# copy, unchanged, is not.
# Catches: a desired change of a decision committed apart from it, or a copy labelled current although the commit stamped a number
# memory does not hold.
def test_a_desired_change_in_a_decision_lands_with_it_and_is_read_again(server: TestServer) raises:
    var store = _store(server, "dc_desired")
    var seat = Seat()
    var decision = _deciding(store.core(), seat)
    var edit = begin_in(store.core(), seat, Scope.DESIRED)
    var after = DesiredHeld()
    _ = after.desired.insert("web", Desired.parse('{"version":"2.0","min_up":{"storage":1,"frontend":0}}'))
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), after^))
    var passing = _NeverPass()
    edit^.commit_or(change, passing)
    decision^.finish(Writes())
    assert_equal(
        _one(
            server,
            "dc_desired",
            "SELECT version || '|' || (set_seq IS NOT NULL)::text FROM hostkeeper.desired WHERE service = 'web'",
        ),
        "2.0|true",
    )
    var stale = store.stale()
    assert_equal(len(stale), 1, "the copy is read again")
    assert_true(stale[0] == Part.DESIRED)
    store.stop()


struct _Race(Movable):
    var first: List[Decision[PgDecision]]
    var failure: String
    var second_decided: Bool

    def __init__(out self, var first: Decision[PgDecision]):
        self.first = List[Decision[PgDecision]]()
        self.first.append(first^)
        self.failure = String()
        self.second_decided = False


struct _TwoDecisions(ForkJoinBody):
    """Thread 0 sees the second decision wait and drops the first; thread 1 decides, and waits for the first to end."""

    var cell: ArcPointer[_Race]
    var core: ArcPointer[Core]
    var seat: Seat

    def __init__(out self, var cell: ArcPointer[_Race], var core: ArcPointer[Core], var seat: Seat):
        self.cell = cell^
        self.core = core^
        self.seat = seat^

    def run(self, tid: Int) raises:
        if tid == 0:
            var waited = False
            for _ in range(_TRIES):
                if self.core[].pool.waited() > 0:
                    waited = True
                    break
                sleep(_NAP)
            if not waited:
                self.cell[].failure = "the second decision never waited"
            var first = self.cell[].first.pop()
            _ = first^
            return
        var opened = decide(self.core, self.seat)
        self.cell[].second_decided = opened.kind == Opened[PgDecision].DECIDING


# Proves: a second decision on one store waits for the decisions' session the first holds, and opens once the first ends.
# Catches: two decisions sharing one session (their writes in one transaction), or a second that never wakes.
def test_a_second_decision_waits_for_the_decisions_session(server: TestServer) raises:
    var store = _store(server, "dc_second")
    var seat = Seat()
    var cell = ArcPointer[_Race](_Race(_deciding(store.core(), seat)))
    var body = _TwoDecisions(cell.copy(), store.core(), seat.copy())
    fork_join(body, 2)
    assert_equal(cell[].failure, "")
    assert_true(cell[].second_decided)
    assert_true(_gate_is_free(server, "dc_second"))
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_beat_finds_the_gate_held_and_decides_nothing(server)
    test_a_decision_whose_part_is_not_free_in_time_is_refused_and_holds_nothing(server)
    test_a_decision_reads_every_input_afresh_under_the_gate(server)
    test_the_changes_made_in_a_decision_land_with_it_or_not_at_all(server)
    test_one_host_never_has_two_orders(server)
    test_the_try_of_an_ended_order_is_kept_as_the_highest(server)
    test_a_stage_is_claimed_by_a_compare_and_set_on_the_plans_row(server)
    test_a_write_that_fails_ends_the_decision(server)
    test_an_edit_joined_to_a_decision_that_ended_or_asked_too_much_is_refused(server)
    test_an_edit_outside_the_decisions_parts_and_a_failed_claim_are_refused(server)
    test_a_decision_that_cannot_read_or_reach_the_database_holds_nothing(server)
    test_a_stopped_store_decides_nothing(server)
    test_a_decision_that_decides_nothing_writes_nothing(server)
    test_a_desired_change_in_a_decision_lands_with_it_and_is_read_again(server)
    test_a_second_decision_waits_for_the_decisions_session(server)
    server.stop()
