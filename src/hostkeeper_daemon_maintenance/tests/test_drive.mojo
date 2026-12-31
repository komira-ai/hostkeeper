# =============================================================================
# test_drive.mojo -- the sequencer of a host's maintenance turn (`drive`): from step to step, the record written before each launch
# and after each end, and what it does when a save fails, the parameters do not read, or a kind's reboot is under way.
# =============================================================================
#
# New in the Mojo port: the Rust tests run the sequencer through the daemon's rig; these run `drive` over `FakePort`
# (testing_drive.mojo), a port that answers from a script and keeps every launch, log line and alert, so the sequencer is tested in this
# package alone. The assertions are those of crates/hostkeeper-daemon/tests/maintain_run.rs, maintain_failures.rs, maintain_edges.rs and
# maintain_resume.rs (the steps launched, the texts of the halts and deferrals, the write count of a turn, the alert of a stopped turn,
# the reboot cases), reached without the launcher: an exit is given as the `Outcome` the launch module would have made of it. The
# start-up half (`resume_at_start`, `resumable`, the helpers) is in test_drive_resume.mojo.
#
# Tests:
#   * test_a_turn_runs_to_done_saving_the_record_before_each_launch_and_after_each_end -- a Linux turn over two services launches the
#     seven steps of the sequence in order (stage, each drain, the apply, the check, each resume in reverse), each launch finds the
#     record of its start already written (`running`), the parameters read once reach every launch, a turn of seven steps writes the
#     record fourteen times, no alert is raised and the record ends done with every kind applied and nothing drained. Catches a step
#     launched before its record is written, a step end not written, a resume out of order, and parameters read afresh for each step.
#   * test_a_failed_step_ends_the_turn_halted -- a stage that fails or defers ends the turn deferred with nothing drained; a drain that
#     defers puts every drained service back, the one whose drain deferred included, and defers; a drain, an apply, a check or a
#     resume that fails halts with the words `<step>: <why>` and launches nothing more (no resume, never a rollback). Catches a failure
#     that goes on to the next step, a halt that resumes services, and a deferral that leaves a service drained.
#   * test_a_save_that_fails_stops_the_turn_and_alerts -- a record that cannot be written before a launch, after an end, or at the
#     first write stops the turn with `Driven.stopped` naming the run, raises one `maintenance_stopped` alert with the same words,
#     launches nothing further, and leaves the record at the write before. Catches a turn that goes on without its record, a stop with
#     no alert, and a stop that does not say which run it is.
#   * test_a_record_damaged_while_a_step_runs_stops_the_turn -- the record is overwritten while the `cutover` runs: the sequencer
#     cannot read the reboot the hook may have written and cannot write the end of the step, so it stops with the run named, launches
#     nothing after the `cutover`, and the record is as the damage left it. Catches a turn that goes on over a record it cannot read.
#   * test_params_that_do_not_read_fail_the_step_that_needs_them -- parameters that are absent, not JSON, too large, naming no run or
#     in the place of a directory reach every launch as the words of why (`the run's parameters <path>: <why>` for a source that does
#     not read, `the run's parameters: <error>` for any other refusal), read once; parameters that read reach it as the run's. The
#     launch module halts the step that needs them with those words. Catches the sequencer reading the parameters
#     itself and going on without them, and the two texts confused.
#   * test_a_kind_that_reboots_waits_and_logs -- the `cutover` of a kind that reboots writes the reboot under way into the record, the
#     sequencer reads it when the step ends and waits (`Driven.waiting`) with the record at the apply, not running, holding the boot
#     id; a restart on the same boot waits again launching nothing; on a new boot the kind is applied and the turn goes on with the
#     next kind alone, never the kind that is applied, and ends done. Catches a reboot that is applied again, one that skips the next
#     kind, and a turn that carries on in the boot it asked a reboot in.
#   * test_a_boot_id_that_cannot_be_read_keeps_the_turn_waiting_and_is_logged -- a waiting turn whose boot id cannot be read waits,
#     launches nothing, leaves the record as it is and logs why; once it reads again as a new boot the turn finishes. Catches a turn
#     that goes on when whether the reboot happened cannot be told.
#   * test_a_new_boot_applies_the_kind_and_a_following_reboot_kind_in_one_write -- on the new boot the first write of the record
#     already holds the kind that rebooted and the `reboot` kind after it applied, so a daemon that stops there resumes at the check and
#     never launches a cutover of the `reboot` kind. Catches a second reboot asked for after a restart.
#   * test_a_reboot_kind_after_a_kind_that_rebooted_is_applied_without_a_second_reboot -- a Linux cutover reboots, and on the new boot
#     the `reboot` kind is applied with no cutover of its own: only the Linux cutover is ever launched. Catches the host rebooted twice.
#   * test_a_reboot_kind_with_no_earlier_reboot_launches_its_cutover -- a run of the `reboot` kind alone launches the cutover of that
#     kind between the stage and the check. Catches a `reboot` kind applied without anything asking for the reboot.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, mkdir_p, read_text, write_atomic
from hostkeeper_steps.clock import BootIdError
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind, MAINTENANCE_RECORD_FILE, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import boot, kinds_of, ok_until, on, record
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.drive import RunParams, drive, read_params
from hostkeeper_daemon_maintenance.runs import ALERT_MAINTENANCE_STOPPED, Driven, PARAMS_FILE, params_path
from hostkeeper_daemon_maintenance.testing_drive import FakePort, Launched, seed


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _joined(words: List[String]) -> String:
    var out = String()
    for i in range(len(words)):
        if i > 0:
            out += " | "
        out += words[i]
    return out^


