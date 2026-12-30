# =============================================================================
# test_maintain_edges_a.mojo -- the edges of a host's maintenance turn, first half: a release that changes between the plan and a
# step, a launcher that cannot stop or start a unit, and what each shape of a hook's last line says in the reason.
# =============================================================================
#
# The port of the first ten tests of crates/hostkeeper-daemon/tests/maintain_edges.rs (the other ten are test_maintain_edges_b.mojo;
# the twenty-first, which needs the heartbeat's link, is H18's):
#   * test_a_service_whose_current_is_gone_at_its_drain_is_passed_over: the turn stopped before `alpha`'s drain, `alpha`'s `current`
#     removed; the resumed turn launches nothing for `alpha` and ends done. Catches a service whose `current` is gone by the time
#     its drain is due being launched or failing the turn.
#   * test_a_release_that_lost_its_drain_after_the_plan_is_not_drained: `alpha` now names a `resume` and no `drain`; its drain
#     launches nothing and its resume is launched. Catches a service whose release lost its `drain` drained anyway.
#   * test_a_release_that_lost_its_resume_after_the_plan_is_not_resumed: `alpha` now names a `drain` and no `resume`; its drain is
#     launched and its resume launches nothing. Catches a service whose release lost its `resume` resumed anyway.
#   * test_only_a_service_that_names_both_steps_and_runs_is_planned: `alpha` names a drain alone, `beta` a resume alone, `delta` has
#     no `current`, `gamma` names both; only `gamma` is planned. Catches a plan that drains a service that names only one step, or
#     one that is not installed.
#   * test_a_drain_whose_old_unit_cannot_be_stopped_halts_before_the_launch: the stop before `alpha`'s drain fails, the drain is not
#     launched, the turn halts with the launcher's words. Catches a drain launched over a unit of the same name that cannot be
#     stopped.
#   * test_a_stage_whose_old_unit_cannot_be_stopped_defers_before_the_launch: the stop before `prepare` fails, so `prepare` is not
#     launched and the turn defers. Catches a stage launched over a unit that cannot be stopped.
#   * test_a_lost_unit_that_cannot_be_stopped_is_said_in_the_reason: `prepare` is lost and its unit cannot be stopped; the reason
#     says both. Catches a lost hook unit whose stop also fails being reported as stopped.
#   * test_a_drain_the_launcher_loses_or_cannot_start_halts_the_turn: each halts the turn with the launcher's words and the unit of
#     the drain is stopped after the launch. Catches a drain the launcher loses or cannot start read as anything but a failed drain.
#   * test_the_reason_of_a_stage_says_the_exit_and_what_the_last_line_reports: a report with a reason and no detail says the
#     reason, a report with no reason and a last line that is no report say the exit alone, a hook killed has no exit code to say.
#     Catches a stage's reason that is not made of the exit and what the hook's last line says.
#   * test_a_drain_that_exits_1_at_its_deadline_defers_and_before_or_with_76_halts: exit 1 with the clock past the 60 seconds defers
#     and puts `alpha` back; exit 1 before the deadline and exit 76 after it halt. Catches a drain that fails at its deadline
#     halted, and one that fails before it deferred.
#
# Deviations from the Rust, none of them a weaker assertion: the closures `during_additive` takes are effects (data);
# `additive_replies(service, [(code, line)])` is `additive_replies(service, codes, lines)`; a rig made per case is named by its
# case.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import join, unlink
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import RunStep

from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import deferred, halted, succeeded
from hostkeeper_daemon.testing_launcher import AdditiveFault, NoHook
from hostkeeper_daemon.testing_launcher_maintain import during_additive_advance_by, launched
from hostkeeper_daemon.testing_manifest import manifest_with
from hostkeeper_daemon.testing_maintain import (
    HOOK,
    ORDER,
    assert_record,
    count_of,
    done_over,
    draining,
    fleet,
    fresh_over,
    hooked,
    linux_kinds,
    maintain,
    order_of,
    resumed,
    services_of,
    stopped_after_the_stage,
    strings,
    terms,
)
from hostkeeper_daemon.testing_rig import PlainRig

comptime _DRAIN_ONLY = "drain = \"drain\""
"""The `[hook]` lines of a release that names a `drain` and no `resume`."""
comptime _RESUME_ONLY = "resume = \"resume\""
"""The `[hook]` lines of a release that names a `resume` and no `drain`."""


