# =============================================================================
# test_pg_ssh_book.mojo -- the book of the SSH tunnels over the coordinator's Postgres (ssh_book_pg), under the books' conformance suite.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/ssh_book.rs on a database of its own (a copy of the migrated template),
# under their Rust names: the 14 shared cases of ssh_book_conformance, each alone on a database (`the_postgres_book_passes_the_shared_suite`),
# `the_book_and_the_ledger_write_one_hash_chain`, `two_instances_over_one_database_hold_one_tunnel_per_operator_per_host` and
# `a_database_that_fails_is_reported_by_every_call`;
# and, with no Rust twin, `the_reaped_tunnels_are_written_in_the_order_of_their_ids` (the Rust sorts them too).
# Differences from the Rust: the two racing opens of the second test are not run (a thread per open is the Rust's; here there are no
# threads), so that test asserts the sequential half: the second instance's open of a host the first holds is `TOO_MANY`, and the
# count over instances; the database's own guard of the race is the row lock the SQL takes, which the shared cases exercise one open at a time.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

from encoding import hex_decode

from hostkeeper_coordinator_ssh.ssh_book import BookError, Cause, Closing, OpenRefused, Opening, PinRefused, Polled
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_book_conformance import (
    BookWorld,
    _keys,
    case_a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin,
    case_a_close_removes_the_tunnel_and_writes_its_line_once,
    case_a_heartbeat_from_another_address_writes_one_line,
    case_a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one,
    case_a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does,
    case_a_poll_reaps_the_stale_tunnels_of_other_instances,
    case_a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own,
    case_a_refused_audit_write_changes_nothing,
    case_an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines,
    case_an_open_is_refused_for_the_first_defect_in_the_documented_order,
    case_an_open_records_the_tunnel_and_its_line,
    case_an_unknown_host_has_no_keys,
    case_the_last_heartbeat_time_never_goes_back,
    case_the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator,
)
from hostkeeper_coordinator_ssh.ssh_book_pg import PgBook
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Line, Revocation, chain_hash, genesis
from hostkeeper_coordinator_ssh.ssh_ledger_pg import PgLedger


comptime AT: UInt64 = 1_900_000_000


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


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))

comptime HOST: StaticString = "node-07"


struct PgWorld(BookWorld, Copyable, Movable):
    """A database of its own, the store opened on it, the ledger and the book over the store."""

    var server: ArcPointer[TestServer]
    var db: String
    var store: Postgres[SettableClock]
    var ledger: PgLedger
    var pg: PgBook

    def __init__(out self, server: ArcPointer[TestServer], db: String) raises:
        server[].execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
        self.server = server
        self.db = db.copy()
        var started = open_store(_dsn(server[], db), _options(), "coordinator", AT, SettableClock(150))
        self.store = started.store.copy()
        self.ledger = PgLedger.over(self.store)
        self.pg = PgBook.over(self.store)

    def run(self, sql: String) raises:
        self.server[].execute(self.db, sql)

    def column(self, sql: String) raises -> List[String]:
        return self.server[].column(self.db, sql)

    def book(self) -> AnyBook:
        return AnyBook(self.pg.copy())

    def issue(self, operator: String, host: String, ttl_secs: UInt64) raises -> UInt64:
        return self.ledger.issue(Issue(operator.copy(), Optional[String](), host.copy(), "SHA256:abc", ttl_secs, "")).serial

    def revoke(self, serial: UInt64) raises:
        _ = self.ledger.revoke("carol", Revocation.of_serial(serial))

    def lines(self) raises -> List[String]:
        var order = " FROM hostkeeper.ssh_audit ORDER BY seq"
        var by = self.column("SELECT by_name" + order)
        var action = self.column("SELECT action" + order)
        var subject = self.column("SELECT coalesce(subject, '')" + order)
        var detail = self.column("SELECT detail" + order)
        var out = List[String]()
        for i in range(len(by)):
            out.append(by[i] + "|" + action[i] + "|" + subject[i] + "|" + detail[i])
        return out^

    def tunnel_ids(self) raises -> List[UInt64]:
        var out = List[UInt64]()
        var ids = self.column("SELECT id FROM hostkeeper.ssh_tunnel ORDER BY id")
        for i in range(len(ids)):
            out.append(UInt64(Int(ids[i])))
        return out^

    def seen(self, host: String) raises -> Optional[UInt64]:
        var rows = self.column("SELECT seen_unix FROM hostkeeper.ssh_host WHERE host_id = '" + host + "'")
        if len(rows) == 0:
            return Optional[UInt64]()
        return Optional[UInt64](UInt64(Int(rows[0])))

    def shift_host(self, host: String, secs: UInt64, back: Bool) raises:
        var sign = "+"
        if back:
            sign = "-"
        self.run("UPDATE hostkeeper.ssh_host SET seen_unix = seen_unix " + sign + " " + String(secs) + " WHERE host_id = '" + host + "'")

    def age_tunnel(self, id: UInt64, secs: UInt64) raises:
        self.run(
            "UPDATE hostkeeper.ssh_tunnel SET opened_unix = opened_unix - "
            + String(secs)
            + ", last_seen_unix = last_seen_unix - "
            + String(secs)
            + " WHERE id = "
            + String(id)
        )

    def break_audit(self) raises:
        self.run("ALTER TABLE hostkeeper.ssh_audit RENAME TO ssh_audit_away")

    def fix_audit(self) raises:
        self.run("ALTER TABLE hostkeeper.ssh_audit_away RENAME TO ssh_audit")


