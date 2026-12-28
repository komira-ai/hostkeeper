# =============================================================================
# test_pg_audit_numbers.mojo -- the audit lines of the Postgres store: their numbers (one counter numbers the lines of every
# coordinator in the order of their commits), the API token a line keeps, the audit-only lines the ring leaves out, the facts
# generations raised with a change, and the release before this one on a database this release migrated (0023, 0027).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/numbers.rs (`audit_numbers_follow_commit_order`,
# `new_release_again_continues_audit_numbers_after_the_release_before_ran`, `the_release_before_runs_on_a_database_with_0023_
# and_this_one_on_its`, `facts_generation_is_raised_with_the_change_and_answered_by_every_instance`), audit_only.rs
# (`a_start_on_postgres_leaves_audit_only_lines_out_of_the_ring`) and audit_api_token.rs (`an_audit_line_keeps_the_api_token_it_
# was_made_with`, `the_release_before_runs_on_a_database_with_0027_and_this_one_on_its`).
#
# Differences from the Rust tests:
# - `OpsStore` (its `change`, `append_audit_only`, `retry_unwritten`, `facts_generation`, `refresh`) is not part of this
#   package: a change is an edit of the store begun for its scope, whose first line is numbered `next_seq` and which is
#   committed with the lines the test builds, and what an instance answers after it read the part again is the facts of
#   `reload`. `a_change_pending_in_memory_lands_under_the_counter_number` and `a_change_made_while_one_is_pending_commits_the_
#   pending_one_first` are about the memory-first change of `OpsStore` (`halt_unwritten`, `retry_unwritten`) and are not ported.
# - An edit that holds the counter is held by the test, which lets it go when it sees the other coordinator's edit wait for the
#   counter in `pg_stat_activity` (no sleep a result depends on): the waiting edit runs on a `fork_join` thread.
# - The enrollment store's host record (`PgRecords`) is a row inserted by hand: only its `facts_generation` is read here.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import LoggedVisitor
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.edit import Edit, PassingCommit, Part, Scope
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.parts import unwritten
from hostkeeper_coordinator_store.decide import PgTxn
from hostkeeper_coordinator_store.postgres import Postgres, Started, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, text_at
from hostkeeper_coordinator_store.writer import try_lock

comptime _TRIES = 5000
comptime _NAP = 0.002

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime NEWEST = 35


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


def _dial(server: TestServer, db: String) raises -> Dial:
    return Dial.of(_dsn(server, db), TIMEOUTS)


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var runner = MigrateSession(_dial(server, "tpl").connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _bare(server: TestServer, db: String) raises:
    """The database `db` with nothing in it, as the release before's runner finds a new one."""
    server.create_database(db)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _start(server: TestServer, db: String, holder: String) raises -> Started[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), holder, AT, SettableClock(SPENT_NOW))


def _fresh(server: TestServer, db: String, holder: String = "coordinator") raises -> Started[SettableClock]:
    """A copy of the template named `db`, and the store opened on it."""
    _clone(server, db)
    return _start(server, db, holder)


def _start_error(server: TestServer, db: String, holder: String) raises -> DatabaseError:
    """The refusal of a start on `db`."""
    var error = Optional[DatabaseError]()
    var dsn = _dsn(server, db)
    try:
        _ = open_store(dsn, _options(), holder, AT, SettableClock(SPENT_NOW))
    except e:
        error = Optional[DatabaseError](e^)
    if not error:
        raise Error("the start of " + holder + " was not refused")
    return error.take()


def _prefix(count: Int) -> List[Shipped]:
    """The first `count` migrations: the set of a release that ships no more."""
    var all = shipped()
    var out = List[Shipped]()
    for i in range(count):
        out.append(all[i].copy())
    return out^


def _joined(values: List[String]) -> String:
    var out = String()
    for i in range(len(values)):
        if i > 0:
            out += ","
        out += values[i]
    return out^


def _col(server: TestServer, db: String, sql: String) raises -> String:
    """The first column of every row `sql` answers, comma separated."""
    return _joined(server.column(db, sql))


def _one(server: TestServer, db: String, sql: String) raises -> String:
    return server.column(db, sql)[0]


def _range(first: Int, last: Int) -> String:
    var out = String()
    for n in range(first, last + 1):
        if n > first:
            out += ","
        out += String(n)
    return out^