# Proves a turn stopped before `alpha`'s drain whose `alpha` loses its `current` is resumed passing `alpha` over (its drain and its
# resume launch nothing) and ends done with the record of a turn that drained every service. Catches a service whose `current` is
# gone by the time its drain is due being launched or failing the turn.
def test_a_service_whose_current_is_gone_at_its_drain_is_passed_over() raises:
    var rig = PlainRig.new("edges-current-gone", NoHook())
    fleet(rig)
    stopped_after_the_stage(rig, maintain(linux_kinds()))
    unlink(join(rig.packages_dir, "alpha/current"))
    assert_equal(resumed(rig), Driven.ended(Ending.done()))
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "beta drain", "hostkeeper cutover", "hostkeeper verify", "beta resume"),
    )
    assert_record(rig, done_over(strings("alpha", "beta")))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a service whose release now names a `resume` and no `drain` is not drained (its drain launches nothing) and its resume is
# launched. Catches a service whose release lost its `drain` after the plan being drained anyway.
def test_a_release_that_lost_its_drain_after_the_plan_is_not_drained() raises:
    var rig = PlainRig.new("edges-drain-lost", NoHook())
    fleet(rig)
    stopped_after_the_stage(rig, maintain(linux_kinds()))
    _ = rig.add_with("alpha", "2.0.0", manifest_with("alpha", "2.0.0", [String(_RESUME_ONLY)]))
    rig.link("alpha", "current", "2.0.0")
    assert_equal(resumed(rig), Driven.ended(Ending.done()))
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
            "beta resume",
            "alpha resume",
        ),
    )
    assert_record(rig, done_over(strings("alpha", "beta")))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a service whose release now names a `drain` and no `resume` has its drain launched and its resume launches nothing. Catches
# a service whose release lost its `resume` after the plan being resumed anyway.
def test_a_release_that_lost_its_resume_after_the_plan_is_not_resumed() raises:
    var rig = PlainRig.new("edges-resume-lost", NoHook())
    fleet(rig)
    stopped_after_the_stage(rig, maintain(linux_kinds()))
    _ = rig.add_with("alpha", "2.0.0", manifest_with("alpha", "2.0.0", [String(_DRAIN_ONLY)]))
    rig.link("alpha", "current", "2.0.0")
    assert_equal(resumed(rig), Driven.ended(Ending.done()))
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "alpha drain",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
            "beta resume",
        ),
    )
    assert_record(rig, done_over(strings("alpha", "beta")))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with `alpha` naming a `drain` alone, `beta` a `resume` alone, `delta` a package and no `current`, and `gamma` both,
# only `gamma` is in the record and launched. Catches a plan that drains a service that names only one of the two steps, or one
# that is not installed.
def test_only_a_service_that_names_both_steps_and_runs_is_planned() raises:
    var rig = PlainRig.new("edges-plan", NoHook())
    hooked(rig, "alpha", [String(_DRAIN_ONLY)])
    hooked(rig, "beta", [String(_RESUME_ONLY)])
    _ = rig.stage("delta", "1.0.0")
    draining(rig, "gamma", "1.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "gamma drain", "hostkeeper cutover", "hostkeeper verify", "gamma resume"),
    )
    assert_record(rig, done_over(strings("gamma")))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a stop before `alpha`'s drain that fails means the drain is not launched, the turn halts with the launcher's words and the
# record keeps `alpha` drained. Catches a drain launched over a unit of the same name the launcher cannot stop.
def test_a_drain_whose_old_unit_cannot_be_stopped_halts_before_the_launch() raises:
    var rig = PlainRig.new("edges-drain-stop", NoHook())
    draining(rig, "alpha", "1.0.0")
    rig.launcher.fail_stops("alpha")
    var daemon = rig.daemon()
    var why = "drain alpha: the launcher failed: updater-alpha-drain-1 could not be stopped"
    assert_equal(daemon.order(maintain(linux_kinds())), halted(why))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    var expected = fresh_over(strings("alpha"))
    expected.step = RunStep.drain()
    expected.drained = services_of(strings("alpha"))
    expected.halted = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a stop before `prepare` that fails means `prepare` is not launched and the turn defers with nothing drained. Catches a
# stage launched over a unit of the same name the launcher cannot stop.
def test_a_stage_whose_old_unit_cannot_be_stopped_defers_before_the_launch() raises:
    var rig = PlainRig.new("edges-stage-stop", NoHook())
    draining(rig, "alpha", "1.0.0")
    rig.launcher.fail_stops(String(HOOK))
    var daemon = rig.daemon()
    var why = "stage: the launcher failed: updater-hostkeeper-prepare-1 could not be stopped"
    assert_equal(daemon.order(maintain(linux_kinds())), deferred(why))
    assert_equal(len(launched(rig.launcher)), 0)
    var expected = fresh_over(strings("alpha"))
    expected.step = RunStep.done()
    expected.deferred = Optional[String](why)
    assert_record(rig, expected)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a `prepare` the launcher lost, whose unit cannot be stopped, is reported with both in the reason. Catches a lost hook unit
