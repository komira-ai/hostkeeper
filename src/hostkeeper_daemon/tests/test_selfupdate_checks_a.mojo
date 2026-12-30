# =============================================================================
# test_selfupdate_checks_a.mojo -- what stops or bounds an update of hostkeeper itself before anything is staged: other services'
# unfinished updates, a release without the binary, the list of bad versions, the verbs that never update hostkeeper; and what a
# confirmed self-update clears.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/selfupdate_checks.rs, except a_release_older_than_the_oldest_reader_is_refused_before_
# anything_is_staged, which is in test_floor.mojo: a_pending_record_of_another_service_blocks_the_self_update,
# finished_records_of_other_services_do_not, an_unreadable_step_record_of_another_service_blocks_the_self_update,
# a_release_without_the_binary_is_refused_before_anything_is_staged, a_garbage_bad_versions_file_refuses_self_update_naming_the_file,
# a_force_of_the_service_hostkeeper_is_refused_and_a_force_rollback_takes_its_own_path,
# a_confirmed_self_update_clears_updater_old_deferrals, a_fell_back_self_update_does_not_clear_updater_old,
# a_start_without_hostkeeper_state_settles_nothing, a_restart_asked_while_the_server_waits_ends_the_wait,
# a_self_update_whose_state_cannot_be_used_is_refused and a_release_that_changed_before_the_hand_over_is_refused_unreadable. All
# twelve are ported; none is left out.
#
# Changes from the Rust, all of the shape of the language: `with_a` is `_put_a` (the host's state is made, the order is given by
# the test); a table row is a function of its index; the tokio test of the wait for the restart is a thread (`spawn_job`) that
# waits on the `Restart` while the test asks for it; the seam that changes the release when the second look at `a` is made is
# `StoreSeam.on_made("a", 2, ...)`; a step record that is not there is `_hk_record` giving none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_steps._sys import join, mkdir_p, read_text, remove_tree, symlink, write_private
from hostkeeper_steps.bad import BAD_VERSIONS_FILE, BadVersions
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import RECORD_FILE, AwaitingRestart, Record, State

from hostkeeper_daemon._sys import write_plain
from hostkeeper_daemon.checks import self_service
from hostkeeper_daemon.halt import HELD_HALT_FILE
from hostkeeper_daemon.order_types import HookedVerb
from hostkeeper_daemon.ports import FileChange, StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import RecordState, Reply, ServiceStatus
from hostkeeper_daemon.restart import Restart
from hostkeeper_daemon.selfupdate_consts import REASON_SELF_BINARY_MISSING, APT_RELEASE_BINARY
from hostkeeper_daemon.selfupdate_start import settle_self_update
from hostkeeper_daemon.testing_assert import alerting, lines, name, snapshot
from hostkeeper_daemon.testing_selfupdate import (
    HK,
    NEW,
    OLD,
    SelfRig,
    awaiting,
    binary_text,
    put_record,
    record_of,
    refused_before_commit,
)
from hostkeeper_daemon.testing_threads import Job, spawn_job


def _hk_record(s: SelfRig) -> Optional[Record]:
    """The step record of hostkeeper, none when there is none."""
    try:
        return Optional[Record](s.rig.record(String(HK)))
    except:
        return Optional[Record]()


def _put_a(s: SelfRig, state: Optional[State]) raises:
    """The state of the service `a` on `s`'s host: a step record in `state`, or a state directory with no record."""
    if state:
        put_record(s.rig, "a", record_of("a", state.value().copy()))
    else:
        mkdir_p(join(s.rig.state, "a"))


def _running() -> State:
    """A `running` step."""
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", "b"))
    except:
        pass
    return State.running(Stamp(id^, UInt64(1)), UInt64(10), False)


def _blocking(n: Int) -> State:
    """The unfinished states of a record of `a`: `pending`, `running`, `done` at a middle step."""
    if n == 0:
        return State.pending()
    if n == 1:
        return _running()
    return State.done(Optional[Int32](Int32(0)), Optional[String]())


