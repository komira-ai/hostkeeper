# =============================================================================
# test_force_b.mojo -- the hookless `force` on a host, its second half: the units it starts and waits for, how it fails, and what it
# leaves of a hooked update it stopped.
# =============================================================================
#
# The port of the last eleven tests of crates/hostkeeper-daemon/tests/force.rs, whose 952 lines are split in two (the first
# twelve are in test_force_a.mojo): force_waits_for_the_run_set_to_be_live_within_force_start_secs,
# force_over_a_run_set_with_an_inactive_standby, a_force_does_not_stop_a_target_unit_that_is_not_running,
# force_with_unit_that_fails_to_start_reports_failed_and_a_second_force_recovers,
# force_records_daemon_reload_failed_with_the_host_on_the_target, a_force_whose_units_cannot_be_stopped_fails_before_the_switch,
# a_force_that_cannot_stop_the_running_step_changes_nothing_else, a_force_takes_over_the_lock_of_a_step_that_could_not_be_stopped,
# a_force_while_no_hooked_step_runs_sets_no_forced_flag, the_rig_links_into_the_daemons_packages_directory and
# the_update_after_a_force_over_a_pending_rollback_succeeds. Every test of the Rust file is ported, in test_force_a.mojo or
# test_force_b.mojo; none is left out.
#
# Changes from the Rust: the table of force_waits_for_the_run_set_to_be_live_within_force_start_secs is a function called for each
# of its four rows; the Rust `KeepingHook` (a closure of the launcher over a `Mutex`) is `KeepingHook`, a `LauncherHook` of this
# file whose state is a handle, and which hands the package manager's tool runs to the rig's `AptHook`; the params file it
# reads is the TOML text the updater writes (`"updater.target_version" = "4.0.0"`, `"updater.after_force" = true`). The clock is
# the rig's fake: "seconds" are what its sleeps added, never real time.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_force import (
    UNIT,
    WEB,
    asked_active,
    failed,
    link_of,
    placed_count,
    started,
)
from hostkeeper_daemon.testing_host import NativeHost, StdHost, runs, unit
from hostkeeper_daemon.testing_launcher import AptHook, LauncherHook, StepReply, ToolAnswer
from hostkeeper_daemon.testing_orders import BASE, d, own_version
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_hook import Class, Phase, Step
from hostkeeper_placed.fakes import FakeUnitControl, Log as UnitLog
from hostkeeper_steps._sys import join, read_file, read_text
from hostkeeper_steps.force import ForceFailure, ForceVerdict
from hostkeeper_steps.launcher import StepCall, StepExit, ToolCall
from hostkeeper_steps.record import RECORD_FILE
from hostkeeper_steps.record_store import CrashGate
from sync import SpinMutex


def _web[H: LauncherHook](host: NativeHost[H], version: String) raises:
    """`version` of `web`, with the manifest every rule accepts, published in the host's repository."""
    _ = host.pin(WEB, version)


def _refused_with(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is a refusal (or an interruption) of the kind `refusal`."""
    var got = reply.refusal()
    return Bool(got) and got.value() == refusal


def _list(*items: String) -> List[String]:
    """The given strings as one list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _set(*items: String) -> List[String]:
    """The given strings as a sorted list without a repeat: a set, as `FakeUnitControl.active` lists one."""
    var out = List[String]()
    for item in items:
        var seen = False
        for i in range(len(out)):
            if out[i] == item:
                seen = True
        if seen:
            continue
        var at = len(out)
        out.append(item.copy())
        while at > 0 and out[at - 1] > out[at]:
            var held = out[at - 1].copy()
            out[at - 1] = out[at].copy()
            out[at] = held^
            at -= 1
    return out^


def _link_is[H: LauncherHook](host: NativeHost[H], service: String, link: String, version: String) -> Bool:
    """Whether the link `link` of `service` names `version`."""
    var got = link_of(host, service, link)
    return Bool(got) and got.value() == version


def _force_verdict(host: StdHost, service: String) raises -> Optional[ForceVerdict]:
    """The verdict the force journal of `service`'s record holds, if there is a journal and it has a verdict."""
    var record = host.record(service)
    if not record.force:
        return Optional[ForceVerdict]()
    return record.force.value().verdict.copy()


def _wait_case(lost: Bool, asks: Int, succeeds: Bool, settled: Int, settle_asks: Int) raises:
    """One row of the table of the wait for the run set: with `lost` the clock's boot id cannot be read, the second unit turns
    active on its `asks`-th ask; the force `succeeds` or fails `start_failed`, then watches the unit it saw active for `settled`
    seconds, asked `settle_asks` more times."""
    var host = StdHost.new("force-wait")
    if lost:
        host.clock.lose_boot_id()
    var daemon = host.daemon()
    var two = unit(WEB, "two")
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT, two)))
    _web(host, "2.0.0")
    host.units.active_after(UNIT, 1000)
    host.units.active_after(two, asks)
    var began = host.clock.mono_secs()
    var expected = succeeded()
    if not succeeds:
        expected = failed(Phase.AFTER_COMMIT, Class.RELEASE, "start_failed")
    var msg = String(asks, " ", lost)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 1, 0)), expected, msg=msg)
    assert_equal(Int(host.clock.mono_secs() - began), 60 + settled, msg=msg)
    # One more ask each, before the stop of the version left: only an active target unit is stopped.
    assert_equal(asked_active(host, UNIT), 62, msg=msg)
    assert_equal(asked_active(host, two), 62 + settle_asks, msg=msg)


