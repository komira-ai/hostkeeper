# =============================================================================
# test_drive_resume.mojo -- the start of the daemon with a turn on disk (`resume_at_start`, `resumable`, `ask_reboot_again`) and the
# small functions of the sequencer (`load`, `unfinished`, `after`, `rebooted_already`, `reboot_written`).
# =============================================================================
#
# New in the Mojo port, over `FakePort` (testing_drive.mojo): the assertions are those of the start-up tests of
# crates/hostkeeper-daemon/tests/maintain_resume.rs (nothing_is_resumed_when_there_is_no_record,
# nothing_is_resumed_when_the_turn_in_the_record_has_ended, nothing_is_resumed_while_a_sequencer_holds_the_host,
# a_corrupt_record_is_not_resumed_and_the_reason_is_logged, a_record_of_a_newer_schema_is_not_resumed_and_the_reason_is_logged, the same-boot
# and lost-boot-id halves of a_reboot_in_the_apply_continues_with_the_next_kind_and_not_the_finished_one and
# a_boot_id_that_cannot_be_read_keeps_the_turn_waiting_and_is_logged), reached without a daemon. The sequence itself is in
# test_drive.mojo. The daemon's `resume_maintenance` and the thread it starts on are step H22's daemon half and are tested there.
#
# Tests:
#   * test_nothing_is_resumed_when_there_is_no_record -- with no run record `resume_at_start` answers none, launches nothing and says
#     nothing. Catches a start that makes up a turn.
#   * test_nothing_is_resumed_when_the_turn_in_the_record_has_ended -- a record whose turn is done, deferred or halted is not
#     resumed: none, nothing launched, the record as it was. Catches a start that runs a finished turn again, or one that resumes a
#     halted turn an operator has not lifted.
#   * test_nothing_is_resumed_while_a_sequencer_holds_the_host -- while the host's sequencer is held an unfinished record is not
#     resumed (none, nothing launched, the record as it was); once the hold is let go the same record resumes and the turn finishes, and
#     the host is free again. Catches two sequencers on one host.
#   * test_a_corrupt_record_is_not_resumed_and_the_reason_is_logged -- bytes that are not a record: none, nothing launched, the file
#     left as it was, one line saying why. Catches a start that resumes, or overwrites, a record it cannot read.
#   * test_a_record_of_a_newer_schema_is_not_resumed_and_the_reason_is_logged -- a record of schema 99: none, nothing launched, the file
#     untouched, and the line names the schema. Catches a start that resumes a record of a newer hostkeeper.
#   * test_resume_at_start_resumes_an_unfinished_turn_and_releases_the_host -- a turn whose stage was launched and not ended launches
#     the stage again, then the rest of the turn, logging `resumed at <action>` first; a turn that stopped after its stage resumes at
#     the first drain and does not launch the stage; the answer is the end, and the host is free after it. Catches a resume that skips a
#     step, launches a step finished earlier, or keeps the host held.
#   * test_a_turn_stopped_while_resumed_alerts_and_releases_the_host -- a record that cannot be written during the resumed turn gives
#     `Driven.stopped` naming the run, one alert, and a free host. Catches a hold kept by a turn that stopped.
#   * test_the_same_boot_asks_the_reboot_again -- a turn that waits for a reboot asked in the boot the host still runs launches that
#     kind's cutover once more with the record unchanged, logs what it came to (`Ok` or `Failed("exit 1")`) and keeps waiting; on a
#     new boot nothing is asked again and the turn goes on; with a boot id that cannot be read nothing is asked and the log says why.
#     Catches a reboot that is never asked for again after a restart before it happened, one asked for again after the host did
#     reboot, and a turn that goes on when whether the reboot happened cannot be told.
#   * test_a_turn_is_unfinished_until_it_ends_or_halts -- a new turn and a turn that waits for a reboot are unfinished; a done, a
#     deferred and a halted turn are not. Catches a halted turn that holds the sequencer.
#   * test_load_gives_the_record_none_or_the_refusal -- an absent record is none, a current one is itself, a record of a newer schema
#     and one that does not read are refused with the store's words. Catches a newer record read as absent.
#   * test_resumable_is_the_unfinished_turn_and_logs_a_record_it_cannot_read -- none for no record and an ended turn, the record for an
#     unfinished one, none and a line for a record that does not read. Catches a corrupt record resumed silently.
#   * test_after_applies_each_event_and_refuses_the_first_that_does_not_fit -- the events apply in order; none gives the record as it
#     was; the first that does not fit is refused with the machine's words, even after one that fits. Catches a record changed by a
#     refused sequence.
#   * test_rebooted_already_applies_a_following_reboot_kind_without_a_launch -- a record that just applied a kind whose next kind is
#     `reboot` has both applied and stands at the check; a record whose next is another step is as it was. Catches a second reboot asked
#     for after the host came back from one.
#   * test_reboot_written_reads_the_boot_id_the_hook_recorded -- the boot id of a kind's reboot under way is read from the record on
#     disk; none for a kind with none under way, for no record and for a record that does not read. Catches a reboot the hook recorded
#     and the sequencer did not see.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, mkdir_p, read_text, write_atomic
from hostkeeper_steps.clock import BootIdError
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind, MAINTENANCE_RECORD_FILE, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import boot, drain, fail, kinds_of, ok_until, on, record, run_step
from hostkeeper_steps.maintenance_store import MaintenanceStore
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.drive import (
    after,
    load,
    reboot_written,
    rebooted_already,
    resumable,
    resume_at_start,
    unfinished,
)
from hostkeeper_daemon_maintenance.runs import Driven, MaintenanceRuns
from hostkeeper_daemon_maintenance.testing_drive import FakePort, seed
from hostkeeper_daemon_maintenance.unix_source import UnixSource


