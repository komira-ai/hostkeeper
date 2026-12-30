# =============================================================================
# test_testing_hook.mojo -- the fakes of the maintenance hook's tests (`testing_hook`): what they answer and what they log.
# =============================================================================
#
# New in the Mojo port. The tests of the hook, the Linux kinds, the Linux stage and the daemon's wiring lean on these fakes, and
# a fake that answers wrongly would make those tests prove nothing; so each fake's behaviour is pinned once here, and so are the
# report lines the tests expect (`done`, `failed`, `rebooting` are written by the same `StepReport` the hook writes with, so the
# literal lines of `test_hook_steps` pin the hook, and these literals pin the fakes).
#
# Tests:
#   test_the_log_is_shared_by_copies_and_emptied_when_taken -- a copy of `Effects` pushes into the same log, `taken` returns it and
#       empties it. Catches a fake that logs to a private copy, so a test sees no effect.
#   test_a_fake_kind_logs_each_step_and_answers_what_it_was_built_with -- each builder's steps, the failures of the `with_` builders,
#       a restart that logs only when the kind has one, a prepare for another run that fails `wrong_run`. Catches a fake that
#       answers another step's error.
#   test_a_registry_of_fake_kinds_holds_each_kind_once_in_cutover_order -- kinds given out of order come out in cutover order, a later
#       kind of the same kind replaces the earlier, an unheld kind is unsupported in every step and has no restart. Catches a
#       registry that runs the kinds in the order a test wrote them.
#   test_the_fake_record_logs_each_write_and_answers_what_was_set -- state of a kind never set is pending, a reboot under way and then
#       applied becomes applied after the reboot, any other applied is applied, each write logged. Catches a record that forgets a
#       kind's reboot between the two writes.
#   test_the_fake_record_fails_as_it_was_told_to -- `fail_with` fails every read and write, `allow_writes(n)` lets n more writes
#       succeed and fails the next with "the disk is full", another run id is a failure naming both. Catches a record that cannot
#       be made to fail where a test needs it to.
#   test_the_fake_rebooter_and_boot_id -- the rebooter logs `reboot` and fails when built to; the boot id is the text set, empty text
#       cannot be read and says so. Catches a rebooter that does not log (the order of the reboot is lost) or a boot that does not move.
#   test_a_host_shares_its_fakes_with_the_ports_it_hands_out -- `ports()` and `ports_with_record` hand out copies that share the
#       record, the rebooter and the boot id; `with_kinds` and `with_failing_rebooter` keep the record and the boot id. Catches a host
#       whose ports read another record than the one the test sets.
#   test_the_lines_the_tests_expect -- the exact lines of `done`, `failed`, `rebooting` and `ending`, and the text of a `LineEnd`.
#       Catches an expectation that drifts from the contract a test is meant to hold the hook to.
#   test_the_parameters_of_the_tests -- `wires`, `maintain`, `params` and `params_text` agree: the text reads back as the same
#       `Maintain`, a run of five kinds is refused, `same_maintain` sees each field. Catches a test whose parameters are not the ones
#       it believes it runs.
#   test_a_broken_input_cannot_be_read -- `BrokenInput` raises "the pipe broke". Catches a broken source that reads.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome
from hostkeeper_proto.agent_maintenance import LinuxScope, XcodeEntry
from hostkeeper_steps.clock import BootId

from hostkeeper_daemon_maintenance.hook import HookStep
from hostkeeper_daemon_maintenance.hook_input import BytesInput
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, ParamsError
from hostkeeper_daemon_maintenance.hook_ports import KindState, RecordError, Unwired
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    RUN,
    BrokenInput,
    Effects,
    FakeBootId,
    FakeKind,
    FakeKinds,
    FakeRebooter,
    FakeRecord,
    LineEnd,
    done,
    ending,
    failed,
    fakes,
    host_of,
    kind_list,
    log_of,
    maintain,
    params,
    params_text,
    rebooting,
    same_maintain,
    wires,
)


def _boot(text: String) raises -> BootId:
    return BootId.uuid("the test's boot id", text)


def test_the_log_is_shared_by_copies_and_emptied_when_taken() raises:
    var effects = Effects()
    var copy = effects.copy()
    effects.push("a")
    copy.push("b")
    assert_equal(copy.taken(), log_of("a", "b"))
    assert_equal(effects.taken(), List[String]())
    effects.push("c")
    assert_equal(effects.taken(), log_of("c"))