def _text(*words: String) -> String:
    var out = String()
    for i in range(len(words)):
        if i > 0:
            out += " | "
        out += words[i]
    return out^


def _log(step: String) -> String:
    return "maintenance run run-1: " + step


def _dir(name: String) raises -> String:
    """The run record's directory of a scratch host (`maintenance` beside its `state`), made."""
    var base = scratch(test_tmpdir(), "dm_drive_" + name)
    mkdir_p(join(base, "state"))
    var dir = join(base, "maintenance")
    mkdir_p(dir)
    return dir^


def _on_disk(dir: String) raises -> MaintenanceRecord:
    """The record the directory holds, which must be a current one."""
    var loaded = MaintenanceStore(dir).load()
    assert_equal(loaded.kind, MaintenanceLoaded.CURRENT)
    return loaded.record.take()


def _rebooting(kinds: List[Kind], services: List[String], at: Kind) raises -> MaintenanceRecord:
    """A turn that asked for the reboot of `at` in the boot `boot-1` and waits for it."""
    var rec = ok_until(record(kinds, services), Action.launching(Launch.apply(at)))
    var started = on(rec, Event.started()).record.copy()
    return on(started, Event.reboot_under_way(boot(1))).record.copy()


def _is_done(rec: MaintenanceRecord) -> Bool:
    if not (rec.step == RunStep.done()) or rec.running or rec.halted or rec.deferred or len(rec.drained) > 0:
        return False
    for i in range(len(rec.kinds)):
        if not rec.kinds[i].applied or rec.kinds[i].reboot_under_way:
            return False
    return True


def test_a_turn_runs_to_done_saving_the_record_before_each_launch_and_after_each_end() raises:
    var dir = _dir("full")
    var turn = record(kinds_of(Kind.linux()), _names("alpha", "beta"))
    _ = seed(dir, turn.copy())
    var gate = CrashGate.never()
    var store = MaintenanceStore(dir).with_crash_gate(gate)
    var port = FakePort()

    var driven = drive[FakePort](port, store, turn^)

    assert_true(driven == Driven.ended(Ending.done()), String(driven))
    assert_equal(
        _joined(port.steps()),
        _text("stage", "drain alpha", "drain beta", "apply linux", "check", "resume beta", "resume alpha"),
    )
    assert_equal(
        _joined(port.logs()),
        _text(
            _log("stage"),
            _log("drain alpha"),
            _log("drain beta"),
            _log("apply linux"),
            _log("check"),
            _log("resume beta"),
            _log("resume alpha"),
        ),
    )
    assert_equal(len(port.alerts()), 0)
    # The record of the start of a step is written before it, and of its end after it: two writes for each of seven steps.
    assert_equal(gate.before_writes(), 14)
    var launches = port.launches()
    assert_equal(len(launches), 7)
    for i in range(len(launches)):
        assert_true(launches[i].running, launches[i].step + ": the record of its start is written first")
        assert_equal(launches[i].dir, dir)
        assert_equal(launches[i].run_id, "run-1")
        assert_equal(launches[i].order_try, UInt64(1))
        assert_true(launches[i].params_ok, launches[i].step)
        assert_equal(launches[i].params_run_id, "run-1")
        assert_equal(_joined(launches[i].params_kinds), "linux")
    assert_true(_is_done(_on_disk(dir)), "the record ends done, every kind applied, nothing drained")


