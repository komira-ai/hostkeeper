# =============================================================================
# test_alert_rows.mojo -- the alerts observed now as rows of `alerts` on Postgres (pg_alerts.mojo): what a note answers, which
# coordinator logs an alert, the forgetting of a cleared alert, a list that writes and logs nothing, the alerts of host health, a lost
# store and a database that refuses.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/alert_rows.rs: `note_returns_first_unix_of_held_rows_and_marks_only_new_ones`,
# `alert_is_logged_once_when_two_coordinators_observe_in_turn`, `a_cleared_alert_is_forgotten_and_logged_again_when_it_returns`,
# `an_observation_over_a_lost_store_falls_back_to_memory`, `alerts_list_over_rows_writes_and_logs_nothing`,
# `alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read` and `an_alert_of_host_health_makes_no_row_and_keeps_its_first_second`,
# each over a `Book` (testing_book.mojo's scenarios, which test_alert_rows_memory.mojo runs over the table in memory) on a database the
# way test_baseline_rows.mojo runs: a server of their own (hostkeeper_testdb), a template with every migration applied, a copy of it
# for each test. The coordinator's `observe_alerts` and `Alerts.List` those Rust tests call are in test_alerts_observe_rows.mojo, which
# runs them again over a coordinator.
#
# Not ported: `alert_is_logged_once_when_two_coordinators_observe_at_once` (forty rounds of two threads at a barrier: no second thread
# in the port; the once-only is the insert's `ON CONFLICT DO NOTHING`, held by the in-turn scenario and the note contract below).
#
# Differences: the two coordinators of a scenario are two books over one store (a second store on one database would wait for the
# coordinator's lock); the Rust's lost store (another session holds the coordinator's lock) is a stopped store, whose writes refuse and
# whose reads dial again.
#
# New: `test_the_rows_hold_the_keys_and_seconds_noted`, `test_the_debug_form_shows_no_connection_detail`,
# `test_a_statement_the_database_refuses_is_its_error`, `test_a_read_that_cannot_reach_the_database_is_the_stores_error`.
# =============================================================================

from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

from hostkeeper_coordinator_alerts.alert_rows import Key, key
from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.pg_alerts import PgAlerts
from hostkeeper_coordinator_alerts.testing_book import (
    UNIX,
    cleared,
    host_health_has_no_row,
    in_turn,
    key_of,
    listed,
    new_book,
    note_contract,
    service_halt,
    services_text,
)

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime WRITE_LOST = "the writing session stopped"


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


def _options() raises -> Options:
    """The options the tests open a store with: the flags' default pool, migration retry and wait for the gate."""
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var runner = MigrateSession(Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False))
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _open(server: TestServer, db: String) raises -> Postgres[SettableClock]:
    """The store opened on `db`, as a start opens it."""
    return open_store(_dsn(server, db), _options(), "alert-rows", AT, SettableClock(SPENT_NOW)).store.copy()


def _rows(server: TestServer, db: String) raises -> List[String]:
    """Every row of `alerts`: its kind, service, host and first second, as text, in order."""
    return server.column(db, "SELECT kind || '|' || service || '|' || host || '|' || first_unix FROM alerts ORDER BY 1")


def _note_why(rows: PgAlerts[SettableClock], found: List[Key]) raises -> String:
    """Why a note fails; empty when it does not."""
    try:
        _ = rows.note(found, 5)
    except why:
        return String(why)
    return String()


def _firsts_why(rows: PgAlerts[SettableClock], found: List[Key]) raises -> String:
    """Why a read of the first seconds fails; empty when it does not."""
    try:
        _ = rows.firsts(found)
    except why:
        return String(why)
    return String()


# Proves: noting a found set answers each alert's first second and whether this note made its row: new ones with the second of the
# note and new, held ones with the held second and held, in the order of the found set; an alert that differs in one text only (the
# other host) is another row; one subject twice in a set is one row with one second; the rows of the alerts not found are deleted in
# the same note; an empty set deletes every row; a second past what the column holds is kept at its largest.
# Catches: a held alert reported as new (logged again), a new one reported as held (never logged), a first second that a later note
# overwrites, a duplicate that makes two rows or fails the note, and rows of cleared alerts that stay.
def test_note_returns_first_unix_of_held_rows_and_marks_only_new_ones(server: TestServer) raises:
    _clone(server, "al_note")
    var store = _open(server, "al_note")
    note_contract(PgAlerts[SettableClock].over(store))
    store.stop()


