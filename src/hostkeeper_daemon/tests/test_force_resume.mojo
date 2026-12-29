# =============================================================================
# test_force_resume.mojo -- a force's record as its journal: a crash anywhere in a force resumes it from the top of its record, a
# resend is answered from it, its verdict is what the heartbeat reads, and a switch of `current` is followed by the prune.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/force_resume.rs, all six tests:
# a_forced_host_that_crashes_resumes_the_force, a_resend_of_a_finished_force_is_answered_from_the_record,
# force_reports_its_verdict_in_the_next_heartbeat_read, force_prunes_to_current_and_previous_only_when_current_moved,
# the_start_pass_resumes_a_force_and_runs_no_hook_for_it and a_resumed_force_keeps_the_furthest_phase_it_reached.
# API_index.md counts five and names `force_reports_its_verdict_in_the_next_heartbeat_read` as one that reads the links row; the
# Rust test reads only `Daemon.status()` and `ServiceStatus.forced()` (no `hostkeeper_link` type), so it is ported here too.
# Nothing is left out.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * Rust `crash_at(Some(point), counter)` is `StoreSeam.crashing(CrashGate.across(point))`, and `crash_at(None, counter)` with
#     the write count read afterwards is `StoreSeam.crashing(CrashGate.never())` and `gate.before_writes()`.
#   * Each of the sixteen crash points of the first test runs on a host of its own, named by the point (no shared scratch).
#   * The Rust compares `placed.json` as a JSON value and every link of the host; `HostState` of the harness compares the same
#     things (`host_state`).
#   * The record of the last test is edited by the harness's `corrupt_force_target`, which changes only `force.target_version`.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_steps._sys import list_names, lstat, mkdir_p
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceVerdict
from hostkeeper_steps.record import CrashPoint, Finished, State
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.boot import boot_pass_into
from hostkeeper_daemon.boot_types import BootReport, Outcome
from hostkeeper_daemon.files import WriteGate, WriteStep
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import ForcedResult, Reply, ServiceStatus
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_force import UNIT, WEB, corrupt_force_target, failed, host_state
from hostkeeper_daemon.testing_host import StdHost, TestDaemon, runs, unit
from hostkeeper_daemon.testing_prune import RecordingPrune


def _list(*items: String) -> List[String]:
    """The given texts as one list."""
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _is_refused(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is a refusal or an interruption with the token `refusal`."""
    var got = reply.refusal()
    return Bool(got) and got.value() == refusal


def _web(host: StdHost, version: String) raises:
    """`version` of `web`, with the manifest every rule accepts, published in the host's repository."""
    _ = host.pin(WEB, version)


def _installed(label: String) raises -> StdHost:
    """`web` at 1.0.0, forced there, with 2.0.0 beside it: a target that drops a `run` unit of 1.0.0 and adds one."""
    var host = StdHost.new(label)
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT, unit(WEB, "gone"))))
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT, unit(WEB, "new"))))
    host.forced(host.daemon(), "1.0.0", 1)
    return host^


def _restarted(host: StdHost) raises -> Reply:
    """The daemon restarted on the host's state: its start pass, then the coordinator's resend of the force of 2.0.0, whose answer
    is returned."""
    var booted = host.booted()
    var daemon = booted[0].copy()
    return daemon.order(host.force(WEB, "2.0.0", 2, 0))


def _succeeded_now_or_before(reply: Reply) -> Bool:
    """Whether `reply` is a force that `Succeeded`, now or by an earlier answer of the record."""
    return reply.kind == Reply.FINISHED and reply.verdict == Verdict.succeeded(False) and not Bool(reply.reason)