def _finished(verdict: Verdict) -> State:
    """A record finished with `verdict`, no reason."""
    return State.finished(verdict.copy(), Optional[String]())


def _idle(n: Int) -> Optional[State]:
    """The states of `a` that hold nothing back: a record finished with each kind of verdict, and no record."""
    if n == 0:
        return Optional[State](_finished(Verdict.succeeded(False)))
    if n == 1:
        return Optional[State](_finished(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT)))
    if n == 2:
        return Optional[State](_finished(Verdict.deferred(Optional[UInt64]())))
    if n == 3:
        return Optional[State](_finished(Verdict.halt()))
    return Optional[State]()


# Proves a record of another service that is unfinished stops the self-update: a record `pending`, `running`, `done` at a middle
# step, or written by a newer daemon, makes the order `busy` naming the service ("step record of a"), with no record of hostkeeper
# written, no step run, and no package staged. Catches the table of other services' records read wrong.
def test_a_pending_record_of_another_service_blocks_the_self_update() raises:
    for n in range(3):
        var s = SelfRig.new("su-blocked-" + String(n))
        _put_a(s, Optional[State](_blocking(n)))
        var reply = s.daemon().order(s.order(String(NEW), 1))
        assert_equal(reply.kind, Reply.REFUSED, String(reply))
        assert_true(reply.cause == Refusal.BUSY, String(n))
        assert_true("step record of a" in reply.detail, reply.detail)
        assert_false(Bool(_hk_record(s)), String(n))
        assert_equal(len(s.hk_steps()), 0, String(n))
        assert_equal(s.tool_runs(), 0, String(n) + ": nothing was staged")
        _ = s^
    var newer = SelfRig.new("su-blocked-newer")
    mkdir_p(join(newer.rig.state, "a"))
    write_private(join(join(newer.rig.state, "a"), RECORD_FILE), String('{"schema":9}').as_bytes())
    var reply = newer.daemon().order(newer.order(String(NEW), 1))
    assert_true(reply.refusal() == Optional(Refusal.BUSY), String(reply))
    _ = newer^


# Proves finished updates of other services do not hold the self-update back: a record finished with any verdict, and a state
# directory with no record, let the order through to its hand-over. Catches a finished record counted as an unfinished one.
def test_finished_records_of_other_services_do_not() raises:
    for n in range(5):
        var s = SelfRig.new("su-idle-" + String(n))
        _put_a(s, _idle(n))
        var reply = s.daemon().order(s.order(String(NEW), 1))
        assert_equal(reply, awaiting(False), String(n))
        assert_equal(s.layout().next(), Optional[String](String(NEW)))
        _ = s^


# Proves a record that cannot be read is not counted as idle: a corrupt record of another service makes the order `busy` with a
# detail that says it is unreadable, and nothing of hostkeeper is written. Catches a corrupt record taken for none.
def test_an_unreadable_step_record_of_another_service_blocks_the_self_update() raises:
    var s = SelfRig.new("su-corrupt-other")
    mkdir_p(join(s.rig.state, "a"))
    write_private(join(join(s.rig.state, "a"), RECORD_FILE), String("{").as_bytes())
    var reply = s.daemon().order(s.order(String(NEW), 1))
    assert_equal(reply.kind, Reply.REFUSED, String(reply))
    assert_true(reply.cause == Refusal.BUSY)
    assert_true("unreadable" in reply.detail, reply.detail)
    assert_false(Bool(_hk_record(s)))


# Proves a release with no hostkeeper binary is not staged: it is `Failed` before the commit, of class release,
# `self_binary_missing`, and nothing is written. Catches a release without the binary being handed over to.
def test_a_release_without_the_binary_is_refused_before_anything_is_staged() raises:
    var s = SelfRig.new("su-no-binary")
    _ = s.release_without_binary(String(NEW))
    assert_equal(
        s.daemon().order(s.order(String(NEW), 1)),
        refused_before_commit(Class.RELEASE, String(REASON_SELF_BINARY_MISSING)),
    )
    assert_false(Bool(_hk_record(s)))


