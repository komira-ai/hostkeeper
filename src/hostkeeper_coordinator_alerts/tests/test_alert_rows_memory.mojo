# =============================================================================
# test_alert_rows_memory.mojo -- the book over the rows of `alerts` held in memory (alert_rows.mojo, book.mojo): what a note answers,
# which coordinator logs an alert, the forgetting of a cleared alert, a list that writes and logs nothing, the alerts of host health,
# and the book's fall back to its memory when the rows cannot be written or read.
# =============================================================================
#
# Runs the scenarios of testing_book.mojo over `MemoryAlertRows`, the scenarios test_alert_rows.mojo runs over the database
# (`PgAlerts`), so that the table in memory and the table in Postgres are held to one meaning. They are the tests of
# crates/hostkeeper-coordinator/src/store/postgres/tests/alert_rows.rs that a `Book` over rows can hold:
# `note_returns_first_unix_of_held_rows_and_marks_only_new_ones`, `alert_is_logged_once_when_two_coordinators_observe_in_turn`,
# `a_cleared_alert_is_forgotten_and_logged_again_when_it_returns`, `an_observation_over_a_lost_store_falls_back_to_memory`,
# `alerts_list_over_rows_writes_and_logs_nothing`, `alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read` and
# `an_alert_of_host_health_makes_no_row_and_keeps_its_first_second`, each over a `Book` (the coordinator's `observe_alerts` and
# `Alerts.List` that the Rust tests call are in test_alerts_observe_rows.mojo, which runs them again over a coordinator).
#
# Not ported: `alert_is_logged_once_when_two_coordinators_observe_at_once` (forty rounds of two threads at a barrier: there is no
# second thread in the port, the observation is a tick the caller drives; the insert's once-only is the table's `ON CONFLICT DO
# NOTHING`, held by the in-turn scenario and by test_alert_rows.mojo's note contract).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_alerts.alert_rows import AlertRows, Key, MemoryAlertRows, key
from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.testing_book import (
    UNIX,
    cleared,
    held_text,
    host_health_has_no_row,
    in_turn,
    listed,
    new_book,
    note_contract,
    service_halt,
    services_text,
)


# Proves: noting a found set answers each alert's first second and whether this note made its row (new ones with the second of the
# note, held ones with the held second), a subject twice in a set is new once, the rows of the alerts not found are deleted, an empty
# set deletes every row and a second past what the column holds is kept at its largest.
# Catches: a held alert reported as new (logged again), a new one reported as held (never logged), a first second that a later note
# overwrites, a duplicate that makes two rows, and rows of cleared alerts that stay.
def test_note_returns_first_unix_of_held_rows_and_marks_only_new_ones() raises:
    note_contract(MemoryAlertRows())


# Proves: two books over one table that observe the same two halts in turn log each once between them and answer the first second the
# rows hold, whichever clock the later one reads; the other way round once the rows are emptied.
# Catches: a coordinator that logs what the table holds already, and a first second that the later observation overwrites.
def test_alert_is_logged_once_when_two_coordinators_observe_in_turn() raises:
    in_turn(MemoryAlertRows())


# Proves: an alert whose condition ends is deleted from the rows by the next observation and logged again, first observed anew, when
# it returns; the other's row stays.
# Catches: a cleared alert whose row stays, so that it is never logged again when it returns.
def test_a_cleared_alert_is_forgotten_and_logged_again_when_it_returns() raises:
    cleared(MemoryAlertRows())


# Proves: over rows, a list writes and logs nothing, answers the rows' first second to a book that did not note the alert, and a list
# that derives fewer alerts deletes no row.
# Catches: a list that notes the alerts (a row made, or logged, by a read), and one that forgets the rows of alerts it does not derive.
def test_alerts_list_over_rows_writes_and_logs_nothing() raises:
    listed(MemoryAlertRows())


# Proves: an alert of host health makes no row and keeps its first second in the book's memory while the halts beside it make theirs;
# a later observation and a list answer the same second and delete no row.
# Catches: an alert of host health noted in `alerts`, and a list over rows that answers such an alert with a row it does not have.
def test_an_alert_of_host_health_makes_no_row_and_keeps_its_first_second() raises:
    host_health_has_no_row(MemoryAlertRows())


# Proves: a book whose rows cannot be written still logs each alert it finds, once, from its memory, answers them with its own clock,
# does not log them again at the next observation, and notes nothing in the rows; when the rows are written again it goes on with the
# rows' second for an alert they hold.
# Catches: an alert never logged while the database is away, an alert logged at every observation because the memory is not kept,
# and a row written by a store that was lost.
def test_an_observation_over_a_lost_store_falls_back_to_memory() raises:
    var rows = MemoryAlertRows()
    var book = new_book(rows)
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    var keys = List[Key]()
    keys.append(key(halts[0]))
    keys.append(key(halts[1]))
    rows.fail_writes(True)
    assert_equal(services_text(book.observe(halts, UNIX)), "db@0; web@0")
    assert_equal(len(book.logged), 2)
    assert_equal(services_text(book.observe(halts, UNIX + 15)), "db@0; web@0")
    assert_equal(len(book.logged), 2, "not logged again")
    assert_equal(held_text(rows, keys), "- -")
    assert_equal(rows.held(), 0)
    rows.fail_writes(False)
    assert_equal(services_text(book.observe(halts, UNIX + 30)), "db@30; web@30")
    assert_equal(rows.held(), 2)


# Proves: when the alert rows cannot be read or written (the sessions are gone), a list still answers every alert, from an observation made by this book with its own
# clock, logging what it is the first to find, and writes nothing to the rows it could not read.
# Catches: a list that fails, or answers nothing, while the database is away, and one that answers an alert with no first second.
def test_alerts_list_falls_back_to_an_observation_when_the_rows_cannot_be_read() raises:
    var rows = MemoryAlertRows()
    var book = new_book(rows)
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    rows.fail_reads(True)
    rows.fail_writes(True)
    assert_equal(services_text(book.list_with(halts, UNIX)), "db@0; web@0")
    assert_equal(len(book.logged), 2)
    assert_equal(rows.held(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