# Proves the force's wait is for the run set to be live, as the observer reads it (one unit active, design 5.6): with
# `force_start_secs` 60 and a first unit that is never active, a second that turns active on its 61st ask passes, on its 62nd
# fails `start_failed`; either way both units are asked 62 times (one ask before the stop of the version left) and the clock moved
# 60 seconds, by the force's polls alone; a force that succeeds then watches the unit it saw active for the 15 seconds of
# `force_settle_secs` (16 looks, 15 more seconds on the clock). The same holds on a clock whose boot id cannot be read: the wait is
# of this process and ends at its bound, never waits forever nor ends at once. Catches a wait that ends before the bound with no
# unit active, ends late, or reads another clock.
def test_force_waits_for_the_run_set_to_be_live_within_force_start_secs() raises:
    # The settle's looks of the unit that was active: 16 over 15 seconds, only when it succeeds.
    _wait_case(False, 60, True, 15, 16)
    _wait_case(False, 61, False, 0, 0)
    _wait_case(True, 60, True, 15, 16)
    _wait_case(True, 61, False, 0, 0)


# Proves a force over a run set with a standby, a unit kept inactive by design (one of tierstore's two instances), reports
# `Succeeded` as soon as the other unit is active: both units are started, the wait ends on the first ask with no poll (the standby
# is asked once, at that look, and not again: it was never seen active, so the settle leaves it out), the unit that was active is
# watched for the 15 seconds of the settle (16 looks), and the record's verdict is `Succeeded`. Catches a force that waits for
# every unit and fails `start_failed` while the host's heartbeat says Live.
def test_force_over_a_run_set_with_an_inactive_standby() raises:
    var host = StdHost.new("force-standby")
    var daemon = host.daemon()
    var standby = unit(WEB, "standby")
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT, standby)))
    _web(host, "2.0.0")
    host.units.active_after(standby, 1000)
    var began = host.clock.mono_secs()
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 1, 0)), succeeded())
    assert_equal(Int(host.clock.mono_secs() - began), 15)
    assert_equal(started(host), _list(UNIT, standby))
    assert_equal(asked_active(host, UNIT), 1 + 1 + 16)
    assert_equal(
        asked_active(host, standby),
        2,
        msg="asked before the stop and at the look that found the set live, not watched afterwards",
    )
    var verdict = _force_verdict(host, WEB)
    assert_true(Bool(verdict))
    assert_equal(verdict.value(), ForceVerdict.succeeded())


# Proves the force stops only the target's units that are running: a first force (no version left) and a force whose target adds a
# unit the service manager does not know both succeed when the stop of that unit would fail (an OpenRC script not placed yet), and
# the unit is started. Catches a stop of a target unit that is not active ending the force `link_failed` before anything is
# installed.
def test_a_force_does_not_stop_a_target_unit_that_is_not_running() raises:
    var first = StdHost.new("force-new-unit-first")
    var two = unit(WEB, "two")
    first.units.fail_stop(two)
    first.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(two)))
    _web(first, "1.0.0")
    assert_equal(first.daemon().order(first.force(WEB, "1.0.0", 1, 0)), succeeded())
    assert_equal(first.units.active(), _set(two))

    var host = StdHost.new("force-new-unit-added")
    var daemon = host.daemon()
    var three = unit(WEB, "three")
    _web(host, "1.0.0")
    host.forced(daemon, "1.0.0", 1)
    host.units.fail_stop(three)
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT, three)))
    _web(host, "2.0.0")
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(host.units.active(), _set(UNIT, three))


