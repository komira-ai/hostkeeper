# =============================================================================
# test_alerts_observe_rows.mojo -- the alerts of a coordinator noted as rows (alert_rows.mojo): which coordinator logs an alert, the
# forgetting of a cleared alert, a list that writes and logs nothing, the alerts of host health, a lost store and rows that cannot be
# read, run over a coordinator's observation and `Alerts.List` (`Station`) and two books over one table in memory.
# =============================================================================
#
# Ports, over a coordinator, the scenarios of crates/hostkeeper-coordinator/src/store/postgres/tests/alert_rows.rs that test_alert_rows.mojo
# and test_alert_rows_memory.mojo run over a `Book`: `alert_is_logged_once_when_two_coordinators_observe_in_turn`,
# `a_cleared_alert_is_forgotten_and_logged_again_when_it_returns`, `an_observation_over_a_lost_store_falls_back_to_memory`,
# `alerts_list_over_rows_writes_and_logs_nothing`, `alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read` and
# `an_alert_of_host_health_makes_no_row_and_keeps_its_first_second`.
#
# Differences: the two coordinators of a scenario are two books over one `MemoryAlertRows` and one core (what the second one reads is
# the rows; the fleet is the same), and the clock is the core's, which each test moves between the two. The rows are the table in
# memory; Postgres's own statements are held by test_alert_rows.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import AlertKind, HaltRequest
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.operator_calls import halt
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import set_service
from hostkeeper_coordinator_groups.testing_failed_hosts import told
from hostkeeper_coordinator_groups.testing_farm import ci_farm, clear_web_halt, halt_web
from hostkeeper_coordinator_groups.testing_group_farm import lone
from hostkeeper_coordinator_groups.testing_host_groups import World

from hostkeeper_coordinator_alerts.alert_rows import Key, MemoryAlertRows
from hostkeeper_coordinator_alerts.alerts import Observed
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_alerts import filesystem, health_in
from hostkeeper_coordinator_alerts.testing_book import count_lines
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _halted() raises -> World:
    """A coordinator that holds a halt of `web` and one of `db`."""
    var world = ci_farm()
    set_service(world, "web", "2.0", 1)
    set_service(world, "db", "2.0", 2)
    halt_web(world, "a bad disk")
    _ = halt(world.rig.c, world.seams, caller(), HaltRequest("db", "a bad disk"))
    return world^


def _book(rows: MemoryAlertRows) -> Book[MemoryAlertRows]:
    return Book[MemoryAlertRows].over(Thresholds(), rows.copy())


def _halts(observed: List[Observed]) -> String:
    """The halts of `observed`, by service and first observed second, as text."""
    var out = String()
    for i in range(len(observed)):
        if observed[i].alert.subject.kind == Kind.HALT:
            if out.byte_length() > 0:
                out += "; "
            out += observed[i].alert.subject.service + "@" + String(observed[i].first_unix)
    return out^


def _listed_halts(listed: List[Tuple[String, UInt64]]) -> String:
    var out = String()
    for i in range(len(listed)):
        if out.byte_length() > 0:
            out += "; "
        out += listed[i][0] + "@" + String(listed[i][1])
    return out^


def _list_halts(mut station: Station, world: World, mut book: Book[MemoryAlertRows]) raises -> String:
    """What `Alerts.List` answers of the halts, by service and first observed second."""
    var listed = station.list(world, book)
    var out = List[Tuple[String, UInt64]]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_HALT:
            out.append((listed.alerts[i].service.copy(), listed.alerts[i].first_observed_unix))
    return _listed_halts(out)


def _logged(first: Book[MemoryAlertRows], second: Book[MemoryAlertRows]) -> Int:
    return count_lines(first.logged, 'alert="halt"') + count_lines(second.logged, 'alert="halt"')


# Proves: two coordinators over one database that observe the same two halts in turn log each alert exactly once between them, both
# answer the same first-observed second for each, and the rows hold one row for each halt; when the rows are emptied, the second's
# clock is the one the rows then hold.
# Catches: an alert logged by both coordinators, a second that answers its own clock for a row the database holds, and rows that are
# not the first observer's.
def test_alert_is_logged_once_when_two_coordinators_observe_in_turn() raises:
    var world = _halted()
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    var first = _book(rows)
    var second = _book(rows)
    var station = Station()
    var found = _halts(station.observe(world, first))
    assert_equal(found, "db@" + String(at) + "; web@" + String(at))
    assert_equal(_logged(first, second), 2)
    world.rig.at(2_500)
    assert_equal(_halts(station.observe(world, second)), found)
    assert_equal(_logged(first, second), 2)
    assert_equal(rows.held(), 2)
    assert_equal(_halts(station.observe(world, first)), found)
    assert_equal(_logged(first, second), 2)

    _ = rows.note(List[Key](), 0)
    var later = world.rig.c.core.ops.unix_now()
    assert_equal(_halts(station.observe(world, second)), "db@" + String(later) + "; web@" + String(later))
    assert_equal(_logged(first, second), 4)
    assert_equal(_halts(station.observe(world, first)), "db@" + String(later) + "; web@" + String(later))
    assert_equal(_logged(first, second), 4)