# Proves a crash before and after each of the eight writes of the force record (one per phase), each followed by a restart and
# the resend of the order, ends `Succeeded` with `current`, `previous`, every link of the service manager, `placed.json` and the
# active units as an uninterrupted force leaves them; the uninterrupted force makes exactly eight writes.
#
# Catches a part of a force that is not safe to run twice, or a record that does not let the force resume.
def test_a_forced_host_that_crashes_resumes_the_force() raises:
    var base = _installed("force-crash-base")
    var counter = CrashGate.never()
    var counting = base.daemon().with_stores(StoreSeam.crashing(counter.copy()))
    assert_equal(counting.order(base.force(WEB, "2.0.0", 2, 0)), succeeded())
    var expected = host_state(base)
    var writes = counter.before_writes()
    assert_equal(writes, 8)
    for n in range(1, writes + 1):
        for after in range(2):
            var point = CrashPoint.after_write(UInt64(n)) if after == 1 else CrashPoint.before_write(UInt64(n))
            var host = _installed("force-crash-" + String(n) + ("-after" if after == 1 else "-before"))
            var seam = StoreSeam.crashing(CrashGate.across(point))
            var first = host.daemon().with_stores(seam^).order(host.force(WEB, "2.0.0", 2, 0))
            assert_true(_is_refused(first, Refusal.STORE_FAILED), String(point) + ": " + String(first))
            var reply = _restarted(host)
            assert_true(_succeeded_now_or_before(reply), String(point) + ": " + String(reply))
            assert_true(host_state(host) == expected, String(point) + ": the host is not as an uninterrupted force leaves it")


# Proves a resend of a finished force is answered from the record with nothing placed or asked; the same try for another
# version is `try_conflict` naming the record's try; a lower try is `stale_try`; and an `update` with the force's try and package
# is `try_conflict` too.
#
# Catches a resend that runs a finished force again, or try rules a force does not keep.
def test_a_resend_of_a_finished_force_is_answered_from_the_record() raises:
    var host = StdHost.new("force-resend")
    var daemon = host.daemon()
    _web(host, "2.0.0")
    _web(host, "2.1.0")
    host.forced(daemon, "2.0.0", 3)
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 3, 0)),
        Reply.finished(Verdict.succeeded(False), Optional[String](), True),
    )
    assert_equal(
        daemon.order(host.force(WEB, "2.1.0", 3, 0)),
        Reply.refused(Refusal.TRY_CONFLICT, "force 2.1.0 try 3 of web; the step record holds try 3"),
    )
    var stale = daemon.order(host.force(WEB, "2.1.0", 2, 0))
    assert_true(_is_refused(stale, Refusal.STALE_TRY), String(stale))
    var hooked = daemon.order(host.update(WEB, "2.0.0", 3))
    assert_true(_is_refused(hooked, Refusal.TRY_CONFLICT), String(hooked))
    assert_equal(len(host.placed_log.log().events()), 0)
    assert_equal(len(host.launcher.runs()), 0)


def _forced_of(daemon: TestDaemon) raises -> Optional[ForcedResult]:
    """The forced verdict of `web` as the status read model has it."""
    var status = daemon.status()
    for i in range(len(status.services)):
        if status.services[i].service.as_str() == WEB:
            return status.services[i].forced()
    raise Error("web is not in the status")


def _web_status(daemon: TestDaemon) raises -> ServiceStatus:
    """The status of `web`."""
    var status = daemon.status()
    for i in range(len(status.services)):
        if status.services[i].service.as_str() == WEB:
            return status.services[i].copy()
    raise Error("web is not in the status")