struct _Host(Movable):
    """A scratch host: its state directory, the run record's directory beside it, and the daemon's runs."""

    var state: String
    var dir: String
    var runs: MaintenanceRuns

    def __init__(out self, name: String) raises:
        var base = scratch(test_tmpdir(), "dm_resume_" + name)
        self.state = join(base, "state")
        self.dir = join(base, "maintenance")
        mkdir_p(self.state)
        mkdir_p(self.dir)
        self.runs = MaintenanceRuns(UnixSource.manual(1000))

    def on_disk(self) raises -> MaintenanceRecord:
        var loaded = MaintenanceStore(self.dir).load()
        return loaded.record.take()

    def file(self) -> String:
        return join(self.dir, MAINTENANCE_RECORD_FILE)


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


def _is_none(driven: Optional[Driven]) -> Bool:
    return not Bool(driven)


def _ended_record(kinds: List[Kind]) raises -> MaintenanceRecord:
    """A turn that ended well."""
    return ok_until(record(kinds, List[String]()), Action.end(Ending.done()))


def _rebooting(kinds: List[Kind], at: Kind) raises -> MaintenanceRecord:
    """A turn that asked for the reboot of `at` in the boot `boot-1` and waits for it."""
    var rec = ok_until(record(kinds, List[String]()), Action.launching(Launch.apply(at)))
    var started = on(rec, Event.started()).record.copy()
    var asked = on(started, Event.reboot_under_way(boot(1))).record.copy()
    # The launch that asked for the reboot ends; a record that waits is not running.
    return on(asked, Event.ended(Outcome.ok())).record.copy()


def test_nothing_is_resumed_when_there_is_no_record() raises:
    var host = _Host("none")
    var port = FakePort()

    assert_true(_is_none(resume_at_start[FakePort](port, host.runs, host.state)))
    assert_equal(len(port.launches()), 0)
    assert_equal(len(port.logs()), 0)
    assert_equal(len(port.alerts()), 0)
    assert_false(Bool(host.runs.holder()))


def test_nothing_is_resumed_when_the_turn_in_the_record_has_ended() raises:
    var cases = List[MaintenanceRecord]()
    cases.append(_ended_record(kinds_of(Kind.linux())))
    var stage_failed = run_step(record(kinds_of(Kind.linux()), List[String]()), fail("exit 1"))
    cases.append(stage_failed.record.copy())
    var at_apply = ok_until(
        record(kinds_of(Kind.linux()), _names("alpha")), Action.launching(Launch.apply(Kind.linux()))
    )
    var apply_failed = run_step(at_apply, fail("exit 1"))
    cases.append(apply_failed.record.copy())
    for i in range(len(cases)):
        var host = _Host("ended_" + String(i))
        _ = seed(host.dir, cases[i].copy())
        var port = FakePort()

        assert_true(_is_none(resume_at_start[FakePort](port, host.runs, host.state)), String(i))
        assert_equal(len(port.launches()), 0)
        assert_equal(len(port.logs()), 0)
        assert_true(host.on_disk() == cases[i], String(i))


