# =============================================================================
# test_alerts_rowless.mojo -- the alerts of host health are not noted in the rows of `alerts`: the rows' key has no finding, and a
# coordinator of the release before deletes the rows of the kinds it did not derive (alert_rows.mojo, book.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_rowless_tests.rs (2 of 2: the_rows_are_given_the_keys_of_the_alerts_they_hold_alone,
# a_host_health_alert_keeps_its_first_second_beside_the_alerts_of_the_rows). The rows' own tests are test_alert_rows.mojo and
# test_alert_rows_memory.mojo.
#
# New: `test_the_key_of_an_alert_holds_the_group_in_the_service_column` (the row key that alerts_updates_tests.rs's
# the_row_key_holds_the_group_in_the_service_column asserts over the listing, asserted over `key`),
# `test_keys_of_two_subjects_that_differ_in_one_text_differ`, `test_no_rows_refuse_a_read_and_a_note`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_alerts.alert_rows import AlertRowsFailure, Key, NoRows, key, rowed_keys
from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_book import UNIX, alert_of, count_lines, firsts_text
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _found(*alerts: Alert) -> List[Alert]:
    var out = List[Alert]()
    for one in alerts:
        out.append(one.copy())
    return out^


# Proves: of a found set that mixes kinds the rows hold and kinds they do not, only the keys of the first reach the rows, in the order
# the alerts are in; a set of host-health alerts alone reaches them as no key at all.
# Catches: a host-health alert noted in the rows, where its key (six texts with no finding) would be shared by two findings of one kind
# and host, and would be deleted by a coordinator of the release before.
def test_the_rows_are_given_the_keys_of_the_alerts_they_hold_alone() raises:
    var halt = alert_of(Kind.HALT, "", "", "halted")
    var silent = alert_of(Kind.SILENT_HOST, "n1", "", "silent")
    var fault = alert_of(Kind.HARDWARE_FAULT, "n1", "x/DIMM D1", "a DIMM")
    var other = alert_of(Kind.HARDWARE_FAULT, "n1", "x/DIMM D2", "another DIMM")
    var full = alert_of(Kind.STORAGE_FAILING, "n1", "filesystem_full//", "full")
    var all = _found(halt, fault, silent, other, full)
    var keys = rowed_keys(all)
    assert_equal(len(keys), 2)
    assert_true(keys[0] == key(halt))
    assert_true(keys[1] == key(silent))
    assert_equal(len(rowed_keys(_found(fault, full))), 0)
    assert_equal(len(rowed_keys(List[Alert]())), 0)


# Proves: a book with no rows answers a mix of alerts in the order it was given, a host-health alert keeps the second it was first
# observed through later observations while one of the rows' kinds sits beside it, each is logged once when it first appears (a second
# finding of one kind and host is logged on its own), and a host-health alert that ends and comes back is first observed anew.
# Catches: a host-health alert logged at every observation (its memory not kept), a first second that moves, an answer reordered by the
# split between the kinds the rows hold and those they do not, and two findings of one kind and host taken for one alert.
def test_a_host_health_alert_keeps_its_first_second_beside_the_alerts_of_the_rows() raises:
    var book = Book[NoRows](Thresholds())
    var silent = alert_of(Kind.SILENT_HOST, "n1", "", "n1 is silent")
    var fault = alert_of(Kind.HARDWARE_FAULT, "n1", "x/DIMM D1", "n1: a DIMM")
    var other = alert_of(Kind.HARDWARE_FAULT, "n1", "x/DIMM D2", "n1: another DIMM")
    var first = UNIX
    var second = UNIX + 15
    var third = UNIX + 30

    var one = book.observe(_found(fault, silent), first)
    assert_equal(firsts_text(one), "n1/x/DIMM D1@0; n1/@0")
    var two = book.observe(_found(other, fault, silent), second)
    assert_equal(firsts_text(two), "n1/x/DIMM D2@15; n1/x/DIMM D1@0; n1/@0")
    assert_equal(count_lines(book.logged, "n1: a DIMM"), 1)
    assert_equal(count_lines(book.logged, "n1: another DIMM"), 1)
    assert_equal(count_lines(book.logged, "n1 is silent"), 1)

    # The first finding ends, and comes back: logged again, first observed anew.
    _ = book.observe(_found(other, silent), third)
    var back = book.observe(_found(other, fault), third + 15)
    assert_equal(firsts_text(back), "n1/x/DIMM D2@15; n1/x/DIMM D1@45")
    assert_equal(count_lines(book.logged, "n1: a DIMM"), 2)
    assert_equal(count_lines(book.logged, "n1: another DIMM"), 1)


# Proves: the key of an alert that names a host group holds the group in the service column and the service when it names none; the
# kind's log token leads it and the host, the version, the request and the other host follow.
# Catches: a group alert keyed by the service of its hosts, which would make two groups' alerts one row.
def test_the_key_of_an_alert_holds_the_group_in_the_service_column() raises:
    var grouped = Alert(
        Subject.of(Kind.UPDATES_DUE, service="kbf", group="canary", host="n1", version="2.0", request="r1", other_host="n2"),
        "updates due",
        Said(),
    )
    assert_true(key(grouped) == Key("updates_due", "canary", "n1", "2.0", "r1", "n2"))
    var plain = Alert(Subject.of(Kind.HALT, service="kbf"), "halted", Said())
    assert_true(key(plain) == Key("halt", "kbf"))


# Proves: two keys that differ in one text only are different keys, and two that cut their texts in other places are too.
# Catches: a key compared by its texts run together, where ("ab", "c") and ("a", "bc") would be one row.
def test_keys_of_two_subjects_that_differ_in_one_text_differ() raises:
    assert_false(Key("halt", "web", "n1") == Key("halt", "web", "n1", other_host="n9"))
    assert_false(Key("halt", "ab", "c") == Key("halt", "a", "bc"))
    assert_true(Key("halt", "web", "n1") == Key("halt", "web", "n1"))
    assert_true(Key("halt", "web") != Key("halt", "db"))
    assert_equal(String(Key("halt", "web")), "Key(halt, web, , , , )")


# Proves: a book with no rows never asks them, and asking `NoRows` is a refusal that says there are none.
# Catches: a book over no rows that answers a read as an empty table.
def test_no_rows_refuse_a_read_and_a_note() raises:
    var rows = NoRows()
    var read = String()
    try:
        _ = rows.firsts(List[Key]())
    except why:
        read = String(why)
    assert_equal(read, "there are no alert rows")
    var wrote = String()
    try:
        _ = rows.note(List[Key](), 1)
    except why:
        wrote = String(why)
    assert_equal(wrote, "there are no alert rows")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