def _versions(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT version::text FROM hostkeeper.schema_version ORDER BY schema_version.version")


def _refuses(server: TestServer, db: String, sql: String) raises -> Bool:
    """Whether the server refuses `sql`."""
    try:
        server.execute(db, sql)
    except:
        return True
    return False


def _ran(runner_set: List[Int]) -> String:
    var out = String()
    for i in range(len(runner_set)):
        if i > 0:
            out += ","
        out += String(runner_set[i])
    return out^


struct _NeverPass(PassingCommit):
    """The backend's own commit, which an edit that holds a transaction never reaches."""

    def __init__(out self):
        pass

    def commit(mut self, change: Commit) raises BackendError:
        raise unwritten("the backend's own commit was reached")


def _commit(var edit: Edit[PgTxn], change: Commit) raises BackendError:
    var passing = _NeverPass()
    edit^.commit_or(change, passing)


def _end(var edit: Edit[PgTxn]):
    """The edit goes without a commit."""
    _ = edit^


def _line(seq: UInt64, action: String, node: String = "") -> AuditLine:
    var entry = AuditEntry.new("alice", action)
    entry.seq = seq
    if node.byte_length() > 0:
        entry.node_id = Optional[String](node.copy())
    return AuditLine.of(entry^, AT)


def _label(store: Postgres[SettableClock], host: String) raises -> UInt64:
    """A change of `host`'s labels in an edit of the operations state: its line takes the number the counter gives."""
    var edit = store.begin(Scope.OPS)
    var number = edit.next_seq().value()
    var change = Commit()
    change.audit.append(_line(number, "set_labels", host))
    _commit(edit^, change)
    return number


def _numbers(server: TestServer, db: String) raises -> String:
    return _col(server, db, "SELECT seq::text FROM hostkeeper.audit ORDER BY audit.seq")


def _counter(server: TestServer, db: String) raises -> String:
    return _one(server, db, "SELECT next::text FROM hostkeeper.audit_counter")


struct _Waiting(Movable):
    """What the two threads of the numbering test share: the edit of the first coordinator, held open, the second
    coordinator's store, and a session that watches for the second to wait."""

    var held: Optional[Edit[PgTxn]]
    var other: Postgres[SettableClock]
    var monitor: Session
    var db: String
    var first_seq: UInt64
    var second_seq: UInt64
    var failure: String

    def __init__(
        out self,
        var held: Edit[PgTxn],
        var other: Postgres[SettableClock],
        var monitor: Session,
        db: String,
        first_seq: UInt64,
    ):
        self.held = Optional[Edit[PgTxn]](held^)
        self.other = other^
        self.monitor = monitor^
        self.db = db.copy()
        self.first_seq = first_seq
        self.second_seq = 0
        self.failure = String()


struct _Numbering(ForkJoinBody):
    """Thread 0 is the second coordinator's audit-only edit, which waits for the counter the first holds; thread 1 sees it
    wait and lets the first go."""

    var cell: ArcPointer[_Waiting]

    def __init__(out self, var cell: ArcPointer[_Waiting]):
        self.cell = cell^

    def run(self, tid: Int) raises:
        if tid == 0:
            try:
                var edit = self.cell[].other.begin(Scope.AUDIT)
                var number = edit.next_seq().value()
                var change = Commit()
                change.audit.append(_line(number, "console_open", "host-1"))
                _commit(edit^, change)
                self.cell[].second_seq = number
            except e:
                self.cell[].failure = String(e)
            return
        var seen = False
        for _ in range(_TRIES):
            var waiting = text_at(
                self.cell[].monitor.query_one(
                    "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '"
                    + self.cell[].db
                    + "' AND wait_event_type = 'Lock' AND query LIKE '%audit_counter%'",
                    List[PgValue](),
                ),
                0,
                0,
            )
            if waiting != "0":
                seen = True
                break
            sleep(_NAP)
        if not seen:
            self.cell[].failure = "the second edit never waited for the counter"
        var edit = self.cell[].held.take()
        var change = Commit()
        change.audit.append(_line(self.cell[].first_seq, "exclude", "host-1"))
        try:
            _commit(edit^, change)
        except e:
            self.cell[].failure = String(e)


# Proves: two coordinators' audit lines are numbered in the order of their commits, with no gap across both: a line whose edit
# waits for the counter while another coordinator's edit holds it takes the number after that edit's line, once it committed;
# an edit that ends without its change takes no number; the lines are 1, 2, 3 and so on with none twice.
# Catches: numbers taken from each coordinator's own memory (the same number twice, one commit refused on the key), numbers
# from a sequence (taken before the commit, so a reader paging by number misses a line that commits later with a lower one), and
# a refused change that leaves a gap.
def test_audit_numbers_follow_commit_order(server: TestServer) raises:
    _clone(server, "num_order")
    var a = _start(server, "num_order", "a")
    var b = _start(server, "num_order", "b")
    var held = a.store.begin(Scope.OPS)
    var first = held.next_seq().value()
    assert_equal(first, 1)
    var monitor = _dial(server, "num_order").connect(StatementCount(), False)
    var cell = ArcPointer[_Waiting](_Waiting(held^, b.store.copy(), monitor^, "num_order", first))
    var body = _Numbering(cell.copy())
    fork_join(body, 2)
    assert_equal(cell[].failure, "")
    assert_equal(cell[].first_seq, 1)
    assert_equal(cell[].second_seq, 2)
    cell[].monitor.close()

    # An edit that ends without its change takes no number.
    var refused = a.store.begin(Scope.OPS)
    assert_equal(refused.next_seq().value(), 3)
    _end(refused^)
    assert_equal(_label(b.store, "host-1"), 3)
    assert_equal(_numbers(server, "num_order"), "1,2,3")
    assert_equal(_counter(server, "num_order"), "4")
    a.store.stop()
    b.store.stop()


# Proves: a coordinator that starts on a database a release before this one wrote to after this release last ran (the release
# before numbers its lines from `max(seq)` and never moves the counter on) sets the counter past the newest line before it
# serves, and numbers its next line after it: no number is held by two lines, and every line after the release before's is
# numbered above it.
# Catches: a start that keeps a counter the release before left behind, whose next line would take the number of the release
# before's last line and be refused on the key, every audited change with it.
def test_a_new_release_again_continues_audit_numbers_after_the_release_before_ran(server: TestServer) raises:
    var first = _fresh(server, "num_again", "new")
    assert_equal(_label(first.store, "host-1"), 1)
    first.store.stop()
    server.execute(
        "num_again",
        "INSERT INTO audit (seq, at_unix, by_name, action) VALUES ((SELECT max(seq) + 1 FROM audit), 1, 'carol', 'exclude')",
    )
    assert_equal(_counter(server, "num_again"), "2")
    var again = _start(server, "num_again", "new-again")
    assert_equal(_counter(server, "num_again"), "3")
    assert_equal(_label(again.store, "host-2"), 3)
    assert_equal(_numbers(server, "num_again"), "1,2,3")
    again.store.stop()


# Proves (B8, both ways, for `0023`): the release before's runner (migrations `0001` to `0022`) accepts a database this release
# migrated and wrote through, runs nothing, and takes the coordinator's lock exclusively once this release has stopped; this
# release, started on a database the release before migrated and wrote audit lines to, runs `0023`, whose counter starts past
# those lines, and numbers its next line after them.
# Catches: a `0023` marked `refuse`, which would turn a rollback into a restore, and a counter seeded below the lines already
# written.
def test_the_release_before_runs_on_a_database_with_0023_and_this_one_on_its(server: TestServer) raises:
    var this = _fresh(server, "num_before", "this release")
    _ = _label(this.store, "host-1")
    this.store.stop()
    var runner = MigrateSession(_dial(server, "num_before").connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(22)))
    var session = runner^.into_session()
    var locked = try_lock(session)
    session.close()
    assert_equal(len(ran), 0)
    assert_true(locked, "the release before has the lock once this release stopped")

    _bare(server, "num_old")
    var old = MigrateSession(_dial(server, "num_old").connect(StatementCount(), False))
    _ = apply(old, checked(_prefix(22)))
    var _s_old1 = old^.into_session()
    _s_old1.close()
    server.execute(
        "num_old",
        "INSERT INTO audit (seq, at_unix, by_name, action) VALUES (1, 1, 'carol', 'exclude'), (2, 1, 'carol', 'include')",
    )
    var again = _start(server, "num_old", "this release")
    assert_equal(_counter(server, "num_old"), "3")
    assert_equal(_label(again.store, "host-1"), 3)
    assert_equal(_numbers(server, "num_old"), "1,2,3")
    again.store.stop()