# Proves a list of bad versions that cannot be read is not taken for an empty one: an order for hostkeeper is refused
# `bad_versions_unreadable`, naming the file, and nothing runs or is written. Catches a garbage list read as empty.
def test_a_garbage_bad_versions_file_refuses_self_update_naming_the_file() raises:
    var s = SelfRig.new("su-garbage")
    mkdir_p(s.hk_state())
    var path = join(s.hk_state(), String(BAD_VERSIONS_FILE))
    write_private(path, String('["1.0"').as_bytes())
    var reply = s.daemon().order(s.order(String(NEW), 1))
    assert_equal(reply.kind, Reply.REFUSED, String(reply))
    assert_true(reply.cause == Refusal.BAD_VERSIONS_UNREADABLE)
    assert_equal(reply.cause.token(), "bad_versions_unreadable")
    assert_true(path in reply.detail, reply.detail)
    assert_false(Bool(_hk_record(s)))
    assert_equal(len(s.hk_steps()), 0)
    assert_equal(s.tool_runs(), 0, "nothing was staged")


def _refuses(verb: HookedVerb, service: String) -> Bool:
    """Whether the rule of the service `hostkeeper` refuses `verb` for `service`."""
    try:
        self_service(verb, name(service))
        return False
    except:
        return True


# Proves a `force` of hostkeeper's own update is refused `self_service` and writes nothing, and a `force_rollback` of it is handed
# over to the version it names as an `update` is (docs/design/packages-native.md, sections 10.4 and 10.6); `update`, `install` and
# `force_rollback` of hostkeeper, and every verb of another service, pass the rule. Catches a `force` reaching hostkeeper's own
# update, or a `force_rollback` that does not take hostkeeper's own path.
def test_a_force_of_the_service_hostkeeper_is_refused_and_a_force_rollback_takes_its_own_path() raises:
    var s = SelfRig.new("su-forced")
    var daemon = s.daemon()
    var before = snapshot(s.rig.dir.path)
    var reply = daemon.order(s.force_order(String(NEW), 1, 0))
    assert_true(reply.refusal() == Optional(Refusal.SELF_SERVICE), String(reply))
    assert_equal(snapshot(s.rig.dir.path), before)
    assert_equal(len(s.hk_steps()), 0)
    assert_equal(daemon.order(s.rollback_order(String(NEW), 1)), awaiting(False))
    assert_equal(s.layout().next(), Optional[String](String(NEW)))
    var verbs: List[HookedVerb] = [
        HookedVerb.UPDATE,
        HookedVerb.FORCE_ROLLBACK,
        HookedVerb.INSTALL,
        HookedVerb.FORCE,
    ]
    for verb in verbs:
        var forced = verb == HookedVerb.FORCE
        assert_equal(_refuses(verb, String(HK)), forced, String(verb))
        assert_false(_refuses(verb, "web"), String(verb))
    _ = s^


# The services whose records the deferral tests write: `updater_old`, `daemon_too_old`, `rebooted`, and one that succeeded.
def _deferral_services() -> List[String]:
    var out = List[String]()
    out.append("old")
    out.append("tooold")
    out.append("booted")
    out.append("fine")
    return out^


def _cleared(n: Int) -> Bool:
    """Whether the record `n` of `_deferral_services` is one a confirmed self-update clears."""
    return n < 2


def _deferred(reason: String) -> State:
    return State.finished(Verdict.deferred(Optional[UInt64]()), Optional[String](reason))


def _put_deferrals(s: SelfRig) raises:
    """The step records of the four services of `_deferral_services`."""
    var services = _deferral_services()
    put_record(s.rig, services[0], record_of(services[0], _deferred("updater_old")))
    put_record(s.rig, services[1], record_of(services[1], _deferred("daemon_too_old")))
    put_record(s.rig, services[2], record_of(services[2], _deferred("rebooted")))
    put_record(s.rig, services[3], record_of(services[3], _finished(Verdict.succeeded(False))))


