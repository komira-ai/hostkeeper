# =============================================================================
# test_selfupdate_a.mojo -- the update of hostkeeper itself through the daemon: the hand-over under the step lock, the record that
# waits for the restart, the start that settles it, and the local list of bad versions.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/selfupdate.rs: the_record_says_awaiting_restart_not_succeeded_until_the_new_binary_has_run,
# the_new_binary_confirms_on_first_start, the_start_settles_before_the_boot_pass_and_goes_on_when_it_cannot,
# the_daemon_stops_serving_once_its_restart_is_asked, a_fallback_marks_the_version_bad_and_the_coordinator_stops_ordering_it,
# a_later_order_for_another_version_does_not_forget_a_bad_version, self_update_waits_for_an_idle_step_lock,
# a_link_that_fails_is_interrupted_and_finished_by_a_resend, a_follow_on_that_stops_is_interrupted_with_its_token,
# an_update_to_the_running_version_is_finished_without_a_restart and hostkeeper_steps_that_stop_are_resumed_by_the_resend. All
# eleven are ported; none is left out.
#
# Changes from the Rust, all of the shape of the language:
#   * `swapped` gives the host only (the daemon of `OLD` that ran the hand-over is gone when it returns: the Rust keeps it as
#     `_old` and never uses it).
#   * The server of the serve test is a `Started` run by `serve` on a thread (`spawn_job`) while the test asks for the restart; the
#     exit status is `cli.exit_status` over an `Optional[StartError]` and captured streams.
#   * The step-lock test holds the swap's first write of its record with `StoreSeam.parking` (the Rust's closure over a channel),
#     and learns that b's package is extracted from the fake of apt (a thread that looks at its `dpkg-deb --extract` runs for a
#     path below b's packages directory), where the Rust wraps `answer_tools`; it fails, and does not wait for ever, if b ends
#     before it is extracted.
#   * The follow-on test changes the release when the store of hostkeeper is made for the third time (`StoreSeam.on_made`): the
#     first is the look at the last record, the second the runner's, the third the one the follow-on is given, after the steps of
#     the swap are done in the record. The Rust changes it after the write of the record that says the last step is done.
#   * The launcher that loses the first tool run of the stage is the fake of apt that cannot run that tool (`cannot_run`, the label
#     of the first run of an order on a sacrificial host). Its answer holds for every later run, so the resend with the launcher
#     working again is not made on the same host; see the gaps listed in the report of this unit.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Step, Verdict, VerdictKind
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_steps._sys import join, lstat, mkdir, read_text, remove_tree, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.bad import BAD_VERSIONS_FILE, BadVersions
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import RECORD_FILE, Activated, AwaitingRestart, CrashPoint, Record, State
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.cli import exit_status
from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.ports import FileChange, StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import RecordState, Reply
from hostkeeper_daemon.selfupdate_consts import APT_RELEASE_BINARY
from hostkeeper_daemon.selfupdate_start import activate_own_package, settle_self_update
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.serve import NoLoops, serve
from hostkeeper_daemon.signal import Gate
from hostkeeper_daemon.start import Started, startup
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_assert import lines, name
from hostkeeper_daemon.testing_launcher import AptHook
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_seams import crash_after_writing, crash_at
from hostkeeper_daemon.testing_selfupdate import (
    HK,
    LATER,
    NEW,
    OLD,
    SelfRig,
    awaiting,
    fell_back,
    own,
    refused_before_commit,
)
from hostkeeper_daemon.testing_signal import Spawned
from hostkeeper_daemon.testing_threads import Job, spawn_job, spawn_order

# The two other services of the step lock test: dpkg package names have two letters at least.
comptime A = "aa"
comptime B = "bb"


def _hk_record(s: SelfRig) -> Optional[Record]:
    """The step record of hostkeeper, none when there is none."""
    try:
        return Optional[Record](s.rig.record(String(HK)))
    except:
        return Optional[Record]()


def _record(s: SelfRig) raises -> Record:
    """The step record of hostkeeper; the test stops when there is none."""
    var found = _hk_record(s)
    assert_true(Bool(found), "the record of hostkeeper")
    return found.take()


