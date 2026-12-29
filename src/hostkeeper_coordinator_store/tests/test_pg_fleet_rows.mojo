# =============================================================================
# test_pg_fleet_rows.mojo -- the fleet's rows over a server (migration `0024`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/fleet_rows.rs: `a_beat_is_the_hosts_row_and_a_later_one_replaces_it`,
# `stale_beat_does_not_overwrite_a_newer_one`, `a_host_whose_clock_stepped_back_is_believed_after_the_reorder_window`,
# `bake_in_sql_matches_bake_after`, `order_slot_is_freed_when_the_applied_beat_reports_the_target`,
# `each_service_of_a_beat_has_its_own_bake`, `a_gap_in_the_beats_sets_the_quiet_time`,
# `two_sessions_apply_one_hosts_beats_one_after_the_other`, `the_store_keeps_each_beat_and_says_what_it_cannot_write` and
# `the_release_before_runs_on_a_database_with_0024_and_this_one_on_its`.
#
# Differences from the Rust tests:
# - There is no store or coordinator above the layers under test: the keep is `fleet_rows.keep` on a pool of writers opened as
#   the store opens them, and the heartbeat test of the coordinator (`a_heartbeat_the_coordinator_answers_is_kept_in_the_fleet_rows`)
#   is the coordinator's.
# - `bake_in_sql_matches_bake_after` has no `Bake::after` to compare with (the bakes are not ported): each case states the bake
#   the Rust function gives for the same bake before and the same heartbeat, and the beat's `counts` is checked against
#   `beat_counts`.
# - A session that must wait for another's row lock is seen waiting in `pg_stat_activity` (polled, bounded by a count) before
#   the other commits; the two threads are `fork_join`'s.
# - The refused beat of the store test has a role holding a NUL, which the server refuses; the log lines are komira's `log` calls,
#   which the test does not read.
# - A copy of the migrated database (`CREATE DATABASE ... TEMPLATE`) is each test's database; one server serves the file.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.beat import HostBeat, ServiceSaid, beat_counts
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import (
    BEAT,
    DOWN_AFTER_SECS,
    KeepOutcome,
    MAX_QUIET_SECS,
    Timing,
    beat,
    keep,
)
from hostkeeper_coordinator_store.link import Link, State
from hostkeeper_coordinator_store.migrate import Shipped, apply, checked, shipped
from hostkeeper_coordinator_store.pool import Pool
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, int8_at, text_at
from hostkeeper_coordinator_store.writer import Writer, try_lock, try_lock_shared
from hostkeeper_wire.identity import Identity
from hostkeeper_wire.names import HostId, Platform, RoleName
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import Health, Heartbeat

comptime _NOW = "extract(epoch FROM now())::bigint"
"""The database's clock in a statement, in unix seconds."""

comptime _HEARD_BY = "instance-a"
"""The instance the tests' beats are heard by."""

# The bounds of the wait for a session to be seen waiting: a count of looks and the pause between two of them.
comptime _TRIES = 5000
comptime _NAP = 0.002


def _timing() -> Timing:
    """Down after 45 seconds, a reorder window of 30 and a quiet time of 30."""
    return Timing(45, 30, 30)