# Proves a force does not roll back after a failed start, nor fetch the version it left again (design section 8.7): the first
# force ends `Failed`, `start_failed`, on the target with `previous` the version left and nothing started; a second force to that
# version downloads nothing and runs to `Succeeded`. Catches a force that rolls back after a failed start, or fetches the version it
# left again.
def test_force_with_unit_that_fails_to_start_reports_failed_and_a_second_force_recovers() raises:
    var host = StdHost.new("force-recovers")
    var daemon = host.daemon()
    var two = unit(WEB, "two")
    _web(host, "1.0.0")
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(two)))
    host.units.fail_start(two)
    host.forced(daemon, "1.0.0", 1)
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.AFTER_COMMIT, Class.RELEASE, "start_failed"),
    )
    assert_true(_link_is(host, WEB, "current", "2.0.0"))
    assert_true(_link_is(host, WEB, "previous", "1.0.0"))
    assert_equal(len(host.units.active()), 0)
    var verdict = _force_verdict(host, WEB)
    assert_true(Bool(verdict))
    assert_equal(verdict.value(), ForceVerdict.failed(ForceFailure.START_FAILED))
    assert_equal(started(host), _list(two))
    var downloads = host.downloads()
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 3, 0)), succeeded())
    assert_equal(host.downloads(), downloads)
    assert_true(_link_is(host, WEB, "current", "1.0.0"))
    assert_true(_link_is(host, WEB, "previous", "2.0.0"))
    assert_equal(host.units.active(), _set(UNIT))


# Proves a failing `daemon-reload` is recorded as itself, with the host on the target: it ends `Failed`, `daemon_reload_failed`,
# after the commit with `current` on the target and no unit started. Catches a failure to reload reported as another reason,
# rolled back, or followed by a start.
def test_force_records_daemon_reload_failed_with_the_host_on_the_target() raises:
    var host = StdHost.new("force-reload-fails")
    var daemon = host.daemon()
    _web(host, "1.0.0")
    _web(host, "2.0.0")
    host.forced(daemon, "1.0.0", 1)
    host.units.fail_reload()
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT, "daemon_reload_failed"),
    )
    assert_true(_link_is(host, WEB, "current", "2.0.0"))
    assert_equal(len(started(host)), 0)
    var verdict = _force_verdict(host, WEB)
    assert_true(Bool(verdict))
    assert_equal(verdict.value(), ForceVerdict.failed(ForceFailure.DAEMON_RELOAD_FAILED))


# Proves a stop of the version left that fails is not passed over, nor reported after the commit: the service manager refuses
# every call, and the force ends `Failed`, `link_failed`, before the commit, with `current` where it was. Catches a failed stop
# that is passed over or reported after the commit.
def test_a_force_whose_units_cannot_be_stopped_fails_before_the_switch() raises:
    var host = StdHost.new("force-stop-fails")
    _web(host, "1.0.0")
    _web(host, "2.0.0")
    host.forced(host.daemon(), "1.0.0", 1)
    var ports = host.ports()
    ports.units = FakeUnitControl.failing(UnitLog())
    var daemon = Daemon(host.daemon_config(), host.dirs(), ports^, own_version())
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "link_failed"),
    )
    assert_true(_link_is(host, WEB, "current", "1.0.0"))


# Proves a force that cannot stop the running step changes nothing else: the stop is tried twice by name, the force ends `Failed`,
# `unstopped`, with an alert, and nothing is switched; the step stays flagged. Catches a force that cannot stop the running step
# and goes on, or gives up after one try.
def test_a_force_that_cannot_stop_the_running_step_changes_nothing_else() raises:
    var host = StdHost.new("force-unstopped")
    host.add(WEB, "1.0.0")
    _web(host, "2.0.0")
    var boot = host.booted()
    var pair = alerting(boot[0].copy())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    host.launcher.lose(WEB, Step.PREPARE)
    var lost = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(_refused_with(lost, Refusal.LAUNCHER_FAILED), String(lost))
    host.launcher.fail_stops(WEB)
    assert_equal(
        daemon.order(host.force(WEB, "2.0.0", 2, 0)),
        failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "unstopped"),
    )
    assert_equal(host.launcher.stops(), _list("updater-web-prepare-1", "updater-web-prepare-1"))
    var alerted = False
    for line in lines(alerts):
        if "alert=unstoppable_unit" in line:
            alerted = True
    assert_true(alerted)
    # Nothing was switched: `current` still names the release `rig.add` installed.
    assert_true(_link_is(host, WEB, "current", BASE))
    assert_equal(placed_count(host), 0)
    assert_true(host.record(WEB).forced)


