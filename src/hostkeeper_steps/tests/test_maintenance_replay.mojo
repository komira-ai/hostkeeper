# =============================================================================
# test_maintenance_replay.mojo -- a crash at every write of a turn, before the write touched the disk and after it was durable,
# resumed by a new sequencer from the record on disk: the turn ends as an uncrashed one does, each step launched once, in order, but
# for the one step the crash cut short, which is launched again at once.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/maintenance_run/replay.rs, every test of it. The sequencer is the least one: it reads the
# record, asks the machine, writes the record before each launch and after each end, and gives the boot id after a start while a
# reboot is under way. A reboot is the sequencer stopping where it waits; the host then comes back on a new boot.
#
# Changes from the Rust: the crash seam is the store's `CrashGate` (`CrashGate.never()` counts the writes of the uncrashed play, in
# `before_writes()`; `CrashGate.at()` stops at one point); a scenario's outcome is a selector over `_outcome` where the Rust holds a
# function pointer; the store's crash is returned in a `_Run` (the sequencer's own bugs raise); launches are compared as the text
# `Launch` writes. The scratch directory of a replay is made new for each crash point (`fakes.scratch` removes what was there).
#
# Tests (each: what it proves; Catches: the defect it finds):
#   * test_a_crash_at_every_write_of_an_update_with_a_reboot_resumes_where_it_was: an update of linux and reboot over two services
#     ends done with the eight launches in order, and a crash before and after every write of it, resumed, ends done with the same
#     last record, the same launches once each (but for the cut step, run again at once) and at most one launch more. Catches a
#     resume at the wrong step: a step skipped (an apply on a host not drained, a service never put back), a finished step run again,
#     or a reboot waited for that already happened.
#   * test_a_crash_at_every_write_of_a_deferral_resumes_its_put_back: a turn whose `tierstore` drain defers ends deferred with that
#     reason and the five launches (stage, two drains, two resumes in reverse), and every crash point resumes to the same end and
#     record. Catches a crash that loses the deferral (and so applies on a host whose drain did not end) or leaves a drained service
#     out of the put back.
#   * test_a_crash_at_every_write_of_a_halted_turn_keeps_it_halted: a turn whose check fails ends halted "check: exit 1" with both
#     services still drained and no resume launched, and every crash point resumes to the same end and record. Catches a crash that
#     loses the halt, so that the resumed turn puts the services back or runs anything after the failed check.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, next_action
from hostkeeper_steps.maintenance_record import Kind, MaintenanceRecord
from hostkeeper_steps.maintenance_rig import boot, defer_, on, services
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceRecordError, MaintenanceStore
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate


comptime _ALL_OK = 0
comptime _TIERSTORE_PAST_ITS_DEADLINE = 1
comptime _CHECK_FAILS = 2


struct _Scenario(Copyable, Movable):
    """How a scenario runs: the kinds and services of its order, the kinds whose cutover reboots the host and how each step ends."""

    var kinds: List[Kind]
    var services: List[String]
    var reboots: List[Kind]
    var outcome: Int

    def __init__(out self, var kinds: List[Kind], var services: List[String], var reboots: List[Kind], outcome: Int):
        self.kinds = kinds^
        self.services = services^
        self.reboots = reboots^
        self.outcome = outcome


def _update() -> _Scenario:
    var kinds: List[Kind] = [Kind.linux(), Kind.reboot()]
    var names: List[String] = ["js-agent", "tierstore"]
    var reboots: List[Kind] = [Kind.reboot()]
    return _Scenario(kinds^, names^, reboots^, _ALL_OK)


def _deferral() -> _Scenario:
    var kinds: List[Kind] = [Kind.linux()]
    var names: List[String] = ["js-agent", "tierstore", "web"]
    return _Scenario(kinds^, names^, List[Kind](), _TIERSTORE_PAST_ITS_DEADLINE)


def _halt() -> _Scenario:
    var kinds: List[Kind] = [Kind.linux()]
    var names: List[String] = ["js-agent", "tierstore"]
    return _Scenario(kinds^, names^, List[Kind](), _CHECK_FAILS)