def _waiting(label: String) raises -> SelfRig:
    """A rig whose hostkeeper record waits for the restart into `NEW`, `current` naming it."""
    var s = SelfRig.new(label)
    var rec = record_of(String(HK), State.done(Optional[Int32](Int32(0)), Optional[String]()))
    rec.target_version = String(NEW)
    rec.step = Step.CLEANUP
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart(String(NEW), False, Optional[String](), Optional[String](), Optional[UInt32]())
    )
    put_record(s.rig, String(HK), rec)
    var new = join(s.rig.dir.path, "new-binary")
    write_private(new, String("#!new\n").as_bytes())
    s.layout().stage(String(NEW), new)
    s.layout().switch(String(NEW))
    return s^


def _text_of(s: SelfRig, service: String) -> Optional[String]:
    """The text of `service`'s step record file, none when there is none."""
    try:
        return Optional[String](read_text(join(join(s.rig.state, service), RECORD_FILE)))
    except:
        return Optional[String]()


def _listed(status_services: List[ServiceStatus], service: String) raises -> ServiceStatus:
    """The entry of `service` in a status."""
    for i in range(len(status_services)):
        if status_services[i].service.as_str() == service:
            return status_services[i].copy()
    raise Error(service + " is not listed")


# Proves a confirmation clears the deferrals of an old updater and nothing else: once the new binary confirms its update, the
# records deferred `updater_old` and `daemon_too_old` are gone and `Status` shows no record for them; the record deferred for
# another reason and the one that succeeded are byte for byte as they were; a record that cannot be read is left, and alerted
# (`self_update_unsettled`, naming the service). Catches a confirmation that clears more or less than the deferrals of an old
# updater.
def test_a_confirmed_self_update_clears_updater_old_deferrals() raises:
    var s = _waiting("su-clear")
    _put_deferrals(s)
    var services = _deferral_services()
    mkdir_p(join(s.rig.state, "broken"))
    write_private(join(join(s.rig.state, "broken"), RECORD_FILE), String("{").as_bytes())
    var before = List[Optional[String]]()
    for i in range(len(services)):
        before.append(_text_of(s, services[i]))
    var pair = alerting(s.daemon_at(String(NEW)))
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    assert_true(settle_self_update(daemon.ctx) == Settled.CONFIRMED)
    var status = daemon.status()
    for i in range(len(services)):
        var listed = _listed(status.services, services[i])
        if _cleared(i):
            assert_false(Bool(_text_of(s, services[i])), services[i])
            assert_true(listed.record == RecordState.absent(), services[i])
        else:
            assert_equal(_text_of(s, services[i]), before[i], services[i])
    assert_equal(_text_of(s, "broken"), Optional[String](String("{")))
    var alerted = lines(alerts)
    assert_equal(len(alerted), 1, "one alert")
    assert_true("alert=self_update_unsettled" in alerted[0], alerted[0])
    assert_true("service=broken" in alerted[0], alerted[0])


# Proves a clearing does not run whatever the start found: when the binary that starts is not the new one (the update fell back),
# and when no update waits, every deferral stays, byte for byte. Catches a clearing that runs on a fall back.
def test_a_fell_back_self_update_does_not_clear_updater_old() raises:
    var s = _waiting("su-no-clear")
    _put_deferrals(s)
    var services = _deferral_services()
    var before = List[Optional[String]]()
    for i in range(len(services)):
        before.append(_text_of(s, services[i]))
    var old = s.daemon_at(String(OLD))
    assert_true(settle_self_update(old.ctx) == Settled.FELL_BACK)
    assert_true(settle_self_update(old.ctx) == Settled.NOT_PENDING)
    for i in range(len(services)):
        assert_equal(_text_of(s, services[i]), before[i], services[i])