def _there(path: String) raises -> Bool:
    """Whether anything is at `path`."""
    return Bool(lstat(path))


def _waiting_for(version: String) -> Optional[AwaitingRestart]:
    """The wait of the update to `version` an order of `SelfRig.order` ran: it keeps that order's id, for the binary that settles
    it to report the verdict under, and it is a hand-over, with `next` naming the version and a start count of 0."""
    return Optional[AwaitingRestart](
        AwaitingRestart(
            version,
            False,
            Optional[String]("order-" + String(HK) + "-" + version),
            Optional[String](version),
            Optional[UInt32](UInt32(0)),
        )
    )


def _swapped(label: String) raises -> SelfRig:
    """A host that ran the hand-over to `NEW`: its record waits for the restart with `next` naming the new binary, and `current`
    still names the old one."""
    var s = SelfRig.new(label)
    assert_equal(s.daemon().order(s.order(String(NEW), 1)), awaiting(False))
    return s^


def _succeeded(reply: Reply) -> Bool:
    """Whether `reply` is a finished update that succeeded."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED


# Proves the old binary does not report the update succeeded, nor switch `current` itself: through the executor, the package's
# steps run (built in: hostkeeper's package has no hook program, so the launcher runs none), the new binary is staged and `next`
# names it while `current` still names the old one, and the record waits for the restart (`done` at `cleanup`, never `finished`)
# with `next` and a start count of 0; `Status` reports no result, the reply is `Deferred` `awaiting_restart`, and the daemon is
# asked to exit. A resend is answered the same from the record and runs nothing; an order for another version is `busy`. Catches
# the old binary reporting the update succeeded, or switching `current` itself.
def test_the_record_says_awaiting_restart_not_succeeded_until_the_new_binary_has_run() raises:
    var s = SelfRig.new("su-awaiting")
    _ = s.release(String(LATER))
    var daemon = s.daemon()
    assert_false(daemon.ctx.restart.requested())
    assert_equal(daemon.order(s.order(String(NEW), 1)), awaiting(False))
    assert_true(daemon.ctx.restart.requested())
    assert_equal(len(s.hk_steps()), 0)
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(Bool(s.layout().previous()))
    assert_equal(s.layout().next(), Optional[String](String(NEW)))
    var staged = read_text(s.layout().version_path(String(NEW)))
    assert_equal(staged, "#!hostkeeper " + String(NEW) + "\n")

    var rec = _record(s)
    assert_true(rec.step == Step.CLEANUP)
    assert_equal(rec.state.kind, State.DONE)
    assert_equal(rec.state.code, Optional[Int32](Int32(0)))
    assert_true(rec.progress.awaiting_restart == _waiting_for(String(NEW)))
    var status = daemon.status()
    var found = False
    for i in range(len(status.services)):
        if status.services[i].service.as_str() == HK:
            found = True
            assert_false(Bool(status.services[i].last_result()))
            assert_equal(status.services[i].record.kind, RecordState.UNFINISHED)
    assert_true(found, "hostkeeper in the status")

    var ran = s.tool_runs()
    assert_equal(daemon.order(s.order(String(NEW), 1)), awaiting(True))
    var other = daemon.order(s.order(String(LATER), 2))
    assert_true(other.refusal() == Optional(Refusal.BUSY), String(other))
    assert_equal(s.tool_runs(), ran, "nothing ran again")
    assert_equal(len(s.hk_steps()), 0)


# Proves a confirmation is not skipped, repeated, or run again: the start of the new binary finishes the switch (`previous` the old
# binary, `current` the new one) and settles the wait in one write, removing `next`, the record then waiting for the `activate` of
# the package the new binary installs; a second settle writes nothing; once the `activate` ended, the record is `Succeeded` and a
# resend of the order is answered `Succeeded` from the record with no launcher call. Catches a confirmation that is skipped,
# repeated, or runs work again.
def test_the_new_binary_confirms_on_first_start() raises:
    var s = _swapped("su-confirm")
    var ran = len(s.rig.launcher.runs())
    var gate = CrashGate.never()
    var new = s.daemon_at(String(NEW)).with_stores(StoreSeam.watching(name(HK), gate.copy()))
    assert_true(settle_self_update(new.ctx) == Settled.CONFIRMED)
    assert_true(settle_self_update(new.ctx) == Settled.NOT_PENDING)
    assert_equal(gate.before_writes(), 1)
    var rec = _record(s)
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_true(Bool(rec.progress.activate))
    assert_equal(rec.progress.activate.value().version, String(NEW))
    assert_false(rec.state.is_finished())
    var activated = activate_own_package(new.ctx)
    assert_true(Bool(activated))
    assert_true(activated.value() == OwnActivate.ended(Activated.succeeded(Optional[String]())))
    rec = _record(s)
    assert_true(rec.state == State.finished(Verdict.succeeded(False), Optional[String]()))
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_equal(
        new.order(s.order(String(NEW), 1)),
        Reply.finished(Verdict.succeeded(False), Optional[String](), True),
    )
    assert_equal(len(s.rig.launcher.runs()), ran)
    assert_equal(s.current(), Optional[String](String(NEW)))
    assert_equal(s.layout().previous(), Optional[String](String(OLD)))
    assert_false(Bool(s.layout().next()))
    assert_false(new.ctx.restart.requested())


# Proves a start settles before the boot pass, and does not stop on a record it cannot settle: the start of the new binary reports
# the update confirmed and answers the resend `Succeeded`; a start of the old binary whose list of bad versions is garbage reports
# why it could not settle, starts all the same, and leaves the record waiting, which the boot pass does not resume. Catches a
# start that does not settle before the boot pass, or that stops on a record it cannot settle.
def test_the_start_settles_before_the_boot_pass_and_goes_on_when_it_cannot() raises:
    var s = _swapped("su-start")
    var started = startup(s.rig.settings(), s.ports(), own(String(NEW)))
    var report = started.boot_report()
    assert_true(Bool(report.self_update))
    assert_true(Bool(report.self_update.value().settled))
    assert_true(report.self_update.value().settled.value() == Settled.CONFIRMED)
    var resent = started.daemon.order(s.order(String(NEW), 1))
    assert_equal(resent.kind, Reply.FINISHED, String(resent))
    assert_equal(resent.verdict.kind, VerdictKind.SUCCEEDED)
    assert_true(resent.resent)
    started^.end()
    _ = s^

    var garbage = _swapped("su-start-garbage")
    var ran = garbage.tool_runs()
    write_private(join(garbage.hk_state(), String(BAD_VERSIONS_FILE)), String("garbage").as_bytes())
    var again = startup(garbage.rig.settings(), garbage.ports(), own(String(OLD)))
    var later = again.boot_report()
    assert_true(Bool(later.self_update), "the start tried")
    assert_false(Bool(later.self_update.value().settled), "the list is garbage")
    assert_true(String(BAD_VERSIONS_FILE) in later.self_update.value().error, later.self_update.value().error)
    var rec = _record(garbage)
    assert_true(rec.progress.awaiting_restart == _waiting_for(String(NEW)))
    assert_equal(rec.state.kind, State.DONE)
    assert_equal(garbage.tool_runs(), ran, "the boot pass ran nothing of it")
    assert_equal(len(garbage.hk_steps()), 0)
    assert_equal(later.services.of(String(HK)).outcome.kind, Outcome.IDLE)
    again^.end()
    _ = garbage^


struct _Serve(Job, Movable):
    """`serve` over a started daemon, on a thread of its own."""

    var started: Optional[Started[TestPorts[AptHook]]]

    def __init__(out self, var started: Started[TestPorts[AptHook]]):
        self.started = Optional[Started[TestPorts[AptHook]]](started^)

    def run(mut self) raises:
        serve(self.started.take(), NoLoops())

    def describe(self) -> String:
        return String("the serve returned")


# Proves the old binary's daemon does not serve on after its own update asked it to exit, nor exit with a status its unit's
# `Restart=` does not restart: the serve returns once the restart is asked for, which the command line exits with as 0; an error is
# its own status. Catches a daemon that serves on after its restart is asked, or exits with the wrong status.
def test_the_daemon_stops_serving_once_its_restart_is_asked() raises:
    var s = SelfRig.new("su-serve")
    var started = startup(s.rig.settings(), s.ports(), own(String(OLD)))
    var daemon = started.daemon_handle()
    var served = spawn_job(_Serve(started^), "the serve")
    daemon.ctx.restart.request()
    _ = served.join()
    assert_equal(Int(exit_status(Optional[StartError](), Streams.captured())), 0)
    var failed = Optional[StartError](StartError.no_notify_socket())
    assert_equal(Int(exit_status(failed, Streams.captured())), Int(EXIT_FAILED))
    _ = s^


# Proves (the design's named test) that a fallback after which the host could be ordered the same broken version again does not
# happen: the old binary that starts after a hand-over that did not settle records the update `Failed` after the commit, of class
# release, `self_update_fallback`, and the version bad, with `current` still the old binary; a resend of the order to it runs
# nothing and is answered with that failure. (The coordinator's half, that a host reporting it is not ordered the version again, is
# in the coordinator package's test of the same name.) Catches a fallback after which the host could be ordered the same broken
# version again.
def test_a_fallback_marks_the_version_bad_and_the_coordinator_stops_ordering_it() raises:
    var s = _swapped("su-fallback")
    var ran = s.tool_runs()
    var old = s.daemon_at(String(OLD))
    assert_true(settle_self_update(old.ctx) == Settled.FELL_BACK)
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(Bool(s.layout().next()))
    var rec = _record(s)
    var failed = fell_back()
    assert_true(rec.state == State.finished(failed[0].copy(), failed[1].copy()))
    var bad = BadVersions.load(s.hk_state())
    var versions = bad.versions()
    assert_equal(len(versions), 1)
    assert_equal(versions[0], String(NEW))

    assert_true(settle_self_update(old.ctx) == Settled.NOT_PENDING)
    var answered = Reply.finished(failed[0].copy(), failed[1].copy(), True)
    assert_equal(old.order(s.order(String(NEW), 1)), answered)
    assert_equal(old.order(s.order(String(NEW), 2)), answered, "another try too")
    assert_equal(s.tool_runs(), ran, "nothing ran again")
    assert_equal(len(s.hk_steps()), 0)


# Proves a bad version is not held only in the step record: after the version fell back, an update to another version succeeds and
# replaces the record, and an order for the bad version again is still answered with its failure and runs nothing. Catches a bad
# version forgotten once another update replaced the record.
def test_a_later_order_for_another_version_does_not_forget_a_bad_version() raises:
    var s = _swapped("su-later")
    var old = s.daemon_at(String(OLD))
    assert_true(settle_self_update(old.ctx) == Settled.FELL_BACK)
    _ = s.release(String(LATER))
    assert_equal(old.order(s.order(String(LATER), 2)), awaiting(False))
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_equal(s.layout().next(), Optional[String](String(LATER)))
    var later = s.daemon_at(String(LATER))
    assert_true(settle_self_update(later.ctx) == Settled.CONFIRMED)
    assert_equal(s.current(), Optional[String](String(LATER)))
    var rec = _record(s)
    assert_equal(rec.target_version, String(LATER))
    var ran = s.tool_runs()
    var failed = fell_back()
    assert_equal(
        later.order(s.order(String(NEW), 3)),
        Reply.finished(failed[0].copy(), failed[1].copy(), True),
    )
    assert_equal(s.tool_runs(), ran)
    assert_equal(_record(s).target_version, String(LATER))


def _at(events: List[String], prefix: String) -> Int:
    """The place of the first line of `events` that starts with `prefix`, -1 when there is none."""
    for i in range(len(events)):
        if events[i].startswith(prefix):
            return i
    return -1


struct _Extracted(Job, Movable):
    """Waits until the fake of apt has been asked to extract a package into `below`, or fails when `by` has ended first."""

    var host: AptHost
    var below: String
    var by: Spawned[Reply]

    def __init__(out self, host: AptHost, below: String, by: Spawned[Reply]):
        self.host = host.copy()
        self.below = below.copy()
        self.by = by.copy()

    def run(mut self) raises:
        while True:
            var calls = self.host.calls_of("dpkg-deb --extract")
            for i in range(len(calls)):
                for j in range(len(calls[i].run.args)):
                    if self.below in calls[i].run.args[j]:
                        return
            if self.by.is_over():
                raise Error("the order ended before its package was extracted")
            sleep_ms(1)

    def describe(self) -> String:
        return String("the extraction was seen")


# Proves (the design's named test) that a swap does not go under a running step, nor a step start in the middle of the swap: while a
# step of service `aa` runs (its `prepare` held), an order for hostkeeper is `busy` and writes no record; once `aa` has finished,
# the next order takes the step lock, and an update of service `bb` ordered while the swap holds it (the swap held at its first
# write of the record, which it makes under the step lock) starts its first step only after the swap has written the record that
# waits for the restart. Catches a swap under a running step, or a step started in the middle of the swap.
def test_self_update_waits_for_an_idle_step_lock() raises:
    var s = SelfRig.new("su-step-lock")
    s.installed_service(String(A))
    s.installed_service(String(B))
    _ = s.publish_service(String(A), "2.0")
    _ = s.publish_service(String(B), "2.0")
    var log = Notes()
    s.rig.launcher.log_to(log)
    var record = join(s.hk_state(), String(RECORD_FILE))
    # The swap's first write of its record is held until `release`.
    var held_swap = Gate()
    var seam = StoreSeam.parking(name(HK), held_swap.copy(), record, log.copy())
    var daemon = s.daemon().with_stores(seam^)

    var held = s.rig.launcher.hold(String(A), Step.PREPARE)
    var a = spawn_order(daemon, s.update_of(String(A), "2.0", 1))
    held.entered(a)
    var refused = daemon.order(s.order(String(NEW), 1))
    assert_true(refused.refusal() == Optional(Refusal.BUSY), String(refused))
    assert_false(Bool(_hk_record(s)))
    held.release()
    assert_true(_succeeded(a.join()), "a ended succeeded")

    var swap = spawn_order(daemon, s.order(String(NEW), 1))
    held_swap.entered(swap)
    var b = spawn_order(daemon, s.update_of(String(B), "2.0", 1))
    # b's package is being staged under its own directory; its extraction is the last tool run before b waits for the step lock.
    var extracted = spawn_job(_Extracted(s.host, join(s.rig.packages_dir, String(B)) + "/", b), "b's extraction")
    _ = extracted.join()
    held_swap.release()
    assert_equal(swap.join(), awaiting(False))
    assert_true(_succeeded(b.join()), "b ended succeeded")
    var events = lines(log)
    var waits = _at(events, "awaiting")
    var b_starts = _at(events, "run updater-" + String(B) + "-prepare-")
    assert_true(waits >= 0, "the record waited")
    assert_true(b_starts >= 0, "b ran")
    assert_true(waits < b_starts, "the record waited before b ran")
    _ = s^


# Proves a link that fails is not taken for a hand-over: the follow-on stops `link_failed` with `current` and `next` unchanged and
# the record not waiting; a resend, once the way is clear, runs no step again and finishes the hand-over. Catches a link that fails
# being taken for a hand-over.
def test_a_link_that_fails_is_interrupted_and_finished_by_a_resend() raises:
    var s = SelfRig.new("su-link-fails")
    var blocker = join(s.layout().dir(), "next.tmp")
    mkdir(blocker)
    var daemon = s.daemon()
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_true(reply.refusal() == Optional(Refusal.LINK_FAILED), String(reply))
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(Bool(_record(s).progress.awaiting_restart))
    assert_false(daemon.ctx.restart.requested())
    remove_tree(blocker)
    var ran = s.tool_runs()
    assert_equal(daemon.order(s.order(String(NEW), 1)), awaiting(False))
    assert_equal(s.tool_runs(), ran, "nothing was staged again")
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_equal(s.layout().next(), Optional[String](String(NEW)))
    _ = s^


# Proves a follow-on that stops is answered as a hand-over that stopped: a record that cannot be written stops it `store_failed`
# with the link `next` taken back, and a release whose binary changed after its steps ran stops it `package_failed`; neither asks
# the daemon to exit. Catches a follow-on that stops being answered as a hand-over.
def test_a_follow_on_that_stops_is_interrupted_with_its_token() raises:
    var s = SelfRig.new("su-follow-record")
    var record = join(s.hk_state(), String(RECORD_FILE))
    var daemon = s.daemon().with_stores(crash_after_writing(record, "awaiting_restart"))
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_true(reply.refusal() == Optional(Refusal.STORE_FAILED), String(reply))
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(Bool(s.layout().next()))
    assert_false(daemon.ctx.restart.requested())

    var changed = SelfRig.new("su-follow-changed")
    var version = join(join(changed.rig.packages_dir, String(HK)), String(NEW))
    var binary = join(version, String(APT_RELEASE_BINARY))
    # The release changes once the swap's steps are done, before the follow-on looks at it: at the third store made for hostkeeper
    # (the look at the last record, the runner's, then the one the follow-on is given).
    var seam = StoreSeam.on_made(String(HK), 3, FileChange(binary, String("#!another binary\n"), True))
    var after = changed.daemon().with_stores(seam^)
    var stopped = after.order(changed.order(String(NEW), 1))
    assert_true(stopped.refusal() == Optional(Refusal.PACKAGE_FAILED), String(stopped))
    assert_equal(read_text(binary), "#!another binary\n")
    assert_equal(changed.current(), Optional[String](String(OLD)))
    assert_false(_there(changed.layout().version_path(String(NEW))))
    assert_false(after.ctx.restart.requested())
    _ = s^
    _ = changed^


# Proves an update of hostkeeper to the version that already runs is not left unfinished, or switched: the steps run, nothing is
# staged, the record is finished `Succeeded`, and the daemon is not asked to exit. Catches an update to the running version left
# unfinished or switched.
def test_an_update_to_the_running_version_is_finished_without_a_restart() raises:
    var s = SelfRig.new("su-same")
    var daemon = s.daemon_at(String(NEW))
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_true(_succeeded(reply), String(reply))
    assert_false(reply.resent)
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_true(_record(s).state.is_finished())
    assert_false(daemon.ctx.restart.requested())
    _ = s^


def _first_tool_of_an_order(label: String) raises -> String:
    """The label of the first tool run an order of hostkeeper to `NEW` makes, seen on a host of its own that runs it."""
    var probe = SelfRig.new(label)
    assert_equal(probe.daemon().order(probe.order(String(NEW), 1)), awaiting(False))
    var labels = probe.host.labels()
    assert_true(len(labels) > 0, "the order ran tools")
    var first = labels[0].copy()
    _ = probe^
    return first^


# Proves a launcher failure of hostkeeper's own update does not leave it half done: hostkeeper's steps are built in, so no step of
# it is launched; the launcher that loses the first tool run of the stage ends the order `Failed` before the commit, in the
# environment (`io_error`), with nothing staged (no version directory, no record, no link); and a crash of the daemon in the
# middle of the steps is resumed by the next order to the same swap. Catches a launcher failure leaving the update half done.
def test_hostkeeper_steps_that_stop_are_resumed_by_the_resend() raises:
    var first = _first_tool_of_an_order("su-lost-probe")
    var s = SelfRig.new("su-lost")
    s.host.cannot_run(first)
    var daemon = s.daemon()
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_equal(reply, refused_before_commit(Class.ENVIRONMENT, "io_error"))
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(_there(join(join(s.rig.packages_dir, String(HK)), String(NEW))))
    assert_false(Bool(_hk_record(s)))
    assert_false(Bool(s.layout().next()))

    var crashed = SelfRig.new("su-crash-steps")
    var dead = crashed.daemon().with_stores(crash_at(CrashPoint.after_write(3)))
    assert_true(Bool(dead.order(crashed.order(String(NEW), 1)).refusal()))
    assert_equal(crashed.current(), Optional[String](String(OLD)))
    assert_equal(crashed.daemon().order(crashed.order(String(NEW), 1)), awaiting(False))
    assert_equal(crashed.current(), Optional[String](String(OLD)))
    assert_equal(crashed.layout().next(), Optional[String](String(NEW)))
    _ = s^
    _ = crashed^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