def _outcome(scenario: _Scenario, launch: Launch) -> Outcome:
    """How the step `launch` ends in the scenario."""
    if scenario.outcome == _TIERSTORE_PAST_ITS_DEADLINE:
        if launch.kind == Launch.DRAIN and String(launch.service_name()) == "tierstore":
            return defer_("the drain deadline passed")
    elif scenario.outcome == _CHECK_FAILS:
        if launch.kind == Launch.CHECK:
            return Outcome.failed("exit 1")
    return Outcome.ok()


def _reboots(scenario: _Scenario, kind: Kind) -> Bool:
    for i in range(len(scenario.reboots)):
        if scenario.reboots[i] == kind:
            return True
    return False


struct _Host(Movable):
    """The host: its boot and what was launched on it, as text."""

    var boot: Int
    var launched: List[String]

    def __init__(out self):
        self.boot = 1
        self.launched = List[String]()


struct _Run(Copyable, Movable):
    """One run of the sequencer: to the turn's end, to a wait for a reboot (neither set) or to the store's crash."""

    var ending: Optional[Ending]
    var crashed: Optional[MaintenanceRecordError]

    def __init__(out self, var ending: Optional[Ending], var crashed: Optional[MaintenanceRecordError]):
        self.ending = ending^
        self.crashed = crashed^


def _load(store: MaintenanceStore) raises -> MaintenanceLoaded:
    try:
        return store.load()
    except e:
        raise Error("the record cannot be loaded: " + String(e))


def _save(store: MaintenanceStore, rec: MaintenanceRecord) -> Optional[MaintenanceRecordError]:
    """The store's error (the crash of its gate), none when the record was written."""
    try:
        store.save(rec)
    except e:
        return Optional[MaintenanceRecordError](e^)
    return None


def _sequencer(store: MaintenanceStore, scenario: _Scenario, mut host: _Host) raises -> _Run:
    if _load(store).kind == MaintenanceLoaded.ABSENT:
        # The order is taken again: the coordinator sends it until the host reports the turn.
        var new = MaintenanceRecord.new("run-1", "order-1", UInt64(1), scenario.kinds.copy(), services(scenario.services))
        var failed = _save(store, new)
        if failed:
            return _Run(None, failed^)
    while True:
        var loaded = _load(store)
        if loaded.kind != MaintenanceLoaded.CURRENT:
            raise Error("the record is neither absent nor current")
        var rec = loaded.record.value().copy()
        var next = next_action(rec)
        if next.kind == Action.END:
            return _Run(Optional[Ending](next.ending.copy()), None)
        if next.kind == Action.WAIT:
            var turn = on(rec, Event.boot_id_read(boot(host.boot)))
            if turn.action.kind == Action.WAIT:
                return _Run(None, None)
            var failed = _save(store, turn.record)
            if failed:
                return _Run(None, failed^)
        else:
            var started = on(rec, Event.started())
            var failed = _save(store, started.record)
            if failed:
                return _Run(None, failed^)
            if started.action.kind != Action.LAUNCH:
                raise Error("Started gave " + String(started.action))
            var launch = started.action.launch.copy()
            host.launched.append(String(launch))
            if launch.kind == Launch.APPLY and _reboots(scenario, launch.apply_kind):
                var rebooting = on(started.record, Event.reboot_under_way(boot(host.boot)))
                failed = _save(store, rebooting.record)
                if failed:
                    return _Run(None, failed^)
                return _Run(None, None)
            var ended = on(started.record, Event.ended(_outcome(scenario, launch)))
            failed = _save(store, ended.record)
            if failed:
                return _Run(None, failed^)


def _to_the_end(store: MaintenanceStore, scenario: _Scenario, mut host: _Host) raises -> _Run:
    """Runs the sequencer on `store` until the turn ends or the store crashes, rebooting the host at each wait."""
    for _ in range(8):
        var run = _sequencer(store, scenario, host)
        if Bool(run.crashed) or Bool(run.ending):
            return run^
        host.boot += 1
    raise Error("the turn did not end in 8 boots")


def _final_record(store: MaintenanceStore) raises -> MaintenanceRecord:
    var loaded = _load(store)
    if loaded.kind != MaintenanceLoaded.CURRENT:
        raise Error("no record at the end")
    return loaded.record.value().copy()


struct _Baseline(Copyable, Movable):
    """The scenario run with no crash: its ending, its last record, its launches and how many writes it made."""

    var ending: Ending
    var record: MaintenanceRecord
    var launched: List[String]
    var writes: Int

    def __init__(out self, var ending: Ending, var record: MaintenanceRecord, var launched: List[String], writes: Int):
        self.ending = ending^
        self.record = record^
        self.launched = launched^
        self.writes = writes


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " | "
        out += items[i]
    return out^