def _loaded_facts(store: Postgres[SettableClock], host: String) raises -> UInt64:
    """The facts generation of `host` in a load (0 for a host that has none)."""
    var loaded = store.load()
    assert_true(Bool(loaded.facts))
    return loaded.facts.value().get(host).or_else(0)


def _reloaded_facts(store: Postgres[SettableClock], host: String) raises -> UInt64:
    """The facts generation of `host` in the operations state read again (0 for a host that has none)."""
    var fresh = store.reload(Part.OPS)
    assert_true(Bool(fresh.ops))
    return fresh.ops.value().facts.get(host).or_else(0)


# Proves: a change of a host's labels raises the host's facts generation in the database to the change's audit number, in the
# change's transaction; another coordinator answers it once it read the operations state again (it answers nothing before, as
# for every host no change raised); a second raise moves it on to the second change's number.
# Catches: a generation kept in each coordinator's memory, which two coordinators answer differently so that a host whose beats
# land on either is sent its facts at every beat, and a raise committed apart from its change.
def test_facts_generation_is_raised_with_the_change_and_answered_by_every_instance(server: TestServer) raises:
    _clone(server, "num_facts")
    var a = _start(server, "num_facts", "a")
    server.execute(
        "num_facts",
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate) VALUES ('host-1',"
        " '\\x01', 'm-1', 'web', '{web}', false)",
    )
    var b = _start(server, "num_facts", "b")
    assert_equal(_loaded_facts(b.store, "host-1"), 0)
    var labelled = _label(a.store, "host-1")
    assert_equal(_one(server, "num_facts", "SELECT coalesce(facts_generation::text, '-') FROM enrollment_hosts"), String(labelled))
    assert_equal(len(b.store.stale()), 1)
    assert_equal(_reloaded_facts(b.store, "host-1"), labelled)
    assert_equal(len(b.store.stale()), 0)
    var again = _label(b.store, "host-1")
    assert_true(again > labelled)
    assert_equal(_one(server, "num_facts", "SELECT facts_generation::text FROM enrollment_hosts"), String(again))
    assert_equal(len(a.store.stale()), 1)
    assert_equal(_reloaded_facts(a.store, "host-1"), again)
    assert_equal(_loaded_facts(a.store, "host-2"), 0)
    a.store.stop()
    b.store.stop()