def test_nothing_is_resumed_while_a_sequencer_holds_the_host() raises:
    var host = _Host("held")
    var turn = ok_until(record(kinds_of(Kind.linux()), _names("alpha")), Action.launching(Launch.apply(Kind.linux())))
    _ = seed(host.dir, turn.copy())
    var port = FakePort()

    var held = host.runs.hold("order-9")
    assert_true(_is_none(resume_at_start[FakePort](port, host.runs, host.state)))
    assert_equal(len(port.launches()), 0)
    assert_equal(len(port.logs()), 0)
    assert_true(host.on_disk() == turn)
    held^.release()

    var driven = resume_at_start[FakePort](port, host.runs, host.state)
    assert_true(Bool(driven))
    assert_true(driven.value() == Driven.ended(Ending.done()), String(driven.value()))
    assert_equal(_joined(port.steps()), _text("apply linux", "check", "resume alpha"))
    assert_false(Bool(host.runs.holder()), "the host is free after the resumed turn")


def test_a_corrupt_record_is_not_resumed_and_the_reason_is_logged() raises:
    var host = _Host("corrupt")
    var bytes = String("this is not a record")
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, bytes.as_bytes())
    var port = FakePort()

    assert_true(_is_none(resume_at_start[FakePort](port, host.runs, host.state)))
    assert_equal(len(port.launches()), 0)
    var said = port.logs()
    assert_equal(len(said), 1, _joined(said))
    assert_true(
        said[0].startswith("maintenance run record not resumed: the maintenance record is not readable: "), said[0]
    )
    assert_equal(read_text(host.file()), "this is not a record")
    assert_false(Bool(host.runs.holder()))


def test_a_record_of_a_newer_schema_is_not_resumed_and_the_reason_is_logged() raises:
    var host = _Host("newer")
    var bytes = String('{"schema": 99}')
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, bytes.as_bytes())
    var port = FakePort()

    assert_true(_is_none(resume_at_start[FakePort](port, host.runs, host.state)))
    assert_equal(len(port.launches()), 0)
    assert_equal(
        _joined(port.logs()),
        (
            "maintenance run record not resumed: the maintenance record has schema 99, of a newer hostkeeper; it is"
            " left as it is"
        ),
    )
    assert_equal(read_text(host.file()), '{"schema": 99}')


def test_resume_at_start_resumes_an_unfinished_turn_and_releases_the_host() raises:
    # A stage launched and not ended is launched again, then the rest of the turn.
    var host = _Host("unfinished")
    var turn = record(kinds_of(Kind.linux()), _names("alpha", "beta"))
    var cut_short = on(turn, Event.started()).record.copy()
    _ = seed(host.dir, cut_short^)
    var port = FakePort()

    var driven = resume_at_start[FakePort](port, host.runs, host.state)

    assert_true(Bool(driven))
    assert_true(driven.value() == Driven.ended(Ending.done()), String(driven.value()))
    assert_equal(
        _joined(port.steps()),
        _text("stage", "drain alpha", "drain beta", "apply linux", "check", "resume beta", "resume alpha"),
    )
    var logs = port.logs()
    assert_equal(logs[0], _log("resumed at stage"))
    assert_equal(logs[1], _log("stage"))
    assert_equal(len(logs), 8)
    assert_false(Bool(host.runs.holder()))
    var next = host.runs.hold("order-2")
    next^.release()
    assert_true(host.on_disk().step == RunStep.done())

    # A turn that stopped after its stage resumes at the first drain.
    var later = _Host("unfinished_later")
    var after_stage = ok_until(
        record(kinds_of(Kind.linux()), _names("alpha", "beta")), drain("alpha")
    )
    _ = seed(later.dir, after_stage^)
    var port_later = FakePort()
    var again = resume_at_start[FakePort](port_later, later.runs, later.state)
    assert_true(again.value() == Driven.ended(Ending.done()), String(again.value()))
    assert_equal(
        _joined(port_later.steps()),
        _text("drain alpha", "drain beta", "apply linux", "check", "resume beta", "resume alpha"),
    )
    assert_equal(port_later.logs()[0], _log("resumed at drain alpha"))


def test_a_turn_stopped_while_resumed_alerts_and_releases_the_host() raises:
    var host = _Host("stopped")
    host.runs.set_crash_gate(CrashGate.at([CrashPoint.before_write(1)]))
    _ = seed(host.dir, record(kinds_of(Kind.linux()), List[String]()))
    var port = FakePort()

    var driven = resume_at_start[FakePort](port, host.runs, host.state)

    var why = "maintenance run run-1: stopped at BeforeWrite(1)"
    assert_true(driven.value() == Driven.stopped(why), String(driven.value()))
    assert_equal(_joined(port.alerts()), "maintenance_stopped " + why)
    assert_equal(len(port.launches()), 0)
    assert_false(Bool(host.runs.holder()))