struct _Ran(Movable):
    """What a turn over `alpha` and `beta` did when one step ended as told."""

    var driven: Driven
    var steps: String
    var rec: MaintenanceRecord

    def __init__(out self, var driven: Driven, var steps: String, var rec: MaintenanceRecord):
        self.driven = driven^
        self.steps = steps^
        self.rec = rec^


def _play(name: String, step: String, var outcome: Outcome) raises -> _Ran:
    """A Linux turn over `alpha` and `beta` whose launch of `step` ends `outcome`."""
    var dir = _dir(name)
    var turn = record(kinds_of(Kind.linux()), _names("alpha", "beta"))
    var store = seed(dir, turn.copy())
    var port = FakePort()
    port.answer(step, outcome^)
    var driven = drive[FakePort](port, store, turn^)
    return _Ran(driven^, _joined(port.steps()), _on_disk(dir))


def test_a_failed_step_ends_the_turn_halted() raises:
    # A stage that fails, or defers, defers the turn with nothing drained.
    var failed = _play("stage_failed", "stage", Outcome.failed("exit 1"))
    assert_true(failed.driven == Driven.ended(Ending.deferred("stage: exit 1")), String(failed.driven))
    assert_equal(failed.steps, "stage")
    assert_equal(failed.rec.deferred.value(), "stage: exit 1")
    assert_equal(len(failed.rec.drained), 0)
    assert_true(failed.rec.step == RunStep.done())

    var deferred = _play("stage_deferred", "stage", Outcome.deferred("exit 75"))
    assert_true(deferred.driven == Driven.ended(Ending.deferred("stage: exit 75")), String(deferred.driven))
    assert_equal(deferred.steps, "stage")

    # A drain that defers puts every drained service back, the one whose drain deferred included.
    var late = _play("drain_deferred", "drain beta", Outcome.deferred("exit 75"))
    assert_true(late.driven == Driven.ended(Ending.deferred("drain beta: exit 75")), String(late.driven))
    assert_equal(late.steps, _text("stage", "drain alpha", "drain beta", "resume beta", "resume alpha"))
    assert_equal(late.rec.deferred.value(), "drain beta: exit 75")
    assert_equal(len(late.rec.drained), 0)

    # Any other failure from the drain on halts, and nothing more runs: not a resume, never a rollback.
    var drain = _play("drain_failed", "drain beta", Outcome.failed("exit 1"))
    assert_true(drain.driven == Driven.ended(Ending.halted("drain beta: exit 1")), String(drain.driven))
    assert_equal(drain.steps, _text("stage", "drain alpha", "drain beta"))
    assert_equal(drain.rec.halted.value(), "drain beta: exit 1")
    assert_equal(len(drain.rec.drained), 2)

    var apply = _play("apply_failed", "apply linux", Outcome.failed("exit 1"))
    assert_true(apply.driven == Driven.ended(Ending.halted("apply linux: exit 1")), String(apply.driven))
    assert_equal(apply.steps, _text("stage", "drain alpha", "drain beta", "apply linux"))
    assert_equal(apply.rec.halted.value(), "apply linux: exit 1")
    assert_equal(len(apply.rec.drained), 2)

    var check = _play("check_failed", "check", Outcome.failed("exit 1"))
    assert_true(check.driven == Driven.ended(Ending.halted("check: exit 1")), String(check.driven))
    assert_equal(check.steps, _text("stage", "drain alpha", "drain beta", "apply linux", "check"))

    var resume = _play("resume_failed", "resume beta", Outcome.failed("exit 1"))
    assert_true(resume.driven == Driven.ended(Ending.halted("resume beta: exit 1")), String(resume.driven))
    assert_equal(
        resume.steps, _text("stage", "drain alpha", "drain beta", "apply linux", "check", "resume beta")
    )
    assert_equal(resume.rec.halted.value(), "resume beta: exit 1")


struct _Stopped(Movable):
    """What a turn over `alpha` did when its record store stopped where told."""

    var driven: Driven
    var steps: String
    var logs: String
    var alerts: String
    var rec: MaintenanceRecord

    def __init__(
        out self, var driven: Driven, var steps: String, var logs: String, var alerts: String, var rec: MaintenanceRecord
    ):
        self.driven = driven^
        self.steps = steps^
        self.logs = logs^
        self.alerts = alerts^
        self.rec = rec^


