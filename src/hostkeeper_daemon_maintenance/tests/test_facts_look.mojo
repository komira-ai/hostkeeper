# =============================================================================
# test_facts_look.mojo -- the sink of the maintenance look (`MaintenanceFacts`) over scripted collectors, a manual clock and a
# dispatcher that keeps each look until the test runs it: the reports, the reasons and the log lines are asserted by equality.
# =============================================================================
#
# Port of the look tests of crates/hostkeeper-daemon/src/maintenance_facts_tests.rs. Each test has its Rust counterpart under
# the same name, but `a_look_that_was_dropped_or_died_is_tried_again_at_the_next_report`, which here is the dropped half only
# (`a_look_that_was_dropped_is_tried_again_at_the_next_report`): a Mojo collector raises a text, which is a failed look, so a
# look cannot kill its worker. The join tests are in test_facts_join.mojo, the retry tests in test_facts_retry.mojo.
#
#  * the_first_report_starts_a_look_and_is_the_default_until_it_ends -- a report made before the look ends is the default one
#    and asks for no second look; after it ends the report is what it found, `looked_unix` the second it started, and the log
#    says what it found. Catches a report that waits for the look, one that starts a second look while the first runs, or a
#    time taken from the end of the look.
#  * a_due_update_appears_and_clears_at_the_next_look_an_hour_later -- a due kernel update appears, no look starts before
#    `LOOK_SECS` after the last one started and one does at that second, and the report then holds nothing due. Catches a
#    look that starts a second early or late, and a due item that outlives the look that cleared it.
#  * look_again_starts_a_look_at_once_also_while_one_runs -- `look_again` makes the next report start a look, and when called
#    while a look runs the look after it starts at the first report after it ends. Catches a request lost while a look runs.
#  * a_failing_collector_sets_look_failed_and_keeps_the_last_report -- the failing collector stops the look (the ones after it
#    are not asked), names itself in `look_failed`, leaves the rest of the report as the last good look left it, and is
#    logged; the next good look clears it. Catches a failed look that blanks the report or keeps asking collectors.
#  * a_long_reason_is_cut_and_a_first_look_that_fails_leaves_the_default_report -- a reason over the bound is cut to it, and a
#    first look that fails leaves the default report with the reason and `looked_unix` 0. Catches an unbounded reason.
#  * own_packages_that_cannot_be_read_fail_the_look_before_any_collector -- the look fails with `own packages: ` and the
#    reason, and no collector is asked. Catches a look that goes on without knowing hostkeeper's own packages.
#  * a_report_that_breaks_a_bound_fails_the_look -- seven Xcodes fail the look with `report: ` and the wire's bound, and the
#    report is not kept. Catches a report sent past a wire bound.
#  * a_look_that_was_dropped_is_tried_again_at_the_next_report -- a job its dispatcher drops ends the look, and the next
#    report starts it again instead of waiting an hour. Catches a dropped job that leaves the look marked as running.
#  * hostkeepers_own_packages_never_appear -- hostkeeper's own packages are never due, with or without an architecture
#    suffix, under the scope security and under all. Catches an own package reported due, or a suffix that hides it.
#  * only_a_host_with_a_collector_has_maintenance_facts -- `of_host` gives nothing for no collector and a sink for one, whose
#    own packages are read from the `placed.json` of the roots (a state directory with none holds `hostkeeper` alone).
#    Catches a host with nothing to look at that still announces facts, and a sink that reads other roots than it was given.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots
from hostkeeper_steps._sys import join

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode

from hostkeeper_daemon_maintenance.collect import Section, linux_item
from hostkeeper_daemon_maintenance.collect_proto import new_host, new_report, new_xcode
from hostkeeper_daemon_maintenance.facts import LOOK_SECS, of_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.report_bounds import MAX_LOOK_FAILED
from hostkeeper_daemon_maintenance.testing_collectors import (
    Found,
    ManualDispatch,
    ScriptedCollector,
    ScriptedSet,
    calls_notes,
    rig,
    simple,
)
from hostkeeper_daemon_maintenance.testing_look import (
    FixedOwn,
    RecordingLog,
    START,
    due_section,
    expect_report,
    labels_of,
    repeat,
    scratch,
)
from hostkeeper_daemon_maintenance.unix_source import UnixSource


