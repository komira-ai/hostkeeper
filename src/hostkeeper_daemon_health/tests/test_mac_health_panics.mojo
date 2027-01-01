# =============================================================================
# test_mac_health_panics.mojo -- a Mac's panic reports read as the daemon reads them: a fake report directory read once each, the
# mark following the directory, history on the first read, a listing refused or absent, a report that cannot be read, and the
# newest reports only.
# =============================================================================
#
# The port of 5 of the 16 tests of crates/hostkeeper-daemon/tests/mac_health.rs (the same names): a_first_read_holds_each_panic_once_
# and_older_ones_as_history, reports_read_before_are_not_read_again_and_the_mark_follows_the_directory, a_report_that_cannot_be_read_
# is_unreadable_and_tried_again, a_refused_listing_is_unreadable_and_an_absent_directory_is_empty and the_mark_keeps_the_newest_
# reports_only. The others are in test_mac_health_shutdown.mojo (the unexpected restart) and test_mac_health_sources.mojo (the
# capacity, the periods, a Mac's sources, the host directory).
#
# Not ported: none of these. Fixtures: `tests/fixtures/mac_health` staged at `fixtures/mac_health`.
#
# Where the Mojo differs from the Rust: the directory is `FakeReports` of `testing_mac`; an error of the directory is an `IoError`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX, HISTORY_SECS
from hostkeeper_daemon_health.hardware_sources import poll
from hostkeeper_daemon_health.mac_health import MAX_MARKED, PanicSource
from hostkeeper_daemon_health.mac_panic import PANIC_SOURCE
from hostkeeper_daemon_health.testing_core import Keeper, NotesLog, Says, ids, joined, padded
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_mac import (
    BOOT,
    FakeReports,
    MODIFIED,
    NOW,
    assert_state,
    fixture_bytes,
    mac_keeper,
    ok_status,
    unreadable_status,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_proto.host_health import HardwareSeverity


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _poll(mut source: PanicSource[NotesLog, Says, FakeReports], keeper: Keeper) -> Int:
    return poll(source, keeper, TestUnixClock(NOW))


# Proves a first read holds each panic of the directory once (the `.panic` and `.ips` reports of one panic as one record, an app's
# crash and a file of another kind as none), the most severe first, a report older than the history window as `info` history, and
# says the source is read. Catches a panic held twice, an app's crash held, or a first read's old panic raised as a fresh one.
def test_a_first_read_holds_each_panic_once_and_older_ones_as_history() raises:
    var dir = Scratch.new("mac-panics-first")
    var reports = FakeReports.with_files(_names("serror.panic", "serror-copy.ips", "amcc.ips", "app-crash.ips"))
    reports.add("notes.txt", "panic(cpu 0 caller 0x1): not a report".as_bytes(), MODIFIED)
    reports.add("old.panic", Span(fixture_bytes("text.panic")), NOW - HISTORY_SECS - 1)
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var panics = PanicSource(keeper.copy(), reports.copy())
    assert_equal(_poll(panics, keeper), 3, "three records held")
    var health = keeper.health()
    assert_equal(
        joined(ids(health)),
        "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44,panic:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0,panic:file:388c34265b1d2abb",
    )
    assert_equal(health.events[2].severity.value, HardwareSeverity.HARDWARE_SEVERITY_INFO)
    assert_equal(health.events[2].message, String(HISTORY_PREFIX) + "Kernel panic (software)")
    assert_state(health, PANIC_SOURCE, ok_status(), "")
    assert_equal(
        joined(reports.reads()),
        "serror.panic,serror-copy.ips,app-crash.ips,amcc.ips,old.panic",
        "the newest first; a file of another kind is not read",
    )
    assert_equal(
        keeper.mark(PANIC_SOURCE).value(), "amcc.ips\napp-crash.ips\nold.panic\nserror-copy.ips\nserror.panic"
    )
    _ = dir^


# Proves a report read before is not read again while it stays, a new one is read alone, the mark drops a report that left the
# directory, and records written by the coordinator are not held again by a later read. Catches a report read at every read, or a
# mark that never forgets.
def test_reports_read_before_are_not_read_again_and_the_mark_follows_the_directory() raises:
    var dir = Scratch.new("mac-panics-again")
    var reports = FakeReports.with_files(_names("serror.panic", "app-crash.ips"))
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var panics = PanicSource(keeper.copy(), reports.copy())
    assert_equal(_poll(panics, keeper), 1)
    keeper.written(ids(keeper.health()))
    assert_equal(_poll(panics, keeper), 0)
    assert_equal(len(reports.reads()), 2, "nothing read again")
    assert_equal(len(keeper.health().events), 0, "nothing held again")
    reports.add("kext.panic", Span(fixture_bytes("kext.panic")), MODIFIED)
    assert_equal(_poll(panics, keeper), 1)
    assert_equal(joined(ids(keeper.health())), "panic:12345678-90ab-cdef-1234-567890abcdef")
    assert_equal(len(reports.reads()), 3)
    reports.remove("serror.panic")
    assert_equal(_poll(panics, keeper), 0)
    assert_equal(keeper.mark(PANIC_SOURCE).value(), "app-crash.ips\nkext.panic")
    _ = dir^


# Proves a report that cannot be read makes the source unreadable, naming it, while the others are read and held; it is left out
# of the mark, and read at the next read once it can be. Catches one bad report hiding the others, or a report given up for good.
def test_a_report_that_cannot_be_read_is_unreadable_and_tried_again() raises:
    var dir = Scratch.new("mac-panics-retry")
    var reports = FakeReports.with_files(_names("amcc.ips", "serror.panic"))
    reports.refuse_read("amcc.ips", True)
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var panics = PanicSource(keeper.copy(), reports.copy())
    assert_equal(_poll(panics, keeper), 1, "the other report is held")
    assert_state(keeper.health(), PANIC_SOURCE, unreadable_status(), "amcc.ips not read: the read is refused")
    assert_equal(keeper.mark(PANIC_SOURCE).value(), "serror.panic")
    reports.refuse_read("amcc.ips", False)
    assert_equal(_poll(panics, keeper), 1)
    assert_state(keeper.health(), PANIC_SOURCE, ok_status(), "")
    assert_equal(
        joined(ids(keeper.health())),
        "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44,panic:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0",
    )
    _ = dir^


# Proves a directory that cannot be listed is the source `unreadable` with its reason and keeps no mark, one that is not there is
# read with no reports, and a listing that works again says the source is read. Catches a refused listing read as a directory with
# no panics, or a missing directory read as a failure.
def test_a_refused_listing_is_unreadable_and_an_absent_directory_is_empty() raises:
    var dir = Scratch.new("mac-panics-refused")
    var reports = FakeReports.with_files(_names("serror.panic"))
    reports.refuse_list(Optional[IoError](IoError.own(IoError.PERMISSION_DENIED, "the listing is refused")))
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var panics = PanicSource(keeper.copy(), reports.copy())
    assert_equal(_poll(panics, keeper), 0)
    assert_state(keeper.health(), PANIC_SOURCE, unreadable_status(), "not listed: the listing is refused")
    assert_false(Bool(keeper.mark(PANIC_SOURCE)))
    reports.refuse_list(Optional[IoError](IoError.own(IoError.NOT_FOUND, "no such directory")))
    assert_equal(_poll(panics, keeper), 0)
    assert_state(keeper.health(), PANIC_SOURCE, ok_status(), "")
    assert_equal(keeper.mark(PANIC_SOURCE).value(), "")
    reports.refuse_list(Optional[IoError]())
    assert_equal(_poll(panics, keeper), 1)
    _ = dir^


# Proves only the newest `MAX_MARKED` reports are read and marked, so the mark never grows past its bound and the older reports
# past it are not read at every read. Catches a mark that grows with the directory, or old reports read at every read.
def test_the_mark_keeps_the_newest_reports_only() raises:
    var dir = Scratch.new("mac-panics-bound")
    var reports = FakeReports()
    var crash = fixture_bytes("app-crash.ips")
    var amcc = fixture_bytes("amcc.ips")
    for n in range(MAX_MARKED + 3):
        reports.add("crash-" + padded(String(n), 4, "0") + ".ips", Span(amcc) if n < 3 else Span(crash), MODIFIED + UInt64(n))
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var panics = PanicSource(keeper.copy(), reports.copy())
    assert_equal(_poll(panics, keeper), 0)
    assert_equal(_poll(panics, keeper), 0, "nor at the next read")
    var read = reports.reads()
    assert_equal(len(read), MAX_MARKED)
    for i in range(len(read)):
        assert_true(read[i] != "crash-0000.ips")
    var names = keeper.mark(PANIC_SOURCE).value().split("\n")
    assert_equal(len(names), MAX_MARKED)
    assert_equal(String(names[0]), "crash-0003.ips")
    assert_equal(String(names[len(names) - 1]), "crash-" + padded(String(MAX_MARKED + 2), 4, "0") + ".ips")
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