def _dial(server: TestServer, db: String) raises -> Dial:
    return Dial.of(
        Dsn.parse(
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
        ),
        TIMEOUTS,
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var session = _dial(server, "tpl").connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises -> Dial:
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    return _dial(server, db)


def _said(service: String, version: String, counts: Bool, runs: Bool) -> ServiceSaid:
    return ServiceSaid(service, version, counts, runs)


def _healthy(service: String, version: String) -> ServiceSaid:
    """A healthy beat of `service` at `version`."""
    return _said(service, version, True, True)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _host(host: String, sent_unix: Int64, services: List[ServiceSaid]) -> HostBeat:
    """A beat of `host` with its clock at `sent_unix`, naming `services`."""
    return HostBeat(host, "web", _bytes("beat " + String(sent_unix)), sent_unix, services.copy())


def _none() -> List[ServiceSaid]:
    return List[ServiceSaid]()


def _one(said: ServiceSaid) -> List[ServiceSaid]:
    var out = List[ServiceSaid]()
    out.append(said.copy())
    return out^


struct _Applied(Movable):
    """What `_beat_in` answers: whether the beat was applied, and the first row the read answered (its columns as text)."""

    var applied: Bool
    var row: List[String]

    def __init__(out self, applied: Bool, var row: List[String]):
        self.applied = applied
        self.row = row^


def _beat_in(mut session: Session, before: String, b: HostBeat, query: String) raises -> _Applied:
    """Runs `before`, then the beat statement for `b`, then `read`, in one transaction of `session`: whether the beat was
    applied, and the row `read` answers, if any."""
    session.batch("BEGIN")
    if before.byte_length() > 0:
        session.batch(before)
    var applied = beat(session, b, _HEARD_BY, _timing())
    var row = List[String]()
    if query.byte_length() > 0:
        var rows = session.query_text(query)
        if len(rows) > 0:
            row = rows[0].copy()
    session.batch("COMMIT")
    return _Applied(applied, row^)


def _beat_now(mut session: Session, b: HostBeat) raises -> Bool:
    """Runs the beat statement for `b` on its own: whether it was applied."""
    return _beat_in(session, "", b, "").applied


def _stored(server: TestServer, db: String, host: String) raises -> List[String]:
    """The row of `host` in `fleet_hosts`: role, beat, sent_unix and instance, joined by `|`."""
    return server.column(
        db,
        "SELECT role || '|' || convert_from(beat, 'UTF8') || '|' || sent_unix::text || '|' || instance FROM fleet_hosts "
        "WHERE host_id = '" + host + "'",
    )


def _bakes(server: TestServer, db: String, host: String) raises -> List[String]:
    """The bakes of `host`, `service|target|beats`, by service."""
    return server.column(
        db,
        "SELECT service || '|' || target || '|' || beats::text FROM fleet_bakes WHERE host_id = '" + host
        + "' ORDER BY service",
    )


def _ordered(server: TestServer, db: String) raises -> List[String]:
    """The hosts that hold an order, in order."""
    return server.column(db, "SELECT host_id FROM fleet_orders ORDER BY host_id")


def _clock(mut session: Session) raises -> Int64:
    return int8_at(session.query_one("SELECT " + String(_NOW), List[PgValue]()), 0, 0)


def _end_sessions(server: TestServer, db: String) raises:
    server.execute(
        db,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()",
    )


# Proves: a beat is the host's row (its role, the beat as given, the host's clock, the instance that heard it, and the time it
# was heard by the database's clock, between a read of the clock before and one after); a later beat replaces every column,
# and the host still has one row.
# Catches: an upsert that adds a second row for a host, keeps a column of the beat before, or stamps the coordinator's clock
# instead of the database's.
def test_a_beat_is_the_hosts_row_and_a_later_one_replaces_it(server: TestServer) raises:
    var dial = _clone(server, "fl_row")
    var session = dial.connect(StatementCount(), False)
    var before = _clock(session)
    assert_true(_beat_now(session, _host("h1", 100, _none())))
    var after = _clock(session)
    assert_true(_stored(server, "fl_row", "h1") == ["web|beat 100|100|instance-a"])
    var seen = Int64(Int(server.column("fl_row", "SELECT seen_unix::text FROM fleet_hosts")[0]))
    assert_true(before <= seen and seen <= after)

    var later = _host("h1", 115, _none())
    later.role = "storage"
    assert_true(beat(session, later, "instance-b", _timing()))
    assert_true(_stored(server, "fl_row", "h1") == ["storage|beat 115|115|instance-b"])
    assert_equal(server.column("fl_row", "SELECT count(*)::text FROM fleet_hosts")[0], "1")
    session.close()


# Proves: a beat whose own clock is older than the stored one is dropped whole and answers so: the row, the bake and the
# order stand as the newer beat left them; a beat with the same clock is applied (a beat sent again), and frees the order it
# reports done; an agent that sends no clock (0) is taken in the order its beats arrive.
# Catches: beats of one host that reach the database out of order through two coordinators, the older written last, taking the
# host's row, its bake and its order back.
def test_a_stale_beat_does_not_overwrite_a_newer_one(server: TestServer) raises:
    var dial = _clone(server, "fl_stale")
    var session = dial.connect(StatementCount(), False)
    server.execute(
        "fl_stale",
        "INSERT INTO fleet_orders (host_id, service, target, at_unix, try) VALUES ('h1', 'daemon', '1.0', " + String(_NOW) + ", 1)",
    )
    assert_true(_beat_now(session, _host("h1", 200, _none())))
    assert_false(_beat_now(session, _host("h1", 185, _one(_healthy("daemon", "1.0")))))
    assert_equal(_stored(server, "fl_stale", "h1")[0], "web|beat 200|200|instance-a")
    assert_equal(len(_bakes(server, "fl_stale", "h1")), 0)
    assert_true(_ordered(server, "fl_stale") == ["h1"])

    var again = _host("h1", 200, _one(_healthy("daemon", "1.0")))
    again.beat = _bytes("beat 200 again")
    assert_true(_beat_now(session, again))
    assert_equal(_stored(server, "fl_stale", "h1")[0], "web|beat 200 again|200|instance-a")
    assert_true(_bakes(server, "fl_stale", "h1") == ["daemon|1.0|1"])
    assert_equal(len(_ordered(server, "fl_stale")), 0)

    assert_true(_beat_now(session, _host("h2", 0, _none())))
    var next = _host("h2", 0, _none())
    next.beat = _bytes("the next")
    assert_true(_beat_now(session, next))
    assert_equal(_stored(server, "fl_stale", "h2")[0], "web|the next|0|instance-a")
    session.close()


# Proves: a beat older by its host's clock than the stored one is dropped while the stored row is up to
# `--beat-reorder-secs` (30) old by the database's clock, exactly 30 included, and applied once it is older (31): a host whose
# clock stepped back is believed again.
# Catches: a host whose clock went back that is never heard again, and a window that believes an older beat while the newer
# one is still fresh.
def test_a_host_whose_clock_stepped_back_is_believed_after_the_reorder_window(server: TestServer) raises:
    var dial = _clone(server, "fl_back")
    var session = dial.connect(StatementCount(), False)
    assert_true(_beat_now(session, _host("h1", 500, _none())))
    var back = _host("h1", 400, _none())
    assert_false(_beat_in(session, _aged(30), back, "").applied)
    assert_equal(server.column("fl_back", "SELECT sent_unix::text FROM fleet_hosts")[0], "500")
    assert_true(_beat_in(session, _aged(31), back, "").applied)
    assert_equal(server.column("fl_back", "SELECT sent_unix::text FROM fleet_hosts")[0], "400")
    session.close()


def _aged(secs: Int) -> String:
    return "UPDATE fleet_hosts SET seen_unix = " + String(_NOW) + " - " + String(secs)


struct _Case(Copyable, Movable):
    """A case of the bake test: the bake before (its target, its beats and how many seconds before the beat its last beat
    came; none when `target` is empty), the heartbeat's health and what it is doing, and the bake after (its target and
    beats; none when `want` is empty)."""

    var target: String
    var beats: Int
    var age: Int
    var health: Health
    var updating: Bool
    var pending: Bool
    var want: String
    var counts: Bool

    def __init__(
        out self,
        target: String,
        beats: Int,
        age: Int,
        health: Health,
        updating: Bool,
        pending: Bool,
        want: String,
        counts: Bool,
    ):
        self.target = target.copy()
        self.beats = beats
        self.age = age
        self.health = health
        self.updating = updating
        self.pending = pending
        self.want = want.copy()
        self.counts = counts


def _cases() -> List[_Case]:
    var h = Health.HEALTHY
    var sick = Health.UNHEALTHY
    var out = List[_Case]()
    out.append(_Case("", 0, 0, h, False, False, "1.0|1", True))
    out.append(_Case("1.0", 3, 15, h, False, False, "1.0|4", True))
    out.append(_Case("1.0", 3, 44, h, False, False, "1.0|4", True))
    out.append(_Case("1.0", 3, 45, h, False, False, "1.0|1", True))
    out.append(_Case("0.9", 3, 15, h, False, False, "1.0|1", True))
    out.append(_Case("1.0", 3, 15, sick, False, False, "", False))
    out.append(_Case("1.0", 3, 15, h, True, False, "", False))
    out.append(_Case("1.0", 3, 15, h, False, True, "", False))
    out.append(_Case("", 0, 0, sick, False, False, "", False))
    out.append(_Case("1.0", 1000, 15, h, False, False, "1.0|1001", True))
    return out^


def _heartbeat(one: _Case) raises -> Heartbeat:
    var beat = Heartbeat(Platform.LINUX_X86_64, Version.parse("1.0"), one.health)
    if one.updating:
        beat.updating = Optional[Version](Version.parse("1.1"))
    beat.promotion_pending = one.pending
    return beat^


# Proves: the bake the beat statement writes is the one `Bake::after` gives for the same bake before and the same heartbeat,
# in every case: no bake before; one more beat at the same version 15 and 44 seconds after the last; one again after exactly
# `DOWN_AFTER` (45) of silence and at a new version; no bake (the row deleted) for an unhealthy, updating or unpromoted beat,
# with or without a bake before; and a long bake counted on. The bake's time is the beat's.
# Catches: a SQL bake that drifts from the Rust one the decisions were written against: one that counts across a version
# change or a silence, or keeps a bake through a beat that does not count.
def test_the_bake_in_sql_is_the_bake_after_a_beat(server: TestServer) raises:
    var dial = _clone(server, "fl_bake")
    var session = dial.connect(StatementCount(), False)
    var cases = _cases()
    for index in range(len(cases)):
        var one = cases[index].copy()
        var name = "h" + String(index)
        var who = Identity(HostId.parse(name), RoleName.parse("web"))
        var kept = HostBeat.of(who, _heartbeat(one), Optional[String]("daemon"))
        assert_equal(kept.services[0].counts, one.counts)
        assert_equal(beat_counts(_heartbeat(one)), one.counts)
        var before = String()
        if one.target.byte_length() > 0:
            before = (
                "INSERT INTO fleet_bakes (host_id, service, target, beats, at_unix) VALUES ('" + name
                + "', 'daemon', '" + one.target + "', " + String(one.beats) + ", " + String(_NOW) + " - "
                + String(one.age) + ")"
            )
        var answer = _beat_in(
            session,
            before,
            kept,
            "SELECT target || '|' || beats::text, at_unix = " + String(_NOW) + " FROM fleet_bakes WHERE host_id = '" + name
            + "' AND service = 'daemon'",
        )
        assert_true(answer.applied)
        if one.want.byte_length() == 0:
            assert_equal(len(answer.row), 0)
        else:
            assert_equal(answer.row[0], one.want)
            assert_equal(answer.row[1], "t")
    session.close()


# Proves: an applied beat frees the order of a service whose ordered version it reports running, healthy or not; it frees no
# order at another version, none whose version it reports as an absent copy, no uninstall (which ends at its verdict), none
# of another service, none of a host that did not beat, and nothing when the beat is dropped as older.
# Catches: a slot held after the host reached its target (the role's `max_updating` is then spent until the order ages out),
# and one freed by a beat that did not reach it.
def test_an_order_slot_is_freed_when_the_applied_beat_reports_the_target(server: TestServer) raises:
    var dial = _clone(server, "fl_slot")
    var session = dial.connect(StatementCount(), False)
    var now = String(_NOW)
    server.execute(
        "fl_slot",
        "INSERT INTO fleet_orders (host_id, service, target, uninstall_id, at_unix, try) VALUES "
        "('h1', 'web', '2.0', NULL, " + now + ", 1), ('h2', 'web', '2.0', NULL, " + now + ", 1), "
        "('h3', 'web', '2.0', NULL, " + now + ", 1), ('h4', 'web', '2.0', 'u-1', " + now + ", 1), "
        "('h5', 'db', '2.0', NULL, " + now + ", 1), ('h6', 'web', '2.0', NULL, " + now + ", 1), "
        "('h7', 'web', '2.0', NULL, " + now + ", 1), ('h8', 'web', '2.0', NULL, " + now + ", 1)",
    )
    assert_true(_beat_now(session, _host("h7", 900, _none())))
    var beats = List[HostBeat]()
    beats.append(_host("h1", 100, _one(_healthy("web", "2.0"))))
    beats.append(_host("h2", 100, _one(_healthy("web", "1.0"))))
    beats.append(_host("h3", 100, _one(_said("web", "2.0", False, False))))
    beats.append(_host("h4", 100, _one(_healthy("web", "2.0"))))
    beats.append(_host("h5", 100, _one(_healthy("web", "2.0"))))
    beats.append(_host("h8", 100, _one(_said("web", "2.0", False, True))))
    for b in beats:
        assert_true(_beat_now(session, b))
    assert_false(_beat_now(session, _host("h7", 100, _one(_healthy("web", "2.0")))))
    assert_true(_ordered(server, "fl_slot") == ["h2", "h3", "h4", "h5", "h6", "h7"])
    session.close()


# Proves: each service a beat names has its own bake: a service whose beat counts is counted on, one whose beat does not count
# loses its bake, and a service the beat does not name keeps its own as it was.
# Catches: a bake kept per host rather than per host and service, so one unhealthy service ends the bakes of the others or one
# service's beats count for another's.
def test_each_service_of_a_beat_has_its_own_bake(server: TestServer) raises:
    var dial = _clone(server, "fl_each")
    var session = dial.connect(StatementCount(), False)
    var first = List[ServiceSaid]()
    first.append(_healthy("web", "1.0"))
    first.append(_healthy("db", "3.0"))
    first.append(_healthy("cache", "5.0"))
    assert_true(_beat_now(session, _host("h1", 100, first)))
    var second = List[ServiceSaid]()
    second.append(_healthy("web", "1.0"))
    second.append(_said("db", "3.0", False, True))
    assert_true(_beat_now(session, _host("h1", 115, second)))
    assert_true(_bakes(server, "fl_each", "h1") == ["cache|5.0|1", "web|1.0|2"])
    session.close()


def _left(answer: _Applied) raises -> Int64:
    return Int64(Int(answer.row[0]))


# Proves: a beat that finds `fleet_hosts` empty, or its newest row exactly `DOWN_AFTER` (45) seconds old, raises
# `cluster_quiet.until_unix` to the beat's moment plus the quiet time (30); one that finds a row 44 seconds old leaves it; the
# time is never lowered, even by a gap whose quiet ends sooner than the one stored; the longest quiet time a flag can give is
# set whole, with no overflow of the database's clock.
# Catches: a quiet rule that misses a first start or a gap (a partial fleet would then be judged down host by host), one that
# quiets a fleet that is beating, and one that shortens a quiet time another beat set.
def test_a_gap_in_the_beats_sets_the_quiet_time(server: TestServer) raises:
    var dial = _clone(server, "fl_quiet")
    var session = dial.connect(StatementCount(), False)
    var quiet_left = "SELECT (until_unix - " + String(_NOW) + ")::text FROM cluster_quiet"
    var first = _beat_in(session, "", _host("h1", 100, _none()), quiet_left)
    assert_equal(_left(first), 30)
    assert_equal(DOWN_AFTER_SECS, 45)

    var set_44 = (
        "UPDATE fleet_hosts SET seen_unix = " + String(_NOW) + " - 44; UPDATE cluster_quiet SET until_unix = 0"
    )
    var near = _beat_in(session, set_44, _host("h1", 100, _none()), quiet_left)
    assert_true(_left(near) < 0)
    var set_45 = (
        "UPDATE fleet_hosts SET seen_unix = " + String(_NOW) + " - 45; UPDATE cluster_quiet SET until_unix = 0"
    )
    var gap = _beat_in(session, set_45, _host("h1", 100, _none()), quiet_left)
    assert_equal(_left(gap), 30)

    var kept = (
        "UPDATE fleet_hosts SET seen_unix = " + String(_NOW) + " - 100; UPDATE cluster_quiet SET until_unix = "
        + String(_NOW) + " + 1000"
    )
    var never = _beat_in(session, kept, _host("h1", 100, _none()), quiet_left)
    assert_equal(_left(never), 1000)

    var longest = Timing.of(30, UInt64.MAX)
    assert_equal(longest.quiet, Int64(MAX_QUIET_SECS))
    assert_equal(longest.reorder, 30)
    assert_equal(longest.down_after, 45)
    session.batch("BEGIN")
    session.batch("UPDATE fleet_hosts SET seen_unix = " + String(_NOW) + " - 100")
    assert_true(beat(session, _host("h1", 100, _none()), _HEARD_BY, longest))
    var left_now = int8_at(session.query_one(quiet_left.replace("::text", ""), List[PgValue]()), 0, 0)
    session.batch("COMMIT")
    assert_equal(left_now, Int64(MAX_QUIET_SECS))
    session.close()


# Proves: the times of the flags are held as the statement takes them: a reorder window or a quiet time past what a bigint
# holds is the largest, a quiet time past `MAX_QUIET_SECS` is that, and the rest is as given.
# Catches: a flag that overflows the statement's arithmetic.
def test_the_times_of_the_flags_are_bounded() raises:
    var small = Timing.of(7, 9)
    assert_equal(String(small), "Timing { down_after: 45, reorder: 7, quiet: 9 }")
    var huge = Timing.of(UInt64.MAX, UInt64(MAX_QUIET_SECS) + 1)
    assert_equal(huge.reorder, Int64.MAX)
    assert_equal(huge.quiet, Int64(MAX_QUIET_SECS))
    assert_true(small != huge)
    assert_true(small == Timing(45, 7, 9))
    assert_true("$11::text[]::bool[]" in BEAT())


struct _Two(Movable):
    """The sessions of the two-session test: the first holds a beat's transaction open, the second beats the same host."""

    var first: Session
    var second: Session
    var monitor: Session
    var applied: Bool
    var failure: String
    var held: Int64
    var waiting: Int64

    def __init__(
        out self,
        var first: Session,
        var second: Session,
        var monitor: Session,
        held: Int64,
        waiting: Int64,
    ):
        self.first = first^
        self.second = second^
        self.monitor = monitor^
        self.applied = False
        self.failure = String()
        self.held = held
        self.waiting = waiting


struct _Race(ForkJoinBody):
    """Thread 0 beats the host from the second session, which waits for the first's row lock; thread 1 sees it wait and
    commits the first."""

    var cell: ArcPointer[_Two]
    var db: String

    def __init__(out self, var cell: ArcPointer[_Two], db: String):
        self.cell = cell^
        self.db = db.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            self.cell[].applied = beat(
                self.cell[].second,
                _host("h1", self.cell[].waiting, _one(_healthy("web", "1.0"))),
                "instance-b",
                _timing(),
            )
            return
        var seen = False
        for _ in range(_TRIES):
            var waiting = text_at(
                self.cell[].monitor.query_one(
                    "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '" + self.db
                    + "' AND wait_event_type = 'Lock' AND query LIKE 'WITH clock AS%'",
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
            self.cell[].failure = "the beat never waited for the host's row"
        self.cell[].first.batch("COMMIT")


# Proves: two sessions writing beats of one host at once are applied one after the other, the second judged against the
# first's committed row: a beat older than the one another session is committing waits for it and is then dropped; a newer
# one waits and is then applied, and its bake counts on from the first's, so no beat of the bake is lost.
# Catches: an upsert whose guard reads the row as its own snapshot had it rather than as it is once the other commits, which
# would let the older beat win, and a bake whose increments of two coordinators overwrite each other.
def test_two_sessions_apply_one_hosts_beats_one_after_the_other(server: TestServer) raises:
    var dial = _clone(server, "fl_two")
    var first = dial.connect(StatementCount(), False)
    assert_true(_beat_now(first, _host("h1", 100, _one(_healthy("web", "1.0")))))
    var rounds = List[String]()
    rounds.append("200 150 false 2")
    rounds.append("300 315 true 4")
    for round in rounds:
        var parts = round.split(" ")
        var held = Int64(Int(String(parts[0])))
        var waiting = Int64(Int(String(parts[1])))
        first.batch("BEGIN")
        assert_true(beat(first, _host("h1", held, _one(_healthy("web", "1.0"))), _HEARD_BY, _timing()))
        var cell = ArcPointer[_Two](
            _Two(first^, dial.connect(StatementCount(), False), dial.connect(StatementCount(), False), held, waiting)
        )
        var body = _Race(cell.copy(), "fl_two")
        fork_join(body, 2)
        assert_equal(cell[].failure, "")
        assert_equal(cell[].applied, String(parts[2]) == "true")
        var newer = held
        if cell[].applied:
            newer = waiting
        var row = _stored(server, "fl_two", "h1")[0]
        var fields = row.split("|")
        assert_equal(String(fields[2]), String(newer))
        assert_true(_bakes(server, "fl_two", "h1") == [String("web|1.0|") + String(parts[3])])
        cell[].second.close()
        cell[].monitor.close()
        first = dial.connect(StatementCount(), False)


struct _World(Movable):
    """A pool as the store opens it: `size` writing sessions and the decisions' one, each holding the lock shared."""

    var pool: Pool
    var link: Link

    def __init__(out self, var pool: Pool, var link: Link):
        self.pool = pool^
        self.link = link^


def _open_world(dial: Dial, size: Int) raises -> _World:
    var link = Link(size + 1)
    var statements = StatementCount()
    var writers = List[Writer]()
    for _ in range(size + 1):
        var session = dial.connect(statements, False)
        if not try_lock_shared(session):
            raise Error("the lock is held exclusively")
        writers.append(Writer(dial.copy(), statements, session^, link))
    return _World(Pool(writers^), link^)


# Proves: the keep writes a heartbeat in the fleet's rows on a writing session, under its own instance's id; a beat older
# than the stored one changes nothing and is told so; a beat the server refuses writes nothing, is told as refused and loses no
# session; a beat whose session the server ended loses the store, as any write does, and writes nothing, and the next is refused
# at once as lost.
# Catches: a beat kept under another instance's id, a refused beat that loses the store or fails silently, and one whose lost
# session leaves the store up.
def test_the_keep_writes_each_beat_and_says_what_it_cannot_write(server: TestServer) raises:
    var dial = _clone(server, "fl_keep")
    var world = _open_world(dial, 1)
    var instance = "0b7e8a74-6f1f-4a39-93c7-3f0c4f7e5a11"
    var kept = keep(world.pool, world.link, _host("h1", 200, _one(_healthy("web", "1.0"))), instance, _timing())
    assert_true(kept == KeepOutcome(KeepOutcome.KEPT, String()))
    assert_true(_stored(server, "fl_keep", "h1") == ["web|beat 200|200|" + instance])
    var older = keep(world.pool, world.link, _host("h1", 100, _none()), instance, _timing())
    assert_true(older == KeepOutcome(KeepOutcome.OLDER, String()))
    assert_equal(_stored(server, "fl_keep", "h1")[0], "web|beat 200|200|" + instance)

    var refused = _host("refused-host", 300, _none())
    refused.role = "a" + chr(0) + "role"
    var outcome = keep(world.pool, world.link, refused.copy(), instance, _timing())
    assert_equal(outcome.kind, KeepOutcome.REFUSED)
    assert_true(outcome.why.byte_length() > 0)
    assert_equal(len(_stored(server, "fl_keep", "refused-host")), 0)
    assert_true(world.link.state() == State.UP)

    _end_sessions(server, "fl_keep")
    var lost = keep(world.pool, world.link, _host("h1", 400, _none()), instance, _timing())
    assert_equal(lost.kind, KeepOutcome.LOST)
    assert_true(world.link.state() == State.LOST)
    var at_once = keep(world.pool, world.link, _host("h1", 500, _none()), instance, _timing())
    assert_true(at_once == KeepOutcome(KeepOutcome.LOST, String("the database session is lost")))
    assert_equal(String(at_once), "Lost(the database session is lost)")
    assert_equal(String(kept), "Kept")
    assert_equal(String(older), "Older")
    assert_equal(String(outcome), "Refused(" + outcome.why + ")")
    assert_equal(_stored(server, "fl_keep", "h1")[0], "web|beat 200|200|" + instance)
    world.pool.stop()


def _prefix(count: Int) -> List[Shipped]:
    var out = List[Shipped]()
    var all = shipped()
    for i in range(count):
        out.append(all[i].copy())
    return out^


# Proves (B8, both ways, for `0024`): the release before's runner (migrations `0001` to `0023`) accepts a database this release
# migrated and kept beats in, runs nothing, and takes the coordinator's lock exclusively once this release's sessions are gone;
# this release, run on a database the release before migrated, runs `0024`, and its first beat finds `fleet_hosts` empty, keeps
# the host's row and quiets the fleet.
# Catches: a `0024` marked `refuse`, which would turn a rollback into a restore, and a cutover after a back-out that judges a
# fleet it has not heard from.
def test_the_release_before_runs_on_a_database_with_0024_and_this_one_on_its(server: TestServer) raises:
    var dial = _clone(server, "fl_before")
    var world = _open_world(dial, 1)
    var kept = keep(world.pool, world.link, _host("h1", 100, _one(_healthy("web", "1.0"))), "i", _timing())
    assert_equal(kept.kind, KeepOutcome.KEPT)
    world.pool.stop()
    var runner = MigrateSession(dial.connect(StatementCount(), False))
    var ran = apply(runner, checked(_prefix(23)))
    assert_equal(len(ran), 0)
    var client = runner^.into_session()
    assert_true(try_lock(client))
    client.close()

    server.create_database("fl_old")
    server.execute("postgres", 'ALTER DATABASE "fl_old" SET search_path TO hostkeeper')
    var old_dial = _dial(server, "fl_old")
    var old_runner = MigrateSession(old_dial.connect(StatementCount(), False))
    _ = apply(old_runner, checked(_prefix(23)))
    var ran_now = apply(old_runner, checked(shipped()))
    assert_equal(len(ran_now), 12)
    var done = old_runner^.into_session()
    done.close()
    var old_world = _open_world(old_dial, 1)
    var first = keep(old_world.pool, old_world.link, _host("h1", 100, _none()), "i", _timing())
    assert_equal(first.kind, KeepOutcome.KEPT)
    assert_equal(len(_stored(server, "fl_old", "h1")), 1)
    assert_true(
        server.column("fl_old", "SELECT (until_unix > " + String(_NOW) + ")::text FROM cluster_quiet")[0] == "true"
    )
    old_world.pool.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_beat_is_the_hosts_row_and_a_later_one_replaces_it(server)
    test_a_stale_beat_does_not_overwrite_a_newer_one(server)
    test_a_host_whose_clock_stepped_back_is_believed_after_the_reorder_window(server)
    test_the_bake_in_sql_is_the_bake_after_a_beat(server)
    test_an_order_slot_is_freed_when_the_applied_beat_reports_the_target(server)
    test_each_service_of_a_beat_has_its_own_bake(server)
    test_a_gap_in_the_beats_sets_the_quiet_time(server)
    test_the_times_of_the_flags_are_bounded()
    test_two_sessions_apply_one_hosts_beats_one_after_the_other(server)
    test_the_keep_writes_each_beat_and_says_what_it_cannot_write(server)
    test_the_release_before_runs_on_a_database_with_0024_and_this_one_on_its(server)
    server.stop()