# Proves: the rows hold, for each alert noted, its six texts and its first second, one row per subject, and a note that finds a subject
# again leaves its row as it is while it deletes the rows of the others.
# Catches: a column written out of order, a first second that a later note writes over, and a row of another subject deleted by a note.
def test_the_rows_hold_the_keys_and_seconds_noted(server: TestServer) raises:
    _clone(server, "al_cols")
    var store = _open(server, "al_cols")
    var alerts = PgAlerts[SettableClock].over(store)
    var found = List[Key]()
    found.append(key_of("halt", "web", "n1"))
    found.append(key_of("silent_host", "", "n2"))
    _ = alerts.note(found^, 100)
    assert_equal(_rows(server, "al_cols"), ["halt|web|n1|100", "silent_host||n2|100"])
    var next = List[Key]()
    next.append(key_of("silent_host", "", "n2"))
    next.append(key_of("halt", "db", ""))
    _ = alerts.note(next^, 200)
    assert_equal(_rows(server, "al_cols"), ["halt|db||200", "silent_host||n2|100"])
    store.stop()


# Proves: two books over one database that observe the same two halts in turn log each once between them and answer the first second
# the rows hold, whichever clock the later one reads; the other way round once the rows are emptied; the rows are one per alert.
# Catches: a coordinator that logs what the database already holds, and a first second that the later observation overwrites.
def test_alert_is_logged_once_when_two_coordinators_observe_in_turn(server: TestServer) raises:
    _clone(server, "al_turn")
    var store = _open(server, "al_turn")
    in_turn(PgAlerts[SettableClock].over(store))
    assert_equal(_rows(server, "al_turn"), ["halt|db||" + String(UNIX + 500), "halt|web||" + String(UNIX + 500)])
    store.stop()


# Proves: an alert whose condition ends is deleted from the rows by the next observation (the other one's row stays), and when the
# condition returns it is logged again and first observed anew.
# Catches: a cleared alert whose row stays, so that it is never logged again when it returns, and the clear of one alert that deletes
# the rows of the others.
def test_a_cleared_alert_is_forgotten_and_logged_again_when_it_returns(server: TestServer) raises:
    _clone(server, "al_clear")
    var store = _open(server, "al_clear")
    cleared(PgAlerts[SettableClock].over(store))
    store.stop()


# Proves: over rows, a list writes and logs nothing: an alert the job has not noted is answered with the second of the list, no row is
# made and nothing is logged; once the observation has noted them, a list on another book answers the rows' first second and not its
# own clock's; and a list that derives fewer alerts deletes no row.
# Catches: a list that notes the alerts (a row made, or logged, by a read), a list that answers its own clock for an alert the database
# holds, and a list that forgets the rows of alerts it does not derive.
def test_alerts_list_over_rows_writes_and_logs_nothing(server: TestServer) raises:
    _clone(server, "al_list")
    var store = _open(server, "al_list")
    listed(PgAlerts[SettableClock].over(store))
    assert_equal(len(_rows(server, "al_list")), 2)
    store.stop()


# Proves: an alert of host health (the kinds the rows' key, with no finding, cannot tell apart, and a coordinator of the release before
# would delete) is observed over rows with the second of its observation and logged, but makes no row, while the halts beside it make
# theirs; a later observation and a list answer it with the same second and delete no row.
# Catches: an alert of host health noted in `alerts`, where two findings of one kind and host would be one row and the coordinators of
# the release before would delete it, and a list over rows that answers such an alert with a row it does not have.
def test_an_alert_of_host_health_makes_no_row_and_keeps_its_first_second(server: TestServer) raises:
    _clone(server, "al_health")
    var store = _open(server, "al_health")
    host_health_has_no_row(PgAlerts[SettableClock].over(store))
    assert_equal(len(server.column("al_health", "SELECT kind FROM alerts")), 2)
    store.stop()