# Proves: audit-only lines are rows of the audit numbered between the changes', the ring holds the changes only, and a start on
# the database rebuilds that ring without them, even when they are the newest 64 rows, and numbers the next line after the
# newest row.
# Catches: a start that rebuilds the ring from the newest rows whatever their action, which would put console lines into
# `/v1/status` after every restart and push the operators' changes out of it, and a start that numbers the next line from the
# ring alone and reuses a number.
def test_a_start_on_postgres_leaves_audit_only_lines_out_of_the_ring(server: TestServer) raises:
    var first = _fresh(server, "only_ring", "first")
    var change = Commit()
    change.audit.append(_line(1, "include", "node-02"))
    change.audit.append(_line(2, "console_open", "node-02"))
    change.audit.append(_line(3, "exclude", "node-02"))
    for n in range(4, 68):
        change.audit.append(_line(UInt64(n), "power_action", "node-02"))
    first.store.commit(change)
    assert_equal(first.store.last_seq(), 67)
    first.store.stop()

    var again = _start(server, "only_ring", "second")
    var seen = String()
    for entry in again.loaded.ops.audit:
        if seen.byte_length() > 0:
            seen += ","
        seen += String(entry.seq)
    assert_equal(seen, "1,3")
    assert_equal(_counter(server, "only_ring"), "68")
    var close = Commit()
    close.audit.append(_line(68, "console_close", "node-02"))
    again.store.commit(close)
    assert_equal(again.store.last_seq(), 68)
    var after = _start_ring(server, "only_ring")
    assert_equal(after, "1,3")
    again.store.stop()


def _start_ring(server: TestServer, db: String) raises -> String:
    var started = _start(server, db, "third")
    var seen = String()
    for entry in started.loaded.ops.audit:
        if seen.byte_length() > 0:
            seen += ","
        seen += String(entry.seq)
    started.store.stop()
    return seen^


# The API token of a line.


def _token_lines(seq: UInt64) -> List[AuditLine]:
    """The line `seq` of `alice` calling with her token `alice-bot`, and the line `seq + 1` of the coordinator."""
    var by_token = AuditEntry.by_operator("alice", Optional[String]("alice-bot"), "exclude")
    by_token.seq = seq
    by_token.node_id = Optional[String]("s1")
    var own = AuditEntry.new("coordinator", "last_good")
    own.seq = seq + 1
    var out = List[AuditLine]()
    out.append(AuditLine.of(by_token^, 1_800_000_000))
    out.append(AuditLine.of(own^, 1_800_000_001))
    return out^


struct _Tokens(LoggedVisitor):
    var seen: List[String]

    def __init__(out self):
        self.seen = List[String]()

    def visit(mut self, var line: Logged):
        self.seen.append(line.entry.by + ":" + line.entry.api_token.or_else("-"))


