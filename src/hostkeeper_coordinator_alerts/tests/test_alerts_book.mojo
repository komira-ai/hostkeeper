# =============================================================================
# test_alerts_book.mojo -- the book of the alerts: an alert is logged once, when it first appears, and keeps the time it was first
# observed until it ends (book.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_book_tests.rs (1 of 1: an_alert_is_logged_once_when_it_appears_and_keeps_its_first_time).
# The Rust reads the process's log through `testutil::Log`; komira's log has no capture, so the test reads `Book.logged`, the text of
# each line the book logged (`alert_line`), and the line's own emission is the same `log_alert` call.
#
# New: `test_the_line_of_an_alert_names_its_token_and_what_it_concerns`, `test_a_book_with_no_alerts_forgets_every_alert`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject, alert_line
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_book import UNIX, count_lines, halt_alert
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _hosts(observed: List[Observed]) -> String:
    var out = String()
    for i in range(len(observed)):
        if i > 0:
            out += " "
        out += observed[i].alert.subject.host + "@" + String(observed[i].first_unix - UNIX)
    return out^


# Proves: an alert is logged once, at the first observation that finds it, as one error line with its `alert=` field and what it
# concerns; later observations keep when it was first observed and log nothing; one that ended is forgotten, and coming back it is
# logged again and first observed anew.
# Catches: an alert logged at every observation, never, or without its token; a first observation time that moves; an ended alert that
# keeps its old time.
def test_an_alert_is_logged_once_when_it_appears_and_keeps_its_first_time() raises:
    var book = Book[NoRows](Thresholds())
    var one = List[Alert]()
    one.append(halt_alert("d1"))
    var seen = book.observe(one, UNIX)
    assert_equal(len(seen), 1)
    assert_equal(seen[0].first_unix, UNIX)
    assert_true(seen[0].alert == halt_alert("d1"))
    assert_equal(len(book.logged), 1)
    assert_equal(
        book.logged[0],
        'kbf is halted by d1 alert="halt" service=kbf node_id=d1 version=2.0 request_id= other_host_id=',
    )

    var two = List[Alert]()
    two.append(halt_alert("d1"))
    two.append(halt_alert("d2"))
    assert_equal(_hosts(book.observe(two, UNIX + 15)), "d1@0 d2@15")
    assert_equal(len(book.logged), 2)

    var only_d2 = List[Alert]()
    only_d2.append(halt_alert("d2"))
    assert_equal(len(book.observe(only_d2, UNIX + 30)), 1)
    assert_equal(_hosts(book.observe(two, UNIX + 45)), "d1@45 d2@15")
    assert_equal(count_lines(book.logged, "node_id=d1"), 2)
    assert_equal(count_lines(book.logged, "node_id=d2"), 1)


# Proves: the line of an alert that names a request and the other host of a duplicate claim carries both after its token, the service
# and the host, in the fields' order, and an alert that names nothing carries empty fields.
# Catches: a field missing from the line, two fields swapped, or the token left unquoted.
def test_the_line_of_an_alert_names_its_token_and_what_it_concerns() raises:
    var claim = Alert(
        Subject.of(Kind.DUPLICATE_CLAIM_PENDING, host="n1", request="r7", other_host="n2"),
        "a claim of n1",
        Said(),
    )
    assert_equal(
        alert_line(claim),
        'a claim of n1 alert="duplicate_claim" service= node_id=n1 version= request_id=r7 other_host_id=n2',
    )
    var nothing = Alert(Subject.of(Kind.STORE_UNREACHABLE), "the database is away", Said())
    assert_equal(
        alert_line(nothing),
        'the database is away alert="store_unreachable" service= node_id= version= request_id= other_host_id=',
    )


# Proves: an observation that finds no alert forgets every one, so the alerts that return are logged again and first observed anew.
# Catches: a book that keeps the alerts of an observation that found nothing.
def test_a_book_with_no_alerts_forgets_every_alert() raises:
    var book = Book[NoRows](Thresholds())
    var one = List[Alert]()
    one.append(halt_alert("d1"))
    _ = book.observe(one, UNIX)
    assert_equal(len(book.observe(List[Alert](), UNIX + 15)), 0)
    assert_equal(_hosts(book.observe(one, UNIX + 30)), "d1@30")
    assert_equal(len(book.logged), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