def test_the_same_boot_asks_the_reboot_again() raises:
    # The same boot: the reboot has not happened; the cutover is asked again, and the turn waits with the record unchanged.
    var host = _Host("same_boot")
    var waiting = _rebooting(kinds_of(Kind.linux()), Kind.linux())
    _ = seed(host.dir, waiting.copy())
    var port = FakePort()
    port.boot(boot(1))

    var driven = resume_at_start[FakePort](port, host.runs, host.state)

    assert_true(driven.value() == Driven.waiting(Kind.linux()), String(driven.value()))
    assert_equal(_joined(port.steps()), "apply linux")
    assert_false(port.launches()[0].running)
    assert_equal(
        _joined(port.logs()),
        _text(
            _log("resumed at wait for the reboot of linux"),
            _log(
                "the host still runs the boot the reboot of linux was asked in; its cutover asked again: Ok"
            ),
        ),
    )
    assert_true(host.on_disk() == waiting)
    assert_false(Bool(host.runs.holder()))

    # What the launch came to is in the log.
    var failing = _Host("same_boot_failed")
    _ = seed(failing.dir, waiting.copy())
    var failed_port = FakePort()
    failed_port.boot(boot(1))
    failed_port.answer("apply linux", Outcome.failed("exit 1"))
    var failed = resume_at_start[FakePort](failed_port, failing.runs, failing.state)
    assert_true(failed.value() == Driven.waiting(Kind.linux()), String(failed.value()))
    assert_equal(
        failed_port.logs()[1],
        _log(
            "the host still runs the boot the reboot of linux was asked in; its cutover asked again: Failed(\"exit"
            " 1\")"
        ),
    )

    # A new boot: the reboot happened, nothing is asked again and the turn goes on.
    var moved = _Host("new_boot")
    _ = seed(moved.dir, waiting.copy())
    var moved_port = FakePort()
    moved_port.boot(boot(2))
    var finished = resume_at_start[FakePort](moved_port, moved.runs, moved.state)
    assert_true(finished.value() == Driven.ended(Ending.done()), String(finished.value()))
    assert_equal(_joined(moved_port.steps()), "check")
    assert_equal(
        _joined(moved_port.logs()),
        _text(
            _log("resumed at wait for the reboot of linux"),
            _log("the host came back from the reboot of linux"),
            _log("check"),
        ),
    )

    # A boot id that cannot be read: nothing is asked, the turn waits and the log says why.
    var lost = _Host("lost_boot")
    _ = seed(lost.dir, waiting.copy())
    var lost_port = FakePort()
    lost_port.lose_boot_id(BootIdError.read("the fake source", IoError.other("gone")))
    var kept = resume_at_start[FakePort](lost_port, lost.runs, lost.state)
    assert_true(kept.value() == Driven.waiting(Kind.linux()), String(kept.value()))
    assert_equal(len(lost_port.launches()), 0)
    assert_equal(
        _joined(lost_port.logs()),
        _text(
            _log("resumed at wait for the reboot of linux"),
            _log("waits for the reboot of linux: the boot id cannot be read from the fake source: gone"),
        ),
    )
    assert_true(lost.on_disk() == waiting)


def test_a_turn_is_unfinished_until_it_ends_or_halts() raises:
    var new = record(kinds_of(Kind.linux()), List[String]())
    assert_true(unfinished(new))
    assert_true(unfinished(on(new, Event.started()).record))
    assert_true(unfinished(_rebooting(kinds_of(Kind.linux()), Kind.linux())))
    assert_false(unfinished(_ended_record(kinds_of(Kind.linux()))))
    assert_false(unfinished(run_step(new, fail("exit 1")).record), "a deferred turn has ended")
    var halted = run_step(
        ok_until(new.copy(), Action.launching(Launch.apply(Kind.linux()))), fail("exit 1")
    ).record.copy()
    assert_false(unfinished(halted), "a halted turn has ended for the sequencer")