def _page_tokens(store: Postgres[SettableClock]) raises -> String:
    var page = store.audit_page(Query(0, 100, False, Filter()))
    var out = String()
    for logged in page:
        if out.byte_length() > 0:
            out += ","
        out += logged.entry.by + ":" + logged.entry.api_token.or_else("-")
    return out^


# Proves: a line made with an API token keeps the token in the column `api_token`, by the owner, and is read back with it by the
# page, by every line's visit and by the ring a start loads; a line made by no token holds NULL and reads as none.
# Catches: a token the database drops, so the audit of the live store, which is on Postgres, cannot say which of a person's
# tokens made a change.
def test_an_audit_line_keeps_the_api_token_it_was_made_with(server: TestServer) raises:
    var started = _fresh(server, "tok_keep", "this release")
    var change = Commit()
    change.audit = _token_lines(1)
    started.store.commit(change)
    assert_equal(
        _col(
            server, "tok_keep", "SELECT by_name || ':' || coalesce(api_token, '-') FROM hostkeeper.audit ORDER BY audit.seq"
        ),
        "alice:alice-bot,coordinator:-",
    )
    assert_equal(_page_tokens(started.store), "alice:alice-bot,coordinator:-")
    var visitor = _Tokens()
    started.store.audit_each(visitor)
    assert_equal(visitor.seen[0], "alice:alice-bot")
    assert_equal(visitor.seen[1], "coordinator:-")
    assert_equal(len(visitor.seen), 2)
    started.store.stop()
    var again = _start(server, "tok_keep", "again")
    var ring = String()
    for entry in again.loaded.ops.audit:
        if ring.byte_length() > 0:
            ring += ","
        ring += entry.by + ":" + entry.api_token.or_else("-")
    assert_equal(ring, "alice:alice-bot,coordinator:-")
    again.store.stop()


# Proves: the release before (migrations `0001` to `0026`) runs on a database this release migrated, running nothing, and a line
# written as it writes one (its columns, no `api_token`) holds NULL, which this release reads as no token; this release, started
# on a database the release before migrated, runs `0027`, and `0028` and the migrations after it.
# Catches: a `0027` that is not `may-run`, which would turn a rollback into a restore; a column the release before's insert must
# name (a `NOT NULL` without a default); and a line of the release before read as made with a token.
def test_the_release_before_runs_on_a_database_with_0027_and_this_one_on_its(server: TestServer) raises:
    var started = _fresh(server, "tok_before", "this release")
    started.store.stop()
    var runner = MigrateSession(_dial(server, "tok_before").connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(26)))
    var _s_runner2 = runner^.into_session()
    _s_runner2.close()
    assert_equal(len(ran), 0)
    server.execute(
        "tok_before",
        "INSERT INTO audit (seq, at_unix, by_name, action, service, node_id, reason, host_group) VALUES (1,"
        " 1800000000, 'ops-file', 'exclude', NULL, 's1', NULL, NULL)",
    )
    var again = _start(server, "tok_before", "this release again")
    assert_equal(_page_tokens(again.store), "ops-file:-")
    again.store.stop()

    _bare(server, "tok_old")
    var old = MigrateSession(_dial(server, "tok_old").connect(StatementCount(), False))
    _ = apply(old, checked(_prefix(26)))
    var _s_old3 = old^.into_session()
    _s_old3.close()
    assert_equal(
        _one(
            server,
            "tok_old",
            "SELECT count(*)::text FROM information_schema.columns WHERE table_name = 'audit' AND column_name ="
            " 'api_token'",
        ),
        "0",
    )
    var now = _start(server, "tok_old", "this release")
    now.store.stop()
    assert_equal(
        _col(server, "tok_old", "SELECT version::text FROM hostkeeper.schema_version WHERE version > 26 ORDER BY schema_version.version"),
        _range(27, NEWEST),
    )


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_audit_numbers_follow_commit_order(server)
    test_a_new_release_again_continues_audit_numbers_after_the_release_before_ran(server)
    test_the_release_before_runs_on_a_database_with_0023_and_this_one_on_its(server)
    test_facts_generation_is_raised_with_the_change_and_answered_by_every_instance(server)
    test_a_start_on_postgres_leaves_audit_only_lines_out_of_the_ring(server)
    test_an_audit_line_keeps_the_api_token_it_was_made_with(server)
    test_the_release_before_runs_on_a_database_with_0027_and_this_one_on_its(server)
    server.stop()