def _stopped_at(name: String, at: CrashPoint) raises -> _Stopped:
    """A Linux turn over `alpha` whose record store stops at `at`."""
    var dir = _dir(name)
    var turn = record(kinds_of(Kind.linux()), _names("alpha"))
    _ = seed(dir, turn.copy())
    var store = MaintenanceStore(dir).with_crash_gate(CrashGate.at([at]))
    var port = FakePort()
    var driven = drive[FakePort](port, store, turn^)
    return _Stopped(driven^, _joined(port.steps()), _joined(port.logs()), _joined(port.alerts()), _on_disk(dir))


def test_a_save_that_fails_stops_the_turn_and_alerts() raises:
    var alert = String(ALERT_MAINTENANCE_STOPPED) + " "

    # The first write, the start of the stage, is durable and then stops: the step is not launched.
    var first = _stopped_at("save_after_1", CrashPoint.after_write(1))
    var why = "maintenance run run-1: stopped at AfterWrite(1)"
    assert_true(first.driven == Driven.stopped(why), String(first.driven))
    assert_equal(first.steps, "")
    assert_equal(first.logs, "")
    assert_equal(first.alerts, alert + why)
    assert_true(first.rec.step == RunStep.stage())
    assert_true(first.rec.running)

    # The second write, the end of the stage: the step ran, its end is not written, the record stays at its start.
    var second = _stopped_at("save_before_2", CrashPoint.before_write(2))
    var why_second = "maintenance run run-1: stopped at BeforeWrite(2)"
    assert_true(second.driven == Driven.stopped(why_second), String(second.driven))
    assert_equal(second.steps, "stage")
    assert_equal(second.logs, _log("stage"))
    assert_equal(second.alerts, alert + why_second)
    assert_true(second.rec.step == RunStep.stage())
    assert_true(second.rec.running)

    # The third write, the start of the next step: the record stays at the end of the stage and nothing more is launched.
    var third = _stopped_at("save_before_3", CrashPoint.before_write(3))
    var why_third = "maintenance run run-1: stopped at BeforeWrite(3)"
    assert_true(third.driven == Driven.stopped(why_third), String(third.driven))
    assert_equal(third.steps, "stage")
    assert_equal(third.logs, _log("stage"))
    assert_equal(third.alerts, alert + why_third)
    assert_true(third.rec.step == RunStep.drain())
    assert_false(third.rec.running)


def test_a_record_damaged_while_a_step_runs_stops_the_turn() raises:
    var dir = _dir("damaged")
    var turn = record(kinds_of(Kind.linux()), List[String]())
    var store = seed(dir, turn.copy())
    var port = FakePort()
    port.damage_record_on("apply linux")

    var driven = drive[FakePort](port, store, turn^)

    assert_equal(driven.kind, Driven.STOPPED)
    assert_true(driven.why.startswith("maintenance run run-1: "), driven.why)
    assert_equal(_joined(port.steps()), _text("stage", "apply linux"))
    var alerts = port.alerts()
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0], String(ALERT_MAINTENANCE_STOPPED) + " " + driven.why)
    assert_equal(read_text(join(dir, MAINTENANCE_RECORD_FILE)), "garbage")


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _launches_with_params(name: String, prepare: Int) raises -> List[Launched]:
    """The launches of a Linux turn over `alpha` whose record is saved with no parameters of its own, then given the file `prepare` says."""
    var dir = _dir(name)
    var turn = record(kinds_of(Kind.linux()), _names("alpha"))
    var store = MaintenanceStore(dir)
    store.save(turn)
    if prepare == 1:
        var text = String("not json")
        write_atomic(dir, PARAMS_FILE, text.as_bytes())
    elif prepare == 2:
        var text = '{"runId":"' + _rep("r", 70000) + '"}'
        write_atomic(dir, PARAMS_FILE, text.as_bytes())
    elif prepare == 3:
        var text = String('{"kinds":["MAINTENANCE_KIND_LINUX"]}')
        write_atomic(dir, PARAMS_FILE, text.as_bytes())
    elif prepare == 4:
        mkdir_p(params_path(dir))
    var port = FakePort()
    var driven = drive[FakePort](port, store, turn^)
    assert_true(driven == Driven.ended(Ending.done()), String(driven))
    return port.launches()