# Proves a start does not settle when hostkeeper has no state directory, and does not say nothing when it cannot list the state
# directory: no directory of hostkeeper is nothing to settle (`NotPending`); a state directory that is a file is an error. Catches
# a start that settles with no state, or one that swallows an unusable state directory.
def test_a_start_without_hostkeeper_state_settles_nothing() raises:
    var s = SelfRig.new("su-no-state")
    remove_tree(s.hk_state())
    var daemon = s.daemon()
    assert_true(settle_self_update(daemon.ctx) == Settled.NOT_PENDING)
    _ = s^
    var file = SelfRig.new("su-state-file")
    remove_tree(file.rig.state)
    write_private(file.rig.state, String("a file").as_bytes())
    var refused = False
    var started = file.daemon()
    try:
        _ = settle_self_update(started.ctx)
    except:
        refused = True
    assert_true(refused, "a state directory that is a file settles nothing")
    _ = file^


struct _Waiter(Job, Movable):
    """The server's wait for the restart, on a thread of its own."""

    var restart: Restart

    def __init__(out self, restart: Restart):
        self.restart = restart.copy()

    def run(mut self) raises:
        self.restart.wait()

    def describe(self) -> String:
        return String("the wait ended")


# Proves a wait for the restart that misses a request made while it waits is not what the daemon does, nor one that waits when it
# was made before: a waiter parked before the request returns once it is made, and a wait after it returns at once. Catches a wait
# that misses a request, or waits for one already made.
def test_a_restart_asked_while_the_server_waits_ends_the_wait() raises:
    var restart = Restart()
    var waiter = spawn_job(_Waiter(restart), "the waiter")
    assert_false(restart.requested())
    restart.request()
    _ = waiter.join()
    restart.wait()
    assert_true(restart.requested())


# Proves the self-update does not go on when its own state cannot be used: a held halt that cannot be read refuses it
# `halt_unreadable`, and a state directory of hostkeeper that is a dangling link (cannot be made) refuses it `store_failed`;
# neither runs or records anything. Catches an unusable state taken for a usable one.
def test_a_self_update_whose_state_cannot_be_used_is_refused() raises:
    var s = SelfRig.new("su-halt-unreadable")
    write_private(join(s.hk_state(), String(HELD_HALT_FILE)), String("two\n").as_bytes())
    var reply = s.daemon().order(s.order(String(NEW), 1))
    assert_true(reply.refusal() == Optional(Refusal.HALT_UNREADABLE), String(reply))
    assert_false(Bool(_hk_record(s)))

    var dangling = SelfRig.new("su-state-dangling")
    remove_tree(dangling.hk_state())
    symlink("nowhere", dangling.hk_state())
    var stored = dangling.daemon().order(dangling.order(String(NEW), 1))
    assert_true(stored.refusal() == Optional(Refusal.STORE_FAILED), String(stored))
    assert_equal(len(dangling.hk_steps()), 0)


# Proves a release that changed after it was verified is not handed over to, nor answered as a release failure: when the release's
# binary changes while the swap waits for the step lock (the second look at the records of `a`, which is the one under the step
# lock), the order is refused `release_unreadable`, nothing is run or recorded, and a resend, the release put back, runs again.
# Catches a release that changed after it was verified being handed over to.
def test_a_release_that_changed_before_the_hand_over_is_refused_unreadable() raises:
    var s = SelfRig.new("su-changed-release")
    mkdir_p(join(s.rig.state, "a"))
    var version = join(join(s.rig.packages_dir, String(HK)), String(NEW))
    var binary = join(version, String(APT_RELEASE_BINARY))
    var seam = StoreSeam.on_made("a", 2, FileChange(binary, String("#!changed\n"), True))
    var reply = s.daemon().with_stores(seam^).order(s.order(String(NEW), 1))
    assert_true(reply.refusal() == Optional(Refusal.RELEASE_UNREADABLE), String(reply))
    assert_equal(len(s.hk_steps()), 0)
    assert_false(Bool(_hk_record(s)))
    # The release as it was sealed, put back: the resend runs again.
    write_plain(binary, binary_text(String(NEW)).as_bytes())
    assert_equal(s.daemon().order(s.order(String(NEW), 1)), awaiting(False))
    _ = s^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