# whose stop also fails being reported as stopped.
def test_a_lost_unit_that_cannot_be_stopped_is_said_in_the_reason() raises:
    var rig = PlainRig.new("edges-lost-unstoppable", NoHook())
    rig.launcher.additive_fault_of(String(HOOK), AdditiveFault.LOST_UNSTOPPABLE)
    var daemon = rig.daemon()
    var why = "stage: the launcher failed: the launcher failed: updater-hostkeeper-prepare-1 was lost; its unit updater-hostkeeper-prepare-1 was not stopped: the launcher failed: updater-hostkeeper-prepare-1 could not be stopped"
    assert_equal(daemon.order(maintain(linux_kinds())), deferred(why))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a drain the launcher loses and one it cannot start each halt the turn with the launcher's words, and the unit of the drain
# is stopped twice (before the launch and after it). Catches a drain the launcher loses or cannot start being read as anything but
# a failed drain.
def test_a_drain_the_launcher_loses_or_cannot_start_halts_the_turn() raises:
    var faults = List[AdditiveFault]()
    var reasons = List[String]()
    faults.append(AdditiveFault.LOST)
    reasons.append("drain alpha: the launcher failed: the launcher failed: updater-alpha-drain-1 was lost")
    faults.append(AdditiveFault.NO_START)
    reasons.append("drain alpha: the launcher failed: the hook did not start: no such file")
    for i in range(len(faults)):
        var rig = PlainRig.new("edges-drain-" + String(faults[i]), NoHook())
        draining(rig, "alpha", "1.0.0")
        rig.launcher.additive_fault_of("alpha", faults[i])
        var daemon = rig.daemon()
        assert_equal(daemon.order(maintain(linux_kinds())), halted(reasons[i]), String(faults[i]))
        assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "alpha drain"), String(faults[i]))
        assert_equal(count_of(rig.launcher.stops(), "updater-alpha-drain-1"), 2)
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a stage's reason is made of the exit and what the hook's last line reports: a report with a reason and no detail says the
# reason, a report with no reason and a last line that is no report say the exit alone, and a hook the launcher killed has no exit
# code to say. Catches a stage's reason that is not made of the exit and what the last line says.
def test_the_reason_of_a_stage_says_the_exit_and_what_the_last_line_reports() raises:
    var labels = strings("reason-only", "no-reason", "not-a-report")
    var lines = strings('{"class":"release","reason":"disk_full"}', '{"class":"release"}', "the disk is full")
    var reasons = strings("stage: exit 1, disk_full", "stage: exit 1", "stage: exit 1")
    for i in range(len(labels)):
        var rig = PlainRig.new("edges-stage-" + labels[i], NoHook())
        rig.launcher.additive_replies(String(HOOK), [1], [lines[i]])
        var daemon = rig.daemon()
        assert_equal(daemon.order(maintain(linux_kinds())), deferred(reasons[i]), labels[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here
    var rig = PlainRig.new("edges-stage-killed", NoHook())
    rig.launcher.additive_fault_of(String(HOOK), AdditiveFault.KILLED)
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), deferred("stage: ended with no exit code"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def _drain_that_exits(label: String, code: Int, spent: UInt64, mut ran: List[String]) raises -> Reply:
    """The answer of a turn over `alpha` with a drain deadline of 60 seconds, whose drain exits `code` after `spent` seconds on the
    clock; `ran` is what it launched."""
    var rig = PlainRig.new(label, NoHook())
    draining(rig, "alpha", "1.0.0")
    rig.launcher.additive_codes("alpha", [code])
    during_additive_advance_by(rig.launcher, rig.clock, "alpha", "drain", spent)
    var daemon = rig.daemon()
    var reply = daemon.order(order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](60))))
    ran = launched(rig.launcher)
    return reply^


# Proves exit 1 with the clock past the 60 seconds is the launcher's end at the bound, so the turn defers and puts `alpha` back,
# while exit 1 before the deadline and exit 76 after it are the hook's own, so the turn halts with `alpha` left drained. Catches a
# drain that fails at its deadline halted, and one that fails before it deferred.
def test_a_drain_that_exits_1_at_its_deadline_defers_and_before_or_with_76_halts() raises:
    var ran = List[String]()
    var reply = _drain_that_exits("edges-drain-1-late", 1, 60, ran)
    assert_equal(reply, deferred("drain alpha: the drain deadline passed: exit 1"))
    assert_equal(ran, strings("hostkeeper prepare", "alpha drain", "alpha resume"))
    reply = _drain_that_exits("edges-drain-1-early", 1, 59, ran)
    assert_equal(reply, halted("drain alpha: exit 1"))
    assert_equal(ran, strings("hostkeeper prepare", "alpha drain"))
    reply = _drain_that_exits("edges-drain-76-late", 76, 60, ran)
    assert_equal(reply, halted("drain alpha: exit 76"))
    assert_equal(ran, strings("hostkeeper prepare", "alpha drain"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