# Proves the force verdict the heartbeat reads: the read model gives `Succeeded`, then `Failed` with `start_failed`, each with
# the order's id and try, on every read and after a restart, until the next order; an update's verdict is not a forced one; and
# the step record says `forced` with the order's id and holds the finished verdict.
#
# Catches a force verdict the heartbeat cannot read, or reads once only.
def test_force_reports_its_verdict_in_the_next_heartbeat_read() raises:
    var host = StdHost.new("force-report")
    host.add(WEB, "0.9.0")
    _web(host, "1.0.0")
    var two = unit(WEB, "two")
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(two)))
    host.units.fail_start(two)
    var booted = host.booted()
    var daemon = booted[0].copy()
    assert_false(Bool(_forced_of(daemon)))
    assert_equal(daemon.order(host.update(WEB, "0.9.0", 1)), succeeded())
    assert_false(Bool(_forced_of(daemon)))
    host.forced(daemon, "1.0.0", 2)
    var first = Optional[ForcedResult](
        ForcedResult(Optional[String]("force-web-1.0.0"), UInt64(2), "1.0.0", ForceVerdict.succeeded())
    )
    assert_true(_forced_of(daemon) == first, "the first verdict")
    assert_true(_forced_of(daemon) == first, "the first verdict, read again")
    assert_true(_forced_of(host.daemon()) == first, "the first verdict after a restart")
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 3, 0)),
        failed(Phase.AFTER_COMMIT, Class.RELEASE, "start_failed"),
    )
    var second = Optional[ForcedResult](
        ForcedResult(
            Optional[String]("force-web-2.0.0"),
            UInt64(3),
            "2.0.0",
            ForceVerdict.failed(ForceFailure.START_FAILED),
        )
    )
    assert_true(_forced_of(daemon) == second, "the second verdict")
    assert_true(_forced_of(host.daemon()) == second, "the second verdict after a restart")
    var last = _web_status(daemon).last_result()
    var start_failed = Finished(
        Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String]("start_failed")
    )
    assert_true(Bool(last) and last.value() == start_failed, "the last result of web")
    var shown = host.record(WEB)
    assert_true(Bool(shown.force), "the record is of a force")
    var force = shown.force.value().copy()
    assert_equal(force.order_id, Optional[String]("force-web-2.0.0"))
    assert_equal(force.order_try, UInt64(3))
    assert_true(
        shown.state == State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String]("start_failed")),
        "the record holds the finished verdict",
    )


def _versions(host: StdHost) raises -> List[String]:
    """The version directories of `web`, in byte order; a link is none."""
    var dir = host.rig.packages_dir + "/" + WEB
    var names = list_names(dir)
    var out = List[String]()
    for i in range(len(names)):
        var found = lstat(dir + "/" + names[i])
        if Bool(found) and found.value().kind == FileKind.DIRECTORY:
            out.append(names[i])
    return out^


# Proves a prune is run after a switch, and only then, and is no way to change the verdict (design section 4.7). The force is
# given the host's prune behind a recorder, keeping no newest others (`--keep-versions 0`): a force that moves `current` from
# 2.0.0 to 3.0.0 leaves 2.0.0 and 3.0.0 of three, and removes the seal of 1.0.0 with it; a force to the version `current` names
# prunes nothing; and a prune that fails leaves the force `Succeeded`, with an alert naming the service and the reason.
#
# Catches a prune that is skipped after a switch, run without one, or allowed to change the verdict.
def test_force_prunes_to_current_and_previous_only_when_current_moved() raises:
    var host = StdHost.new("force-prune")
    _web(host, "1.0.0")
    _web(host, "2.0.0")
    _web(host, "3.0.0")
    var daemon = host.daemon()
    host.forced(daemon, "1.0.0", 1)
    host.forced(daemon, "2.0.0", 2)
    assert_equal(_versions(host), _list("1.0.0", "2.0.0"))
    var pruner = RecordingPrune.new()
    var pruning = host.daemon_recording(pruner.copy()).keeping_versions(UInt64(0))
    assert_equal(pruning.order(host.force(WEB, "3.0.0", 3, 0)), succeeded())
    assert_equal(_versions(host), _list("2.0.0", "3.0.0"))
    assert_false(Bool(lstat(host.rig.packages_dir + "/" + WEB + "/1.0.0.seal")))
    assert_equal(pruning.order(host.force(WEB, "3.0.0", 4, 0)), succeeded())
    assert_equal(pruner.calls(), _list(WEB))

    var failing = RecordingPrune.new()
    failing.fail_next("the disk refused")
    var pair = alerting(host.daemon_recording(failing.copy()))
    var failed_prune = pair[0].copy()
    var alerts = pair[1].copy()
    assert_equal(failed_prune.order(host.force(WEB, "2.0.0", 5, 0)), succeeded())
    assert_equal(
        lines(alerts),
        _list(
            "hostkeeper daemon: level=error alert=prune_failed service=web: the old versions of web could not be pruned: the disk refused"
        ),
    )
    assert_true(host.rig.dir.path.byte_length() > 0, "the host outlives the daemon: its scratch directory goes with its last use")