# Proves: a book whose rows cannot be written (its store is stopped) still logs each alert it finds, once, from its memory, answers
# them with its own clock, and does not log them again at the next observation; nothing it found is in the rows.
# Catches: an alert never logged while the database is away, an alert logged at every observation because the memory is not kept, and
# a row written by a store that was lost.
def test_an_observation_over_a_lost_store_falls_back_to_memory(server: TestServer) raises:
    _clone(server, "al_lost")
    var store = _open(server, "al_lost")
    var rows = PgAlerts[SettableClock].over(store)
    var book = new_book(rows)
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    store.stop()
    assert_equal(services_text(book.observe(halts, UNIX)), "db@0; web@0")
    assert_equal(len(book.logged), 2)
    assert_equal(services_text(book.observe(halts, UNIX + 15)), "db@0; web@0")
    assert_equal(len(book.logged), 2, "not logged again")
    assert_equal(len(_rows(server, "al_lost")), 0)
    var found = List[Key]()
    found.append(key(halts[0]))
    assert_equal(_note_why(rows, found), WRITE_LOST)


# Proves: when the alert rows cannot be read (the table is gone), a list still answers every alert, from an observation made by this
# book with its own clock, and nothing is written.
# Catches: a list that fails, or answers nothing, while the database is away, and one that answers an alert it derived with no first
# second.
def test_alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read(server: TestServer) raises:
    _clone(server, "al_nolist")
    var store = _open(server, "al_nolist")
    var book = new_book(PgAlerts[SettableClock].over(store))
    server.execute("al_nolist", "ALTER TABLE alerts RENAME TO alerts_gone")
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    assert_equal(services_text(book.list_with(halts, UNIX)), "db@0; web@0")
    assert_equal(len(book.logged), 2)
    assert_equal(len(server.column("al_nolist", "SELECT kind FROM alerts_gone")), 0)
    store.stop()


# Proves: a note and a read of the first seconds that the database refuses (the table gone) are the database's error, not an empty
# answer and not a note answered as made.
# Catches: a refused note answered as made, which would log an alert no row holds, and a refused read answered as no rows.
def test_a_statement_the_database_refuses_is_its_error(server: TestServer) raises:
    _clone(server, "al_refused")
    var store = _open(server, "al_refused")
    var rows = PgAlerts[SettableClock].over(store)
    server.execute("al_refused", "ALTER TABLE alerts RENAME TO alerts_gone")
    var found = List[Key]()
    found.append(key_of("halt", "web", "n1"))
    assert_true(_note_why(rows, found).byte_length() > 0)
    assert_true(_firsts_why(rows, found).byte_length() > 0)
    store.stop()


# Proves: the alert rows' debug form shows no connection detail.
# Catches: a debug print of the store that leaks the database's connection string.
def test_the_debug_form_shows_no_connection_detail(server: TestServer) raises:
    _clone(server, "al_debug")
    var store = _open(server, "al_debug")
    assert_equal(String(PgAlerts[SettableClock].over(store)), "PgAlerts { .. }")
    store.stop()


# Proves: a read of a database that cannot be reached is the store's error, naming why, and not an empty answer.
# Catches: a failed read answered as no rows, which would show every alert as new to a list.
def test_a_read_that_cannot_reach_the_database_is_the_stores_error(mut server: TestServer) raises:
    _clone(server, "al_gone")
    var store = _open(server, "al_gone")
    var rows = PgAlerts[SettableClock].over(store)
    store.stop()
    server.stop()
    var found = List[Key]()
    found.append(key_of("halt", "web", "n1"))
    assert_true(_firsts_why(rows, found).byte_length() > 0)


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_note_returns_first_unix_of_held_rows_and_marks_only_new_ones(server)
    test_the_rows_hold_the_keys_and_seconds_noted(server)
    test_alert_is_logged_once_when_two_coordinators_observe_in_turn(server)
    test_a_cleared_alert_is_forgotten_and_logged_again_when_it_returns(server)
    test_alerts_list_over_rows_writes_and_logs_nothing(server)
    test_an_alert_of_host_health_makes_no_row_and_keeps_its_first_second(server)
    test_an_observation_over_a_lost_store_falls_back_to_memory(server)
    test_alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read(server)
    test_a_statement_the_database_refuses_is_its_error(server)
    test_the_debug_form_shows_no_connection_detail(server)
    test_a_read_that_cannot_reach_the_database_is_the_stores_error(server)
    server.stop()