def test_a_fake_kind_logs_each_step_and_answers_what_it_was_built_with() raises:
    var effects = Effects()
    var run = params(wires(Kind.linux()))
    var applying = FakeKind.applying(Kind.linux(), "6.8", effects)
    applying.prepare(run)
    assert_equal(applying.cutover(run), Cutover.applied("6.8"))
    assert_false(applying.restart(run))
    assert_equal(applying.after_reboot(run), "6.8")
    applying.verify(run)
    assert_equal(effects.taken(), log_of("linux prepare", "linux cutover", "linux after_reboot", "linux verify"))

    var rebooting_kind = FakeKind.rebooting(Kind.linux(), "6.8", effects)
    assert_equal(rebooting_kind.cutover(run), Cutover.reboot_needed())
    assert_false(rebooting_kind.restart(run))
    var restarting = FakeKind.restarting(Kind.reboot(), "boot", effects)
    assert_equal(restarting.cutover(run), Cutover.reboot_needed())
    assert_true(restarting.restart(run))
    assert_equal(effects.taken(), log_of("linux cutover", "reboot cutover", "reboot restart"))

    var broken = (
        FakeKind.restarting(Kind.linux(), "6.8", effects)
        .with_prepare(KindError.deferred("busy", "p"))
        .with_cutover(KindError.failed("cut", "c"))
        .with_restart(KindError.failed("res", "r"))
        .with_after_reboot(KindError.failed("aft", "a"))
        .with_verify(KindError.failed("ver", "v"))
    )
    var seen = List[KindError]()
    try:
        broken.prepare(run)
    except e:
        seen.append(e.copy())
    try:
        _ = broken.cutover(run)
    except e:
        seen.append(e.copy())
    try:
        _ = broken.restart(run)
    except e:
        seen.append(e.copy())
    try:
        _ = broken.after_reboot(run)
    except e:
        seen.append(e.copy())
    try:
        broken.verify(run)
    except e:
        seen.append(e.copy())
    assert_equal(len(seen), 5)
    assert_equal(seen[0], KindError.deferred("busy", "p"))
    assert_equal(seen[1], KindError.failed("cut", "c"))
    assert_equal(seen[2], KindError.failed("res", "r"))
    assert_equal(seen[3], KindError.failed("aft", "a"))
    assert_equal(seen[4], KindError.failed("ver", "v"))
    assert_equal(
        effects.taken(),
        log_of("linux prepare", "linux cutover", "linux restart", "linux after_reboot", "linux verify"),
    )
    var no_restart = FakeKind.applying(Kind.linux(), "6.8", effects).with_restart(KindError.failed("res", "r"))
    assert_true(no_restart.has_restart)

    var other_run = maintain(wires(Kind.linux()))
    other_run.run_id = "run-8"
    var other_params = MaintainParams.new(other_run^)
    var wrong: Optional[KindError] = None
    try:
        applying.prepare(other_params)
    except e:
        wrong = Optional[KindError](e.copy())
    assert_true(Bool(wrong))
    assert_equal(wrong.value().reason, "wrong_run")
    assert_equal(effects.taken(), List[String]())


def test_a_registry_of_fake_kinds_holds_each_kind_once_in_cutover_order() raises:
    var effects = Effects()
    var run = params(wires(Kind.linux()))
    var kinds = FakeKinds(
        fakes(
            FakeKind.applying(Kind.reboot(), "r1", effects),
            FakeKind.applying(Kind.macos(), "m", effects),
            FakeKind.applying(Kind.linux(), "l1", effects),
            FakeKind.applying(Kind.linux(), "l2", effects),
            FakeKind.applying(Kind.probe(), "p", effects),
        )
    )
    assert_equal(kinds.kinds(), kind_list(Kind.macos(), Kind.linux(), Kind.reboot(), Kind.probe()))
    assert_true(kinds.holds(Kind.linux()))
    assert_false(kinds.holds(Kind.xcode()))
    assert_equal(kinds.after_reboot(Kind.linux(), run), "l2")
    assert_equal(kinds.cutover(Kind.reboot(), run), Cutover.applied("r1"))
    kinds.prepare(Kind.macos(), run)
    kinds.verify(Kind.probe(), run)
    assert_false(kinds.restart(Kind.macos(), run))
    assert_equal(
        effects.taken(),
        log_of("linux after_reboot", "reboot cutover", "macos prepare", "probe verify"),
    )
    var unsupported = KindError.unsupported(Kind.repair())
    var refused = 0
    try:
        kinds.prepare(Kind.repair(), run)
    except e:
        assert_equal(e, unsupported)
        refused += 1
    try:
        _ = kinds.cutover(Kind.repair(), run)
    except e:
        assert_equal(e, unsupported)
        refused += 1
    try:
        _ = kinds.after_reboot(Kind.repair(), run)
    except e:
        assert_equal(e, unsupported)
        refused += 1
    try:
        kinds.verify(Kind.repair(), run)
    except e:
        assert_equal(e, unsupported)
        refused += 1
    assert_equal(refused, 4)
    assert_false(kinds.restart(Kind.repair(), run))
    assert_equal(effects.taken(), List[String]())