def _opening(operator: String, host: String, serial: UInt64, instance: String, per_operator: UInt64) -> Opening:
    return Opening(operator.copy(), host.copy(), serial, instance.copy(), 120, per_operator)


def _refusal(book: PgBook, opening: Opening) -> Int:
    try:
        _ = book.open(opening)
    except refused:
        return Int(refused.kind)
    return -1


# Proves: each case of the shared suite passes on the Postgres book, each on a database of its own.
# Catches: a rule the Rust Postgres book keeps in its SQL and this one does not.
def test_the_postgres_book_passes_the_shared_suite(server: ArcPointer[TestServer]) raises:
    case_an_open_records_the_tunnel_and_its_line(PgWorld(server, "book_open"))
    case_an_open_is_refused_for_the_first_defect_in_the_documented_order(PgWorld(server, "book_order"))
    case_the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator(PgWorld(server, "book_limits"))
    case_a_close_removes_the_tunnel_and_writes_its_line_once(PgWorld(server, "book_close"))
    case_a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own(PgWorld(server, "book_poll"))
    case_a_poll_reaps_the_stale_tunnels_of_other_instances(PgWorld(server, "book_reap"))
    case_a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does(PgWorld(server, "book_own"))
    case_a_heartbeat_from_another_address_writes_one_line(PgWorld(server, "book_address"))
    case_a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin(PgWorld(server, "book_changed"))
    case_an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines(PgWorld(server, "book_empty"))
    case_a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one(PgWorld(server, "book_pin"))
    case_a_refused_audit_write_changes_nothing(PgWorld(server, "book_refused"))
    case_an_unknown_host_has_no_keys(PgWorld(server, "book_unknown"))
    case_the_last_heartbeat_time_never_goes_back(PgWorld(server, "book_time"))


# Proves: the book's lines and the ledger's are one hash chain from the genesis, in the order they were written (address, pin, key change,
# signing, open, signing, open, close, revoke, reap), and the reaped tunnel's line is its operator's `instance_lost`.
# Catches: a book that appends its lines on a chain of its own, or takes the chain's tip before it holds the lock.
def test_the_book_and_the_ledger_write_one_hash_chain(server: ArcPointer[TestServer]) raises:
    var world = PgWorld(server, "book_chain")
    var book = world.pg.copy()
    book.heard(HOST, "192.0.2.7", _keys("a"))
    book.heard(HOST, "192.0.2.9", _keys("a"))
    book.pin("carol", HOST, _keys("a"))
    book.heard(HOST, "192.0.2.9", _keys("b"))
    var first_serial = world.issue("alice", HOST, 3600)
    var first = book.open(_opening("alice", HOST, first_serial, "inst-a", 4))
    var serial = world.issue("bob", HOST, 3600)
    var second = book.open(_opening("bob", HOST, serial, "inst-a", 4))
    book.close(Closing(first.id, Cause.EOF, 1, 2))
    world.revoke(serial)
    world.age_tunnel(second.id, 400)
    assert_true(book.poll("inst-b", List[UInt64](), 120) == Polled(List[UInt64](), List[UInt64](), 1))
    var order = " FROM hostkeeper.ssh_audit ORDER BY seq"
    var actions = world.column("SELECT action" + order)
    var want = _keys(
        "ssh_address_changed", "ssh_hostkey_pinned", "ssh_hostkey_changed", "ssh_cert_signed", "ssh_tunnel_open",
        "ssh_cert_signed", "ssh_tunnel_open", "ssh_tunnel_close", "ssh_revoke", "ssh_tunnel_close",
    )
    assert_equal(len(actions), len(want))
    for i in range(len(want)):
        assert_equal(actions[i], want[i])
    var at = world.column("SELECT at_unix" + order)
    var by = world.column("SELECT by_name" + order)
    var subject = world.column("SELECT coalesce(subject, '')" + order)
    var detail = world.column("SELECT detail" + order)
    var prev = world.column("SELECT encode(prev_hash, 'hex')" + order)
    var hash = world.column("SELECT encode(hash, 'hex')" + order)
    var chain = genesis()
    for i in range(len(want)):
        assert_equal(hex_decode(prev[i]), chain)
        var line = Line(UInt64(Int(at[i])), by[i].copy(), actions[i].copy(), Optional[String](subject[i].copy()), detail[i].copy())
        chain = chain_hash(chain, line)
        assert_equal(hex_decode(hash[i]), chain)
    assert_equal(by[9], "bob")
    assert_true(Bool(detail[9].find('"cause":"instance_lost"')))