def _uncrashed(name: String, scenario: _Scenario) raises -> _Baseline:
    var dir = scratch(test_tmpdir(), "mu-replay-clean-" + name)
    var gate = CrashGate.never()
    var store = MaintenanceStore(dir).with_crash_gate(gate.copy())
    var host = _Host()
    var run = _to_the_end(store, scenario, host)
    if Bool(run.crashed) or not Bool(run.ending):
        raise Error("the uncrashed turn did not end")
    var rec = _final_record(store)
    return _Baseline(run.ending.value().copy(), rec^, host.launched.copy(), gate.before_writes())


def _once(launched: List[String]) -> List[String]:
    """The launches with each run of equal neighbours made one."""
    var out = List[String]()
    for i in range(len(launched)):
        if i == 0 or launched[i] != launched[i - 1]:
            out.append(launched[i])
    return out^


def _replay_at(name: String, scenario: _Scenario, baseline: _Baseline, point: CrashPoint) raises:
    var dir = scratch(test_tmpdir(), "mu-replay-" + name)
    var host = _Host()
    var points: List[CrashPoint] = [point]
    var gated = MaintenanceStore(dir).with_crash_gate(CrashGate.at(points))
    var crashed = _to_the_end(gated, scenario, host)
    var said = name + " " + String(point)
    assert_true(Bool(crashed.crashed), said + ": the store did not crash")
    assert_equal(crashed.crashed.value().kind, MaintenanceRecordError.CRASHED, said)
    assert_true(crashed.crashed.value().point == point, said + ": crashed elsewhere")
    var resumed = MaintenanceStore(dir)
    var run = _to_the_end(resumed, scenario, host)
    assert_true(not Bool(run.crashed) and Bool(run.ending), said + ": no end on resume")
    assert_equal(run.ending.value(), baseline.ending, said)
    assert_equal(_final_record(resumed), baseline.record, said)
    assert_equal(_joined(_once(host.launched)), _joined(baseline.launched), said + ": " + _joined(host.launched))
    assert_true(len(host.launched) <= len(baseline.launched) + 1, said + ": " + _joined(host.launched))


def _replay_every_crash_point(name: String, scenario: _Scenario, baseline: _Baseline) raises:
    assert_true(baseline.writes > 10, name + ": " + String(baseline.writes) + " writes")
    for n in range(1, baseline.writes + 1):
        _replay_at(name, scenario, baseline, CrashPoint.before_write(UInt64(n)))
        _replay_at(name, scenario, baseline, CrashPoint.after_write(UInt64(n)))


def test_a_crash_at_every_write_of_an_update_with_a_reboot_resumes_where_it_was() raises:
    var scenario = _update()
    var baseline = _uncrashed("update", scenario)
    assert_equal(baseline.ending, Ending.done())
    assert_equal(
        _joined(baseline.launched),
        "stage | drain js-agent | drain tierstore | apply linux | apply reboot | check | resume tierstore | resume js-agent",
    )
    _replay_every_crash_point("update", scenario, baseline)


def test_a_crash_at_every_write_of_a_deferral_resumes_its_put_back() raises:
    var scenario = _deferral()
    var baseline = _uncrashed("deferral", scenario)
    assert_equal(baseline.ending, Ending.deferred("drain tierstore: the drain deadline passed"))
    assert_equal(
        _joined(baseline.launched),
        "stage | drain js-agent | drain tierstore | resume tierstore | resume js-agent",
    )
    _replay_every_crash_point("deferral", scenario, baseline)


def test_a_crash_at_every_write_of_a_halted_turn_keeps_it_halted() raises:
    var scenario = _halt()
    var baseline = _uncrashed("halt", scenario)
    assert_equal(baseline.ending, Ending.halted("check: exit 1"))
    assert_equal(len(baseline.record.drained), 2)
    assert_equal(String(baseline.record.drained[0]), "js-agent")
    assert_equal(String(baseline.record.drained[1]), "tierstore")
    assert_equal(
        _joined(baseline.launched),
        "stage | drain js-agent | drain tierstore | apply linux | check",
    )
    _replay_every_crash_point("halt", scenario, baseline)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