def test_the_fake_record_logs_each_write_and_answers_what_was_set() raises:
    var effects = Effects()
    var record = FakeRecord(effects)
    assert_true(record.is_empty())
    assert_equal(record.state(RUN, Kind.linux()), KindState.pending())
    record.reboot_under_way(RUN, Kind.linux(), _boot(BOOT_A))
    assert_false(record.is_empty())
    assert_equal(record.state(RUN, Kind.linux()), KindState.reboot_under_way(_boot(BOOT_A)))
    record.applied(RUN, Kind.linux(), "6.8")
    assert_equal(record.state(RUN, Kind.linux()), KindState.applied_after_reboot(_boot(BOOT_A)))
    record.applied(RUN, Kind.reboot(), BOOT_B)
    assert_equal(record.state(RUN, Kind.reboot()), KindState.applied())
    record.set(Kind.xcode(), KindState.applied())
    record.set(Kind.xcode(), KindState.pending())
    assert_equal(record.state(RUN, Kind.xcode()), KindState.pending())
    assert_equal(
        effects.taken(),
        log_of(
            String("record run-7 linux reboot_under_way ", BOOT_A),
            "record run-7 linux applied 6.8",
            String("record run-7 reboot applied ", BOOT_B),
        ),
    )


def test_the_fake_record_fails_as_it_was_told_to() raises:
    var effects = Effects()
    var record = FakeRecord(effects)
    var wrong_run: Optional[RecordError] = None
    try:
        _ = record.state("run-8", Kind.linux())
    except e:
        wrong_run = Optional[RecordError](e.copy())
    assert_equal(
        wrong_run.value(),
        RecordError.failed("the fake record holds run-7, not run-8"),
    )

    record.allow_writes(1)
    record.applied(RUN, Kind.linux(), "1")
    var full: Optional[RecordError] = None
    try:
        record.applied(RUN, Kind.reboot(), "1")
    except e:
        full = Optional[RecordError](e.copy())
    assert_equal(full.value(), RecordError.failed("the disk is full"))
    assert_equal(effects.taken(), log_of("record run-7 linux applied 1"))
    assert_equal(record.state(RUN, Kind.reboot()), KindState.pending())

    record.fail_with(RecordError.failed("gone"))
    var reads: Optional[RecordError] = None
    var writes: Optional[RecordError] = None
    try:
        _ = record.state(RUN, Kind.linux())
    except e:
        reads = Optional[RecordError](e.copy())
    var boot_a = _boot(BOOT_A)
    try:
        record.reboot_under_way(RUN, Kind.linux(), boot_a)
    except e:
        writes = Optional[RecordError](e.copy())
    assert_equal(reads.value(), RecordError.failed("gone"))
    assert_equal(writes.value(), RecordError.failed("gone"))
    assert_equal(effects.taken(), List[String]())


def test_the_fake_rebooter_and_boot_id() raises:
    var effects = Effects()
    FakeRebooter(effects).reboot()
    assert_equal(effects.taken(), log_of("reboot"))
    var failing = False
    try:
        FakeRebooter(effects, True).reboot()
    except e:
        failing = True
        assert_equal(String(e), "the reboot failed: shutdown exited 1")
    assert_true(failing)
    assert_equal(effects.taken(), log_of("reboot"))

    var boot = FakeBootId(String(BOOT_A))
    var copy = boot.copy()
    assert_equal(boot.read().as_str(), String(BOOT_A))
    copy.set(BOOT_B)
    assert_equal(boot.read().as_str(), String(BOOT_B))
    boot.set("")
    var unreadable = False
    try:
        _ = copy.read()
    except e:
        unreadable = True
        assert_equal(String(e), "the boot id read from the test's boot id is empty")
    assert_true(unreadable)


def test_a_host_shares_its_fakes_with_the_ports_it_hands_out() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.applying(Kind.linux(), "6.8", effects)))
    var ports = host.ports()
    host.record.set(Kind.linux(), KindState.applied())
    host.boot.set(BOOT_B)
    assert_equal(ports.record.state(RUN, Kind.linux()), KindState.applied())
    assert_equal(ports.boot_id.read().as_str(), String(BOOT_B))
    ports.rebooter.reboot()
    assert_equal(host.effects_taken(), log_of("reboot"))
    assert_true(host.kinds.holds(Kind.linux()))

    var other = host.with_kinds(FakeKinds(fakes(FakeKind.applying(Kind.reboot(), "r", effects))))
    assert_equal(other.record.state(RUN, Kind.linux()), KindState.applied())
    assert_equal(other.boot.read().as_str(), String(BOOT_B))
    assert_true(other.kinds.holds(Kind.reboot()))
    assert_false(other.kinds.holds(Kind.linux()))

    var failing = host.with_failing_rebooter()
    assert_true(failing.rebooter.fail)
    assert_false(host.rebooter.fail)
    assert_equal(failing.record.state(RUN, Kind.linux()), KindState.applied())

    var unwired = host.ports_with_record(Unwired())
    assert_equal(unwired.record.state(RUN, Kind.linux()), KindState.pending())
    assert_equal(unwired.boot_id.read().as_str(), String(BOOT_B))

    var ended = host.run_text(HookStep.prepare(), BytesInput.of_text(params_text(kind_list(Kind.linux()))))
    assert_equal(ended, LineEnd(Outcome.SUCCESS, done().line + "\n"))
    assert_equal(host.effects_taken(), log_of("linux prepare"))