# Proves: an alert whose condition ends is deleted from the rows by the next observation (the other one's row stays), and when the
# condition returns it is logged again and first observed anew, by whichever coordinator observes it.
# Catches: a cleared alert whose row stays, so that it is never logged again when it returns, and the clear of one alert that deletes
# the rows of the others.
def test_a_cleared_alert_is_forgotten_and_logged_again_when_it_returns() raises:
    var world = _halted()
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    var first = _book(rows)
    var station = Station()
    _ = station.observe(world, first)
    var none = _book(MemoryAlertRows())
    assert_equal(_logged(first, none), 2)

    _ = clear_web_halt(world)
    assert_equal(_halts(station.observe(world, first)), "db@" + String(at))
    assert_equal(_logged(first, none), 2)
    assert_equal(rows.held(), 1)

    world.rig.at(2_500)
    var later = world.rig.c.core.ops.unix_now()
    var restarted = _book(rows)
    halt_web(world, "a bad disk again")
    assert_equal(_halts(station.observe(world, restarted)), "db@" + String(at) + "; web@" + String(later))
    assert_equal(_logged(first, restarted), 3)


# Proves: a coordinator whose rows cannot be written still logs each alert it finds, once, from its memory, answers them with its own
# clock, and does not log them again at the next observation; nothing it found is in the rows.
# Catches: an alert never logged while the database is away, an alert logged at every observation because the memory is not kept, and a
# row written by a store that was lost.
def test_an_observation_over_a_lost_store_falls_back_to_memory() raises:
    var world = _halted()
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    rows.fail_writes(True)
    var book = _book(rows)
    var none = _book(MemoryAlertRows())
    var station = Station()
    var found = _halts(station.observe(world, book))
    assert_equal(found, "db@" + String(at) + "; web@" + String(at))
    assert_equal(_logged(book, none), 2)
    assert_equal(_halts(station.observe(world, book)), found)
    assert_equal(_logged(book, none), 2)
    assert_equal(rows.held(), 0)


# Proves: over rows, `Alerts.List` writes and logs nothing: an alert that was not noted is answered with the second of the list, no row
# is made and no line is logged; once an observation has noted them, a list on another coordinator answers the rows' first second and
# not its own clock's; and a list that derives fewer alerts (one halt cleared) deletes no row.
# Catches: a list that notes the alerts (a row made, or logged, by a read), a list that answers its own clock for an alert the database
# holds, and a list that forgets the rows of alerts it does not derive.
def test_alerts_list_over_rows_writes_and_logs_nothing() raises:
    var world = _halted()
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    var first = _book(rows)
    var second = _book(rows)
    var station = Station()
    assert_equal(_list_halts(station, world, second), "db@" + String(at) + "; web@" + String(at))
    assert_equal(rows.held(), 0)
    assert_equal(_logged(first, second), 0)

    _ = station.observe(world, first)
    assert_equal(_logged(first, second), 2)
    world.rig.at(2_500)
    assert_equal(_list_halts(station, world, second), "db@" + String(at) + "; web@" + String(at))
    assert_equal(_logged(first, second), 2)

    _ = clear_web_halt(world)
    assert_equal(_list_halts(station, world, first), "db@" + String(at))
    assert_equal(rows.held(), 2)
    assert_equal(_logged(first, second), 2)


# Proves: when the alert rows cannot be read, `Alerts.List` still answers every alert, from an observation made by this coordinator
# with its own clock, and the rows it could not read are still not written.
# Catches: a list that fails, or answers nothing, while the database is away, and a list that answers an alert it derived with no first
# second.
def test_alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read() raises:
    var world = _halted()
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    rows.fail_reads(True)
    rows.fail_writes(True)
    var book = _book(rows)
    var station = Station()
    assert_equal(_list_halts(station, world, book), "db@" + String(at) + "; web@" + String(at))
    assert_equal(rows.held(), 0)


# Proves: an alert of host health (the kinds the rows' key, with no finding, cannot tell apart) is observed over rows with the second of
# its observation and logged, but makes no row, while the halts beside it make theirs; a later observation and a list answer it with the
# same second and delete no row.
# Catches: an alert of host health noted in `alerts`, where two findings of one kind and host would be one row, and a list over rows that
# answers such an alert with a row it does not have.
def test_an_alert_of_host_health_makes_no_row_and_keeps_its_first_second() raises:
    var world = _halted()
    lone(world, "n1")
    assert_equal(told(world, "n1", "1.0"), "nothing")
    var at = world.rig.c.core.ops.unix_now()
    var rows = MemoryAlertRows()
    var book = _book(rows)
    var station = Station()
    var health = health_in("b7c1")
    health.filesystems.append(filesystem("/", 1))
    station.reads.health.note(HostId.parse("n1"), health^)

    var first = station.observe(world, book)
    assert_equal(_full(first), "filesystem_full//@" + String(at))
    assert_equal(rows.held(), 2)
    world.rig.at(2_100)
    var again = station.observe(world, book)
    assert_equal(_full(again), _full(first))
    assert_equal(rows.held(), 2)
    var listed = station.list(world, book)
    var got = String()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_STORAGE_FAILING:
            got = listed.alerts[i].finding + "@" + String(listed.alerts[i].first_observed_unix)
    assert_equal(got, "filesystem_full//@" + String(at))
    assert_equal(rows.held(), 2)


def _full(observed: List[Observed]) -> String:
    var out = String()
    for i in range(len(observed)):
        if observed[i].alert.subject.kind == Kind.STORAGE_FAILING:
            out = observed[i].alert.subject.finding + "@" + String(observed[i].first_unix)
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