# Proves: two books over one database (two instances) see one another's tunnels: one operator holds one tunnel per host and at most
# `per_operator` over both instances, and one instance reaps only the other's stale tunnels.
# Catches: a limit counted per instance, and a reaper that closes its own tunnels.
def test_two_instances_over_one_database_hold_one_tunnel_per_operator_per_host(server: ArcPointer[TestServer]) raises:
    var world = PgWorld(server, "book_two")
    var a = PgBook.over(world.store)
    var b = PgBook.over(world.store)
    for host in ["node-07", "node-08", "node-09"]:
        a.heard(String(host), "192.0.2.7", List[String]())
    var one = world.issue("alice", HOST, 3600)
    var opened = a.open(_opening("alice", HOST, one, "inst-a", 2))
    assert_equal(_refusal(b, _opening("alice", HOST, one, "inst-b", 2)), Int(OpenRefused.TOO_MANY))
    var two = world.issue("alice", "node-08", 3600)
    _ = b.open(_opening("alice", "node-08", two, "inst-b", 2))
    var three = world.issue("alice", "node-09", 3600)
    assert_equal(_refusal(a, _opening("alice", "node-09", three, "inst-a", 2)), Int(OpenRefused.TOO_MANY))
    world.age_tunnel(opened.id, 400)
    assert_equal(b.poll("inst-b", List[UInt64](), 120).reaped, UInt64(1))
    assert_equal(len(world.tunnel_ids()), 1)
    var lines = world.lines()
    assert_true(lines[len(lines) - 1].startswith("alice|ssh_tunnel_close|node-07|"))


# Proves: each call of the book answers an error (of its own kind) when the database has lost the table it needs.
# Catches: a database failure taken for an empty answer, which would let a pin or a limit go unchecked.
def test_a_database_that_fails_is_reported_by_every_call(server: ArcPointer[TestServer]) raises:
    var world = PgWorld(server, "book_fails")
    var book = world.pg.copy()
    book.heard(HOST, "192.0.2.7", _keys("a"))
    var serial = world.issue("alice", HOST, 3600)
    var opened = book.open(_opening("alice", HOST, serial, "inst-a", 4))
    world.run("DROP TABLE hostkeeper.ssh_host_key_pin")
    var keys_failed = False
    try:
        _ = book.host_keys(HOST)
    except BookError:
        keys_failed = True
    assert_true(keys_failed)
    var pin_kind = -1
    try:
        book.pin("carol", HOST, _keys("a"))
    except refused:
        pin_kind = Int(refused.kind)
    assert_equal(pin_kind, Int(PinRefused.UNWRITTEN))
    world.run("DROP TABLE hostkeeper.ssh_tunnel")
    var close_failed = False
    try:
        book.close(Closing(opened.id, Cause.EOF, 0, 0))
    except BookError:
        close_failed = True
    assert_true(close_failed)
    var poll_failed = False
    try:
        _ = book.poll("inst-a", List[UInt64](), 120)
    except BookError:
        poll_failed = True
    assert_true(poll_failed)
    var again = world.issue("bob", HOST, 3600)
    assert_equal(_refusal(book, _opening("bob", HOST, again, "inst-a", 4)), Int(OpenRefused.UNWRITTEN))
    world.run("DROP TABLE hostkeeper.ssh_host")
    var heard_failed = False
    try:
        book.heard(HOST, "192.0.2.7", List[String]())
    except BookError:
        heard_failed = True
    assert_true(heard_failed)


# Proves: the lines of the tunnels a poll reaps go in the order of their ids, whatever order the database returns the rows in (the row
# aged first is stored first, so the database answers the higher id first).
# Catches: a reaper that writes its lines in the order of the database's answer, which the chain then holds for ever.
def test_the_reaped_tunnels_are_written_in_the_order_of_their_ids(server: ArcPointer[TestServer]) raises:
    var world = PgWorld(server, "book_reap_order")
    var book = world.pg.copy()
    book.heard(HOST, "192.0.2.7", List[String]())
    book.heard("node-08", "192.0.2.7", List[String]())
    var first = book.open(_opening("alice", HOST, world.issue("alice", HOST, 3600), "inst-a", 4))
    var second = book.open(_opening("bob", "node-08", world.issue("bob", "node-08", 3600), "inst-a", 4))
    world.age_tunnel(second.id, 400)
    world.age_tunnel(first.id, 400)
    assert_equal(book.poll("inst-b", List[UInt64](), 120).reaped, UInt64(2))
    var lines = world.lines()
    assert_true(lines[len(lines) - 2].startswith("alice|ssh_tunnel_close|node-07|"))
    assert_true(lines[len(lines) - 1].startswith("bob|ssh_tunnel_close|node-08|"))


def main() raises:
    var server = ArcPointer[TestServer](TestServer.start())
    _template(server[])
    test_the_postgres_book_passes_the_shared_suite(server)
    test_the_book_and_the_ledger_write_one_hash_chain(server)
    test_two_instances_over_one_database_hold_one_tunnel_per_operator_per_host(server)
    test_a_database_that_fails_is_reported_by_every_call(server)
    test_the_reaped_tunnels_are_written_in_the_order_of_their_ids(server)
    server[].stop()