def test_the_lines_the_tests_expect() raises:
    assert_equal(done().line, '{"class":"release","promotion_pending":false}')
    assert_equal(done().outcome, Outcome.SUCCESS)
    assert_equal(
        failed("why", "what").line,
        '{"class":"release","detail":"what","promotion_pending":false,"reason":"why"}',
    )
    assert_equal(failed("why", "what").outcome, Outcome.FAILURE)
    assert_equal(
        rebooting("linux").line,
        '{"class":"release","detail":"linux needs a reboot: rebooting","promotion_pending":false,"reason":"reboot_under_way"}',
    )
    assert_equal(rebooting("linux").outcome, Outcome.SUCCESS)
    var deferred = ending(
        Outcome.DEFERRED, Class.ENVIRONMENT, Optional[String](String("busy")), Optional[String](String("later"))
    )
    assert_equal(
        deferred.line,
        '{"class":"environment","detail":"later","promotion_pending":false,"reason":"busy"}',
    )
    var bare = ending(Outcome.HALT, Class.RELEASE, None, None)
    assert_equal(bare.line, '{"class":"release","promotion_pending":false}')
    assert_true(bare != done())
    assert_true(bare == LineEnd(Outcome.HALT, done().line))
    assert_equal(String(done()), String("LineEnd(success, ", done().line, ")"))


def test_the_parameters_of_the_tests() raises:
    var kinds = wires(Kind.reboot(), Kind.macos())
    assert_equal(len(kinds), 2)
    assert_equal(kinds[0].number(), 4)
    assert_equal(kinds[1].number(), 1)
    var made = maintain(kinds)
    assert_equal(made.run_id, RUN)
    assert_equal(made.action.number(), 1)
    assert_equal(params(kinds).kinds(), kind_list(Kind.macos(), Kind.reboot()))
    assert_equal(
        params_text(kind_list(Kind.xcode(), Kind.macos())),
        '{"runId":"run-7","action":"MAINTAIN_ACTION_RUN","kinds":["MAINTENANCE_KIND_XCODE","MAINTENANCE_KIND_MACOS"]}',
    )
    var read = MaintainParams.read(BytesInput.of_text(params_text(kind_list(Kind.reboot(), Kind.macos()))))
    assert_true(same_maintain(read.maintain(), made))
    var refused: Optional[ParamsError] = None
    try:
        _ = params(wires(Kind.macos(), Kind.xcode(), Kind.linux(), Kind.reboot(), Kind.probe()))
    except e:
        refused = Optional[ParamsError](e.copy())
    assert_equal(refused.value(), ParamsError.kind_count(5))

    var other = made.copy()
    assert_true(same_maintain(made, other))
    other.run_id = "run-8"
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.linux_scope = LinuxScope(2)
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.drain_deadline_secs = Optional[UInt64](UInt64(5))
    assert_false(same_maintain(made, other))
    assert_false(same_maintain(other, made))
    other = made.copy()
    other.xcodes.append(XcodeEntry(String("27.2"), String("b"), UInt64(1), String("s")))
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.xcode_remove.append(String("25.9"))
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.xcode_default = "27.2"
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.return_secs = UInt64(9)
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.macos_major = True
    assert_false(same_maintain(made, other))
    other = made.copy()
    other.kinds.reverse()
    assert_false(same_maintain(made, other))
    var left = made.copy()
    var right = made.copy()
    left.xcodes.append(XcodeEntry(String("27.2"), String("b"), UInt64(1), String("s")))
    right.xcodes.append(XcodeEntry(String("27.2"), String("b"), UInt64(2), String("s")))
    assert_false(same_maintain(left, right))
    right.xcodes[0].size = UInt64(1)
    assert_true(same_maintain(left, right))


def test_a_broken_input_cannot_be_read() raises:
    var broken = False
    try:
        _ = BrokenInput().read_at_most(10)
    except e:
        broken = True
        assert_equal(e.message, "the pipe broke")
    assert_true(broken)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