def _crashed_after_started(label: String) raises -> StdHost:
    """The unfinished force record of `web` a crash after its first write leaves."""
    var host = _installed(label)
    var seam = StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(UInt64(1))))
    var first = host.daemon().with_stores(seam^).order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(_is_refused(first, Refusal.STORE_FAILED), String(first))
    return host^


def _force_is_open(host: StdHost) raises -> Bool:
    """Whether the record of `web` is of a force that has no verdict."""
    var force = host.record(WEB).force.copy()
    return Bool(force) and not Bool(force.value().verdict)


# Proves the start pass runs a force record to `Succeeded` itself and runs no hook for it; with the boot id unwritten it runs
# nothing and reports the journal unavailable, the force still without a verdict; and a record whose target is not a version is
# held, unresumed, `record_unreadable`, still without a verdict.
#
# Catches a force record resumed by the step runner, run past a boot id that could not be written, or resumed with a target it
# cannot name.
def test_the_start_pass_resumes_a_force_and_runs_no_hook_for_it() raises:
    var host = _crashed_after_started("force-boot")
    var booted = host.booted()
    var verdict = booted[1].services.of(WEB).verdict()
    assert_true(
        Bool(verdict) and verdict.value() == Finished(Verdict.succeeded(False), Optional[String]()),
        "the verdict of the resumed force",
    )
    assert_equal(len(host.launcher.runs()), 0)

    var held_id = _crashed_after_started("force-boot-id")
    mkdir_p(held_id.state)
    var daemon = held_id.daemon()
    var report = BootReport()
    boot_pass_into(daemon, report, WriteGate.at(WriteStep.BEFORE_RENAME))
    assert_equal(report.services.of(WEB).outcome.kind, Outcome.JOURNAL_UNAVAILABLE, String(report.services.of(WEB).outcome))
    assert_true(_force_is_open(held_id), "the force has no verdict")

    var bad = _crashed_after_started("force-boot-bad")
    corrupt_force_target(bad, WEB, "not/a/version")
    var again = bad.booted()
    var outcome = again[1].services.of(WEB).outcome.copy()
    assert_true(outcome.kind == Outcome.INTERRUPTED and outcome.refusal == Refusal.RECORD_UNREADABLE, String(outcome))
    assert_true(_force_is_open(bad), "the force has no verdict")


# Proves a resumed force keeps the switch it made before the crash: journaled at `linked`, then run again with a service manager
# that refuses every call, it fails at step 9 and still reports the failure after the commit, `link_failed` blamed on the
# environment, records the phase `verdicted`, and still prunes, since `current` moved.
#
# Catches a resumed force that forgets the switch it made before the crash.
def test_a_resumed_force_keeps_the_furthest_phase_it_reached() raises:
    var host = _installed("force-keep-phase")
    var seam = StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(UInt64(5))))
    var first = host.daemon().with_stores(seam^).order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(_is_refused(first, Refusal.STORE_FAILED), String(first))
    var pruner = RecordingPrune.new()
    var daemon = host.daemon_refusing_units(pruner.copy())
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT, "link_failed"),
    )
    var phase = host.record(WEB).force.value().phase
    assert_equal(phase, ForcePhase.VERDICTED)
    assert_equal(pruner.calls(), _list(WEB))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