def _every_launch_says(launches: List[Launched], why: String) raises:
    assert_equal(len(launches), 5)
    for i in range(len(launches)):
        assert_false(launches[i].params_ok, launches[i].step)
        assert_equal(launches[i].params_error, why, launches[i].step)
        assert_equal(launches[i].params_run_id, "")
        assert_equal(len(launches[i].params_kinds), 0)


def test_params_that_do_not_read_fail_the_step_that_needs_them() raises:
    # No file: the source did not read, and the words name the file.
    var missing = _launches_with_params("params_missing", 0)
    var first = missing[0].params_error
    var prefix = "the run's parameters " + params_path(missing[0].dir) + ": "
    assert_true(first.startswith(prefix), first)
    assert_true(first.endswith("No such file or directory (os error 2)"), first)
    _every_launch_says(missing, first)

    # A file that is not the order's JSON, one over the bound, one naming no run: any other refusal, without the path.
    _every_launch_says(
        _launches_with_params("params_garbage", 1),
        "the run's parameters: the parameters are not the JSON of a hostkeeper.agent.v1.Maintain",
    )
    _every_launch_says(
        _launches_with_params("params_large", 2), "the run's parameters: the parameters are more than 65536 bytes"
    )
    _every_launch_says(
        _launches_with_params("params_no_run", 3), "the run's parameters: run_id is not 1 to 64 bytes"
    )

    # A directory where the file should be: the source did not read.
    var directory = _launches_with_params("params_directory", 4)
    var why = directory[0].params_error
    assert_true(why.startswith("the run's parameters " + params_path(directory[0].dir) + ": "), why)
    assert_true(why.endswith("Is a directory (os error 21)"), why)
    _every_launch_says(directory, why)

    # Parameters that read are the run's, and `read_params` reads them as the sequencer does.
    var good = _dir("params_read")
    _ = seed(good, record(kinds_of(Kind.linux(), Kind.reboot()), List[String]()))
    var read = read_params(good)
    assert_true(read.is_ok())
    assert_equal(read.params.value().run_id(), "run-1")
    assert_equal(len(read.params.value().kinds()), 2)
    var made = RunParams.of(read.params.take())
    assert_true(made.is_ok())
    var failed = RunParams.failed("why")
    assert_false(failed.is_ok())
    assert_equal(failed.error, "why")
    assert_false(Bool(failed.params))
    assert_false(read_params(join(good, "absent")).is_ok())


def test_a_kind_that_reboots_waits_and_logs() raises:
    var dir = _dir("reboot_waits")
    var turn = record(kinds_of(Kind.macos(), Kind.xcode()), List[String]())
    var store = seed(dir, turn.copy())
    var port = FakePort()
    port.boot(boot(1))
    port.reboot_on_apply(Kind.macos(), boot(1))

    var driven = drive[FakePort](port, store, turn^)

    assert_true(driven == Driven.waiting(Kind.macos()), String(driven))
    assert_equal(_joined(port.steps()), _text("stage", "apply macos"))
    assert_equal(_joined(port.logs()), _text(_log("stage"), _log("apply macos")))
    assert_equal(len(port.alerts()), 0)
    var waiting = _on_disk(dir)
    assert_true(waiting.step == RunStep.apply())
    assert_false(waiting.running)
    assert_false(waiting.kinds[0].applied)
    assert_true(Bool(waiting.kinds[0].reboot_under_way))
    assert_true(waiting.kinds[0].reboot_under_way.value() == boot(1))
    assert_false(waiting.kinds[1].applied)
    assert_false(Bool(waiting.kinds[1].reboot_under_way))

    # The same boot: the reboot has not happened, the turn waits again and launches nothing.
    var again = drive[FakePort](port, store, waiting.copy())
    assert_true(again == Driven.waiting(Kind.macos()), String(again))
    assert_equal(_joined(port.steps()), _text("stage", "apply macos"))
    assert_true(_on_disk(dir) == waiting)

    # A new boot: the next kind is applied alone, then the check; the kind that rebooted is not applied again.
    port.boot(boot(2))
    var finished = drive[FakePort](port, store, waiting^)
    assert_true(finished == Driven.ended(Ending.done()), String(finished))
    assert_equal(_joined(port.steps()), _text("stage", "apply macos", "apply xcode", "check"))
    assert_equal(
        _joined(port.logs()),
        _text(
            _log("stage"),
            _log("apply macos"),
            _log("the host came back from the reboot of macos"),
            _log("apply xcode"),
            _log("check"),
        ),
    )
    assert_true(_is_done(_on_disk(dir)))


