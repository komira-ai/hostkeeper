# =============================================================================
# test_alerts_log_line.mojo -- the error line an alert is logged with, read from komira's log as it renders it (alerts.mojo
# `log_alert`).
# =============================================================================
#
# New: the Rust reads the process's log through `testutil::Log`; here the test owns a `SharedEngine`, parks it as the process's log,
# binds this thread as its worker 0, and drains the rendered lines of the observation, so the line asserted is the one the log
# emits and not the text `Book.logged` keeps. Each helper call installs, drains and resets the log on its own, before anything is
# asserted, so the process-global log is left clean whatever the assertions find.
#
# The lines are read minus their leading timestamp (ISO text with no space in it): the level, the module tag, the message `an alert`
# and the fields `key=value` in the order the call gives them, a string field without quotes.
# =============================================================================

from log import SharedEngine
from log.engine.log_manager import LogManager
from log.env_filter import EnvFilter
from log.levels import LEVEL_TRACE
from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_book import UNIX, halt_alert
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _without_timestamp(line: String) -> String:
    """`line` from the first space on: the timestamp has none, and ends there."""
    var bytes = line.as_bytes()
    var at = 0
    while at < len(bytes) and bytes[at] != UInt8(ord(" ")):
        at += 1
    var out = String()
    for i in range(at + 1, len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _observed_lines(mut book: Book[NoRows], alerts: List[Alert], unix: UInt64) raises -> List[String]:
    """The lines komira's log rendered for an observation of `alerts` by `book` at `unix`, without their timestamps. The log is
    installed for the observation and reset before this answers."""
    var filter = EnvFilter()
    filter.global_level = LEVEL_TRACE
    var engine = SharedEngine(num_workers=1, filter=filter^)
    # `_test_install_borrow` is komira's test seam for a log the test owns: `engine` lives to the end of this function and the log
    # is reset before it drops. There is no public install that hands the engine back to read its lines.
    LogManager._test_install_borrow(engine)
    engine.bind_worker_thread(UInt16(0))
    _ = book.observe(alerts, unix)
    var rendered = engine.drain_worker_to_lines(0, 64)
    LogManager._test_reset()
    var lines = List[String]()
    for i in range(len(rendered)):
        lines.append(_without_timestamp(rendered[i]))
    return lines^


def _claim() -> Alert:
    """An alert with every field of its subject set: what the line has to carry."""
    return Alert(
        Subject.of(
            Kind.DUPLICATE_CLAIM_PENDING, service="kbf", host="n1", version="2.0", request="r7", other_host="n2"
        ),
        "a claim of n1",
        Said(),
    )


# Proves: the observation that first finds an alert emits one line through komira's log, at level ERROR, tagged with the module of
# the alerts, saying `an alert`, with the `alert` token, the service, the host (`node_id`), the version, the request, the other host
# and the message as fields, in that order, none quoted.
# Catches: a line at another level or under another tag, a field missing, renamed, swapped or left empty, or an alert logged at the
# kind's name where its token is meant.
def test_the_first_observation_of_an_alert_emits_its_error_line() raises:
    var book = Book[NoRows](Thresholds())
    var found = List[Alert]()
    found.append(_claim())
    var lines = _observed_lines(book, found, UNIX)
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "ERROR [hostkeeper_coordinator_alerts.alerts] an alert alert=duplicate_claim service=kbf node_id=n1 version=2.0"
        " request_id=r7 other_host_id=n2 message=a claim of n1",
    )


# Proves: the same alert observed again emits no line, an alert that is new emits its own line and only that one, and the fields
# the alert does not name are empty in its line.
# Catches: an alert logged at every observation, or the lines of an alert already logged repeated beside a new one.
def test_an_alert_is_emitted_once_across_observations_and_a_new_alert_is_emitted_alone() raises:
    var book = Book[NoRows](Thresholds())
    var one = List[Alert]()
    one.append(_claim())
    assert_equal(len(_observed_lines(book, one, UNIX)), 1)
    assert_equal(len(_observed_lines(book, one, UNIX + 15)), 0)
    assert_equal(len(_observed_lines(book, one, UNIX + 30)), 0)

    var two = List[Alert]()
    two.append(_claim())
    two.append(halt_alert("d1"))
    var lines = _observed_lines(book, two, UNIX + 45)
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "ERROR [hostkeeper_coordinator_alerts.alerts] an alert alert=halt service=kbf node_id=d1 version=2.0 request_id="
        " other_host_id= message=kbf is halted by d1",
    )
    assert_equal(len(_observed_lines(book, two, UNIX + 60)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