def test_load_gives_the_record_none_or_the_refusal() raises:
    var host = _Host("load")
    var store = MaintenanceStore(host.dir)
    assert_false(Bool(load(store)))

    var turn = record(kinds_of(Kind.linux()), List[String]())
    _ = seed(host.dir, turn.copy())
    var held = load(store)
    assert_true(Bool(held))
    assert_true(held.value() == turn)

    var newer = String('{"schema": 99}')
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, newer.as_bytes())
    var said = String()
    try:
        _ = load(store)
    except e:
        said = String(e)
    assert_equal(said, "the maintenance record has schema 99, of a newer hostkeeper; it is left as it is")

    var junk = String("junk")
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, junk.as_bytes())
    var unread = String()
    try:
        _ = load(store)
    except e:
        unread = String(e)
    assert_true(unread.startswith("the maintenance record is not readable: "), unread)


def test_resumable_is_the_unfinished_turn_and_logs_a_record_it_cannot_read() raises:
    var host = _Host("resumable")
    var store = MaintenanceStore(host.dir)
    var port = FakePort()
    assert_false(Bool(resumable[FakePort](port, store)))

    _ = seed(host.dir, _ended_record(kinds_of(Kind.linux())))
    assert_false(Bool(resumable[FakePort](port, store)))
    assert_equal(len(port.logs()), 0)

    var turn = record(kinds_of(Kind.linux()), List[String]())
    _ = seed(host.dir, turn.copy())
    var found = resumable[FakePort](port, store)
    assert_true(Bool(found))
    assert_true(found.value() == turn)
    assert_equal(len(port.logs()), 0)

    var junk = String("junk")
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, junk.as_bytes())
    assert_false(Bool(resumable[FakePort](port, store)))
    var said = port.logs()
    assert_equal(len(said), 1)
    assert_true(said[0].startswith("maintenance run record not resumed: the maintenance record is not readable: "), said[0])


def test_after_applies_each_event_and_refuses_the_first_that_does_not_fit() raises:
    var turn = record(kinds_of(Kind.linux()), List[String]())
    var events = List[Event]()
    events.append(Event.started())
    events.append(Event.ended(Outcome.ok()))
    assert_true(after(turn, events) == run_step(turn, Outcome.ok()).record)
    assert_true(after(turn, List[Event]()) == turn)

    var refused = String()
    var misfit = List[Event]()
    misfit.append(Event.boot_id_read(boot(1)))
    try:
        _ = after(turn, misfit)
    except e:
        refused = String(e)
    assert_equal(refused, "the event boot id read does not fit a maintenance turn at stage")

    var late = String()
    var after_one = List[Event]()
    after_one.append(Event.started())
    after_one.append(Event.boot_id_read(boot(1)))
    try:
        _ = after(turn, after_one)
    except e:
        late = String(e)
    assert_equal(late, "the event boot id read does not fit a maintenance turn at stage")


def test_rebooted_already_applies_a_following_reboot_kind_without_a_launch() raises:
    var waiting = _rebooting(kinds_of(Kind.linux(), Kind.reboot()), Kind.linux())
    var back = on(waiting, Event.boot_id_read(boot(2))).record.copy()
    assert_true(back.kinds[0].applied)
    assert_false(back.kinds[1].applied)
    var both = rebooted_already(back.copy())
    assert_true(both.kinds[0].applied)
    assert_true(both.kinds[1].applied)
    assert_true(both.step == RunStep.check())
    assert_false(both.running)

    var alone = _rebooting(kinds_of(Kind.linux()), Kind.linux())
    var settled = on(alone, Event.boot_id_read(boot(2))).record.copy()
    assert_true(rebooted_already(settled.copy()) == settled)


def test_reboot_written_reads_the_boot_id_the_hook_recorded() raises:
    var host = _Host("written")
    var store = MaintenanceStore(host.dir)
    assert_false(Bool(reboot_written(store, Kind.macos())), "no record")

    var waiting = _rebooting(kinds_of(Kind.macos(), Kind.xcode()), Kind.macos())
    _ = seed(host.dir, waiting^)
    var read = reboot_written(store, Kind.macos())
    assert_true(Bool(read))
    assert_true(read.value() == boot(1))
    assert_false(Bool(reboot_written(store, Kind.xcode())), "a kind with no reboot under way")
    assert_false(Bool(reboot_written(store, Kind.linux())), "a kind the run does not name")

    var junk = String("junk")
    write_atomic(host.dir, MAINTENANCE_RECORD_FILE, junk.as_bytes())
    assert_false(Bool(reboot_written(store, Kind.macos())), "a record that does not read")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