# Proves a force is not held off for good by a lock a step that could not be stopped keeps: once it has stopped that step's unit,
# the force takes the lock over and runs. Catches a lock of a step that could not be stopped holding a force off for good.
def test_a_force_takes_over_the_lock_of_a_step_that_could_not_be_stopped() raises:
    var host = StdHost.new("force-take-over")
    host.add(WEB, "1.0.0")
    _web(host, "2.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    host.launcher.lose(WEB, Step.PREPARE)
    var lost = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(_refused_with(lost, Refusal.LAUNCHER_FAILED), String(lost))
    var held = Package(HookedVerb.UPDATE, Version.parse("1.0.0"), PackageDigest.new(d()).value().copy())
    try:
        var hold = daemon.ctx.locks.take(name(WEB), held^)
        hold^.keep()
    except taken:
        raise Error("the lock of web is held by " + String(taken))
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(host.launcher.stops(), _list("updater-web-prepare-1"))
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))


# Proves steps 4 to 6 write no record a hooked update would hold, so that a stale flag could close the next update, and touch no
# other service: with `web`'s last update ended, its force writes only its own eight journal entries, and the next update of `web`
# runs its steps; `api`'s unfinished record keeps its bytes and its unit is not stopped. Catches a force that writes a record no
# hooked update holds, or touches another service.
def test_a_force_while_no_hooked_step_runs_sets_no_forced_flag() raises:
    var host = StdHost.new("force-no-flag")
    host.add(WEB, "1.0.0")
    host.add("api", "1.0.0")
    _web(host, "2.0.0")
    _web(host, "3.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    assert_equal(daemon.order(host.update(WEB, "1.0.0", 1)), succeeded())
    host.launcher.lose("api", Step.PREPARE)
    var lost = daemon.order(host.update("api", "1.0.0", 1))
    assert_true(_refused_with(lost, Refusal.LAUNCHER_FAILED), String(lost))
    var api = join(join(host.state, "api"), RECORD_FILE)
    var before = read_file(api)
    var writes = CrashGate.never()
    var counted = host.daemon().with_stores(StoreSeam.crashing(writes.copy()))
    assert_equal(counted.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(writes.before_writes(), 8)
    assert_false(host.record(WEB).forced)
    assert_equal(read_file(api), before)
    assert_equal(len(host.launcher.stops()), 0)
    var steps = len(host.launcher.steps(WEB))
    assert_equal(daemon.order(host.update(WEB, "3.0.0", 3)), succeeded())
    assert_true(len(host.launcher.steps(WEB)) > steps)


# Proves the placement of the test rig does not drift from the daemon's directories: the packages directory the linker reaches is
# the daemon's own. Catches the rig's placement drifting from the daemon's directories.
def test_the_rig_links_into_the_daemons_packages_directory() raises:
    var host = StdHost.new("force-rig")
    var ports = host.ports()
    assert_equal(ports.fs.host_path(host.rig.roots.packages().dir()), host.packages_dir)


struct _Run(Copyable, Movable):
    """One step the hook ran: the step, the target version its params name, and whether they carried `updater.after_force`."""

    var step: Step
    var target: String
    var told: Bool

    def __init__(out self, step: Step, target: String, told: Bool):
        self.step = step
        self.target = target.copy()
        self.told = told


struct _KeepState(Movable):
    var lock: SpinMutex
    var record: Optional[String]
    var runs: List[_Run]

    def __init__(out self):
        self.lock = SpinMutex()
        self.record = Optional[String]()
        self.runs = List[_Run]()


def _value_of(text: String, key: String) -> String:
    """The string the params text gives `key` (`"key" = "value"`), empty when it has none."""
    var head = '"' + key + '" = "'
    var at = text.find(head).or_else(-1)
    if at < 0:
        return String()
    var rest = String(text[byte = at + head.byte_length() :])
    var end = rest.find('"').or_else(-1)
    if end < 0:
        return String()
    return String(rest[byte=:end])


# A hook that keeps the record of the update it is in, as a service's hook does in its own directory, and refuses the params of
# another update while one is on record (`bad_params`), unless `updater.after_force` says a force ended that one: then its
# `prepare` sets the record at rest and takes the update its params name. Each run is noted: the step, the target the params
# name, and whether they carry `updater.after_force`. The package manager's tool runs go to the rig's apt.
struct KeepingHook(LauncherHook, Copyable, Movable):
    var state: ArcPointer[_KeepState]
    var apt: AptHook

    def __init__(out self, apt: AptHook):
        self.state = ArcPointer[_KeepState](_KeepState())
        self.apt = apt.copy()

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        return self.apt.on_tool(argv, ctx)

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return self.apt.on_additive(service, step)

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        var file = call.invocation.params.value()
        var text = String()
        try:
            text = read_text(file)
        except:
            return Optional[StepExit]()
        var target = _value_of(text, "updater.target_version")
        var told = '"updater.after_force" = true' in text
        var step = call.invocation.step
        self.state[].lock.lock()
        self.state[].runs.append(_Run(step, target, told))
        var held = Optional[String]()
        if self.state[].record and self.state[].record.value() != target:
            held = self.state[].record.copy()
        var code = 0
        if step == Step.PREPARE and held and told:
            self.state[].record = Optional[String](target)
        elif held:
            code = 1
        elif step == Step.PREPARE:
            self.state[].record = Optional[String](target)
        elif step == Step.ROLLBACK or step == Step.CLEANUP:
            self.state[].record = Optional[String]()
        self.state[].lock.unlock()
        var line = Optional[String]()
        if code == 1:
            line = Optional[String](
                '{"class":"environment","reason":"bad_params","detail":"another update is on record"}'
            )
        return Optional[StepExit](StepExit(Optional[Int](code), line^, List[String]()))

    def record(self) -> Optional[String]:
        """The update the hook has on record, if any."""
        self.state[].lock.lock()
        var out = self.state[].record.copy()
        self.state[].lock.unlock()
        return out^

    def runs_of(self, target: String) -> List[_Run]:
        """The runs of the update to `target`: each step, and whether its params carried the key."""
        self.state[].lock.lock()
        var out = List[_Run]()
        for i in range(len(self.state[].runs)):
            if self.state[].runs[i].target == target:
                out.append(self.state[].runs[i].copy())
        self.state[].lock.unlock()
        return out^


def _all_four_steps(runs: List[_Run], told: Bool) raises:
    """`runs` are `prepare`, `cutover`, `verify` and `cleanup`, in that order, each with params that carry the key or not as `told`."""
    var steps = [Step.PREPARE, Step.CUTOVER, Step.VERIFY, Step.CLEANUP]
    assert_equal(len(runs), len(steps))
    for i in range(len(steps)):
        assert_equal(runs[i].step, steps[i])
        assert_equal(runs[i].told, told)


# Proves a force leaves no hook's record of the update it stopped as the record of an update still on: a `force_rollback` to 1.0.0
# is left in its `verify` (an instance draining), a force to 3.0.0 stops it (`forced_over`), and the hook keeps that rollback on
# its record. The next update, to 4.0.0, tells the hook on each of its steps that a force came before it, so the hook takes it in
# place of refusing its params, and it succeeds with no halt; the update after it, to 5.0.0, carries no key. Catches a force that
# leaves the hook's record of the update it stopped as the record of an update still on.
def test_the_update_after_a_force_over_a_pending_rollback_succeeds() raises:
    var apt = AptHook.new()
    var hook = KeepingHook(apt)
    var host = NativeHost.with_hook("force-after-rollback", hook.copy(), apt)
    host.add(WEB, "1.0.0")
    _web(host, "2.0.0")
    _web(host, "4.0.0")
    _web(host, "5.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    assert_equal(daemon.order(host.update(WEB, "2.0.0", 1)), succeeded())
    assert_false(Bool(hook.record()))

    var gate = host.launcher.hold(WEB, Step.VERIFY)
    var stops = host.launcher.stops_seen()
    var rolling = spawn_order(daemon, host.force_rollback(WEB, "1.0.0", 2))
    gate.entered(rolling)
    var waiting = host.clock.park_next_sleep()
    var forcing = spawn_order(daemon, host.force(WEB, "3.0.0", 3, 0))
    assert_equal(stops.wait(forcing), "updater-web-verify-2")
    waiting.entered(forcing)
    gate.release()
    assert_equal(rolling.join(), failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "forced_over"))
    waiting.release()
    assert_equal(forcing.join(), succeeded())
    assert_true(_link_is(host, WEB, "current", "3.0.0"))
    var kept = hook.record()
    assert_true(Bool(kept) and kept.value() == "1.0.0")

    assert_equal(daemon.order(host.update(WEB, "4.0.0", 4)), succeeded())
    _all_four_steps(hook.runs_of("4.0.0"), True)
    assert_false(Bool(hook.record()))
    assert_true(_link_is(host, WEB, "current", "4.0.0"))

    assert_equal(daemon.order(host.update(WEB, "5.0.0", 5)), succeeded())
    _all_four_steps(hook.runs_of("5.0.0"), False)
    _all_four_steps(hook.runs_of("2.0.0"), False)
    # The host's scratch directory goes with the last use of `host`, which would be the order's argument above.
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