def _one(first: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    return out^


def _two(first: String, second: String) -> List[String]:
    var out = _one(first)
    out.append(second.copy())
    return out^


def _five(a: String, b: String, c: String, d: String, e: String) -> List[String]:
    var out = _two(a, b)
    out.append(c.copy())
    out.append(d.copy())
    out.append(e.copy())
    return out^


def _labels_under(scope: LinuxScope) raises -> List[String]:
    """The labels due after one look under `scope`, over four updates and an own package `hostkeeper`."""
    var found = List[Found]()
    found.append(Found("nginx", True, False))
    found.append(Found("hostkeeper", True, False))
    found.append(Found("hostkeeper:amd64", True, True))
    found.append(Found("curl", False, False))
    var r = rig(ScriptedSet.of(ScriptedCollector.updating(found^, calls_notes())), FixedOwn.of(_one("hostkeeper")), scope)
    _ = r.sink.report()
    r.run_look()
    return labels_of(r.sink.report())


def test_the_first_report_starts_a_look_and_is_the_default_until_it_ends() raises:
    var calls = calls_notes()
    var host = new_host(os_name="ubuntu", os_version="24.04", running_kernel="6.8.0-1")
    var item = linux_item("openssl", "3.0.1", "3.0.2", True, False)
    var due = List[DueItem]()
    due.append(item.copy())
    var section = Section(host.copy(), List[InstalledXcode](), None, due^, 1)
    var r = simple(ScriptedSet.of(ScriptedCollector.answering("apt", section^, calls)))
    expect_report(r.sink.report(), new_report())
    assert_equal(r.dispatch.pending(), 1)
    expect_report(r.sink.report(), new_report())
    assert_equal(r.dispatch.pending(), 1)
    assert_equal(len(calls.lines()), 0)
    r.run_look()
    var expected = new_report()
    expected.host = Optional(host.copy())
    expected.due.append(item.copy())
    expected.looked_unix = START
    expected.unparsed_lines = 1
    expect_report(r.sink.report(), expected)
    assert_equal(r.dispatch.pending(), 0)
    assert_equal(r.log.lines(), _one("maintenance: looked: 1 due, 1 unparsed lines"))


def test_a_due_update_appears_and_clears_at_the_next_look_an_hour_later() raises:
    var calls = calls_notes()
    var kernel = linux_item("linux-image-6.8.0-2", "6.8.0-1", "6.8.0-2", True, True)
    var items = List[DueItem]()
    items.append(kernel.copy())
    var collector = ScriptedCollector.answering("apt", due_section(items^), calls)
    var r = simple(ScriptedSet.of(collector))
    _ = r.sink.report()
    r.run_look()
    var first = r.sink.report()
    assert_equal(len(first.due), 1)
    assert_equal(first.due[0].label, "linux-image-6.8.0-2")
    collector.succeed(Section.empty())
    r.clock.advance(LOOK_SECS - 1)
    assert_equal(len(r.sink.report().due), 1)
    assert_equal(r.dispatch.pending(), 0)
    r.clock.advance(1)
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)
    r.run_look()
    var report = r.sink.report()
    assert_equal(len(report.due), 0)
    assert_equal(report.looked_unix, START + LOOK_SECS)
    assert_equal(calls.lines(), _two("apt", "apt"))


def test_look_again_starts_a_look_at_once_also_while_one_runs() raises:
    var calls = calls_notes()
    var r = simple(ScriptedSet.of(ScriptedCollector.answering("apt", Section.empty(), calls)))
    _ = r.sink.report()
    r.run_look()
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 0)
    r.sink.look_again()
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)
    r.sink.look_again()
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)
    r.run_look()
    assert_equal(r.dispatch.pending(), 0)
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)
    r.run_look()
    var expected_calls = _two("apt", "apt")
    expected_calls.append("apt")
    assert_equal(calls.lines(), expected_calls)


def test_a_failing_collector_sets_look_failed_and_keeps_the_last_report() raises:
    var calls = calls_notes()
    var item = linux_item("openssl", "3.0.1", "3.0.2", True, False)
    var items = List[DueItem]()
    items.append(item.copy())
    var first = ScriptedCollector.answering("host", due_section(items^), calls)
    var second = ScriptedCollector.answering("apt", Section.empty(), calls)
    var third = ScriptedCollector.answering("reboot", Section.empty(), calls)
    var r = simple(ScriptedSet.of3(first, second, third))
    _ = r.sink.report()
    r.run_look()
    var kept = r.sink.report()
    assert_equal(len(kept.due), 1)
    assert_equal(kept.due[0].label, "openssl")
    assert_equal(kept.look_failed, "")
    second.fail("apt-get update failed with exit code 100: E: boom")
    r.clock.advance(LOOK_SECS)
    _ = r.sink.report()
    r.run_look()
    var expected = kept.copy()
    expected.look_failed = "apt: apt-get update failed with exit code 100: E: boom"
    expect_report(r.sink.report(), expected)
    assert_equal(calls.lines(), _five("host", "apt", "reboot", "host", "apt"))
    assert_equal(
        r.log.lines(),
        _two(
            "maintenance: looked: 1 due, 0 unparsed lines",
            "error: maintenance: the look failed: apt: apt-get update failed with exit code 100: E: boom",
        ),
    )
    second.succeed(Section.empty())
    r.clock.advance(LOOK_SECS)
    _ = r.sink.report()
    r.run_look()
    var cleared = r.sink.report()
    assert_equal(cleared.look_failed, "")
    assert_equal(cleared.looked_unix, START + 2 * LOOK_SECS)