def test_a_boot_id_that_cannot_be_read_keeps_the_turn_waiting_and_is_logged() raises:
    var dir = _dir("boot_lost")
    var waiting = _rebooting(kinds_of(Kind.macos()), List[String](), Kind.macos())
    var store = seed(dir, waiting.copy())
    var port = FakePort()
    port.lose_boot_id(BootIdError.read("the fake source", IoError.other("gone")))

    var driven = drive[FakePort](port, store, waiting.copy())

    assert_true(driven == Driven.waiting(Kind.macos()), String(driven))
    assert_equal(
        _joined(port.logs()),
        _log("waits for the reboot of macos: the boot id cannot be read from the fake source: gone"),
    )
    assert_equal(len(port.steps()), 0)
    assert_equal(len(port.alerts()), 0)
    assert_true(_on_disk(dir) == waiting)

    port.boot(boot(2))
    var finished = drive[FakePort](port, store, waiting^)
    assert_true(finished == Driven.ended(Ending.done()), String(finished))
    assert_equal(_joined(port.steps()), "check")
    assert_true(_is_done(_on_disk(dir)))


def test_a_new_boot_applies_the_kind_and_a_following_reboot_kind_in_one_write() raises:
    var dir = _dir("one_write")
    var waiting = _rebooting(kinds_of(Kind.linux(), Kind.reboot()), List[String](), Kind.linux())
    _ = seed(dir, waiting.copy())
    var port = FakePort()
    port.boot(boot(2))
    # The first write of the new boot is the one stopped right after it is durable.
    var gated = MaintenanceStore(dir).with_crash_gate(CrashGate.at([CrashPoint.after_write(1)]))

    var stopped = drive[FakePort](port, gated, waiting.copy())

    assert_true(stopped == Driven.stopped(_log("stopped at AfterWrite(1)")), String(stopped))
    assert_equal(len(port.steps()), 0)
    assert_equal(_joined(port.logs()), _log("the host came back from the reboot of linux"))
    var written = _on_disk(dir)
    assert_equal(len(written.kinds), 2)
    assert_true(written.kinds[0].kind == Kind.linux())
    assert_true(written.kinds[0].applied)
    assert_false(Bool(written.kinds[0].reboot_under_way))
    assert_true(written.kinds[1].kind == Kind.reboot())
    assert_true(written.kinds[1].applied)

    var finished = drive[FakePort](port, MaintenanceStore(dir), written^)
    assert_true(finished == Driven.ended(Ending.done()), String(finished))
    assert_equal(_joined(port.steps()), "check")
    assert_true(_is_done(_on_disk(dir)))


def test_a_reboot_kind_after_a_kind_that_rebooted_is_applied_without_a_second_reboot() raises:
    var dir = _dir("reboot_kind_after")
    var turn = record(kinds_of(Kind.linux(), Kind.reboot()), List[String]())
    var store = seed(dir, turn.copy())
    var port = FakePort()
    port.boot(boot(1))
    port.reboot_on_apply(Kind.linux(), boot(1))

    var waiting = drive[FakePort](port, store, turn^)
    assert_true(waiting == Driven.waiting(Kind.linux()), String(waiting))
    var held = _on_disk(dir)
    assert_true(held.kinds[0].reboot_under_way.value() == boot(1))
    assert_false(held.kinds[1].applied)

    port.boot(boot(2))
    var finished = drive[FakePort](port, store, held^)
    assert_true(finished == Driven.ended(Ending.done()), String(finished))
    assert_equal(_joined(port.steps()), _text("stage", "apply linux", "check"))
    assert_true(_is_done(_on_disk(dir)))


def test_a_reboot_kind_with_no_earlier_reboot_launches_its_cutover() raises:
    var dir = _dir("reboot_kind_alone")
    var turn = record(kinds_of(Kind.reboot()), List[String]())
    var store = seed(dir, turn.copy())
    var port = FakePort()

    var driven = drive[FakePort](port, store, turn^)

    assert_true(driven == Driven.ended(Ending.done()), String(driven))
    assert_equal(_joined(port.steps()), _text("stage", "apply reboot", "check"))
    var launches = port.launches()
    assert_equal(_joined(launches[1].params_kinds), "reboot")
    assert_true(_is_done(_on_disk(dir)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