def test_a_long_reason_is_cut_and_a_first_look_that_fails_leaves_the_default_report() raises:
    var calls = calls_notes()
    var r = simple(ScriptedSet.of(ScriptedCollector.failing("dnf", repeat("x", 500), calls)))
    _ = r.sink.report()
    r.run_look()
    var reason = String(("dnf: " + repeat("x", 500))[byte=0:MAX_LOOK_FAILED])
    var expected = new_report()
    expected.look_failed = reason.copy()
    expect_report(r.sink.report(), expected)
    assert_equal(r.log.lines(), _one("error: maintenance: the look failed: " + reason))


def test_own_packages_that_cannot_be_read_fail_the_look_before_any_collector() raises:
    var calls = calls_notes()
    var r = rig(
        ScriptedSet.of(ScriptedCollector.answering("apt", Section.empty(), calls)),
        FixedOwn.failing("placed.json is damaged"),
        LinuxScope(LinuxScope.SECURITY),
    )
    _ = r.sink.report()
    r.run_look()
    assert_equal(r.sink.report().look_failed, "own packages: placed.json is damaged")
    assert_equal(len(calls.lines()), 0)
    assert_equal(r.log.lines(), _one("error: maintenance: the look failed: own packages: placed.json is damaged"))


def test_a_report_that_breaks_a_bound_fails_the_look() raises:
    var calls = calls_notes()
    var xcodes = List[InstalledXcode]()
    for _ in range(7):
        xcodes.append(new_xcode())
    var section = Section(new_host(), xcodes^, None, List[DueItem](), 0)
    var r = simple(ScriptedSet.of(ScriptedCollector.answering("mac", section^, calls)))
    _ = r.sink.report()
    r.run_look()
    var expected = new_report()
    expected.look_failed = "report: xcodes holds 7 entries, more than 6"
    expect_report(r.sink.report(), expected)


def test_a_look_that_was_dropped_is_tried_again_at_the_next_report() raises:
    var calls = calls_notes()
    var r = simple(ScriptedSet.of(ScriptedCollector.answering("apt", Section.empty(), calls)))
    _ = r.sink.report()
    assert_true(r.dispatch.drop_next())
    _ = r.sink.report()
    assert_equal(r.dispatch.pending(), 1)
    expect_report(r.sink.report(), new_report())
    assert_equal(len(calls.lines()), 0)
    assert_equal(len(r.log.lines()), 0)
    r.run_look()
    assert_equal(r.sink.report().looked_unix, START)
    assert_equal(calls.lines(), _one("apt"))


def test_hostkeepers_own_packages_never_appear() raises:
    assert_equal(_labels_under(LinuxScope(LinuxScope.SECURITY)), _one("nginx"))
    assert_equal(_labels_under(LinuxScope(LinuxScope.ALL)), _two("nginx", "curl"))


def test_only_a_host_with_a_collector_has_maintenance_facts() raises:
    var dir = scratch("facts-of-host")
    var roots = Roots(dir, join(dir, "units"), join(dir, "packages"))
    var clock = UnixSource.manual(START)
    var dispatch = ManualDispatch()
    var log = RecordingLog()
    var none = of_host(
        ScriptedSet(),
        roots.copy(),
        RealFs("/"),
        LinuxScope(LinuxScope.SECURITY),
        clock.copy(),
        dispatch.copy(),
        log.copy(),
    )
    assert_false(Bool(none))
    var found = List[Found]()
    found.append(Found("hostkeeper", True, False))
    found.append(Found("openssl", True, False))
    var facts = of_host(
        ScriptedSet.of(ScriptedCollector.updating(found^, calls_notes())),
        roots.copy(),
        RealFs("/"),
        LinuxScope(LinuxScope.SECURITY),
        clock.copy(),
        dispatch.copy(),
        log.copy(),
    )
    assert_true(Bool(facts))
    _ = facts.value().report()
    assert_true(dispatch.run_next())
    assert_equal(labels_of(facts.value().report()), _one("openssl"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
