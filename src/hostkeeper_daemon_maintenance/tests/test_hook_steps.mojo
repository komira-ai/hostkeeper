# =============================================================================
# test_hook_steps.mojo -- the maintenance hook's `prepare` and `verify`, the outcomes and report lines of every step, the parameters
# kept out of the output, and the parameters read from the file `--params` names.
# =============================================================================
#
# The port of the six step tests of crates/hostkeeper-daemon/tests/maintenance_hook.rs (prepare, bounded detail, parameters never
# in the output, verify), of `the_parameters_come_from_the_file_params_names` and `a_cutover_is_refused_while_the_host_keeps_no_run_record`
# (its `unwired_record` half) of tests/maintenance_hook_params.rs, and of three new tests (the words of the steps, the exact lines,
# one line of output).
# The step is run through `main_with` over `BytesInput` (standard input in the Rust) or `FileInput` (the file), and the whole of
# standard output is compared: the report line and its newline.
#
# Deviations from the Rust: the text of the file that is not there is the text of the `IoError` of `FileInput` ("{path}: {why}",
# the why of the operating system as `IoError.os` words it, which is the Rust's "No such file or directory (os error 2)");
# the boot id is `FakeBootId` where the Rust reads the kernel's from the params path (only a cutover reads it, and the file
# tests run no cutover). The detail of a failed Xcode check names no application path ("the Xcode of 27.2 is build 27B51").
#
# Tests:
#   test_prepare_returning_deferred_exits_75_and_writes_nothing_else -- a prepare whose first kind defers exits 75 with the
#       deferral's reason and detail, of class `environment`, as the whole of standard output; no later kind's prepare runs, the
#       record is never touched and no reboot is asked. Catches a deferral read as a failure (which would halt a host that was never
#       touched), a prepare that stages the next kind or touches the record.
#   test_prepare_runs_every_kind_and_exits_0 -- a prepare whose kinds all succeed runs each in order and exits 0 with a report
#       carrying no reason. Catches a prepare that stops after its first kind.
#   test_a_failing_cutover_exits_non_zero_with_a_bounded_reason -- a failing cutover exits 1 with the kind's reason and its detail
#       cut to 256 bytes at a character's boundary (a two-byte character straddles byte 256), and records nothing. Catches an
#       unbounded detail that a run record or heartbeat then refuses whole, a cut inside a character, a failure recorded as applied.
#   test_a_detail_at_the_bound_is_kept_and_a_reason_that_is_no_token_is_kind_failed -- a detail of exactly 256 bytes is kept whole
#       and a reason that is not a token is reported `kind_failed`. Catches a bound off by one, or a reason the daemon's strict
#       reader would refuse.
#   test_the_parameters_never_appear_in_the_output -- no parameter's value reaches standard output whichever way a step ends: a
#       kind this host does not support, parameters that are not a `Maintain` (the decoder's message is dropped), parameters that
#       break a bound; each output is checked whole. Catches the run id, a digest or a version to remove echoed into a log line,
#       a run record or an alert.
#   test_verify_checks_each_kind_once_the_record_holds_it_applied -- `verify` fails `not_applied` naming the kind for a kind whose
#       reboot is under way or that never ran, without running its check; with every kind applied it runs each kind's verify in
#       order and ends done; a kind's failed check is the step's failure. Catches a verify that passes a host whose update never took.
#   test_the_parameters_come_from_the_file_params_names -- `FileInput` reads the file, not another source; a file that is not there
#       fails `params_invalid` naming it; `verify` over the stand-in record fails `not_applied`. Catches the file ignored for
#       another source, or a missing file taken as no parameters.
#   test_unwired_record_names_the_cutover_alone -- `unwired_record` refuses a cutover (`run_record_failed`, "this host keeps no run
#       record yet") and no other step, and a cutover of a host with no record writes that line and runs no kind. Catches a cutover
#       that installs updates on a host that cannot record that it did.
#   test_the_step_words_are_the_three_the_command_line_takes -- `HookStep.from_word` reads prepare, cutover and verify, and no
#       other word (not rollback, not a word in another case); `word` and the text of a step agree. Catches a step of an update
#       taken as a hook step.
#   test_each_ending_is_one_json_object_of_the_updaters_contract -- the exact lines of a done step, a failure and a deferral
#       (class and reason and detail in the keys' byte order, `promotion_pending` false, nothing else) and their exit codes 0, 1 and
#       75. Catches a report whose keys, class or exit code the updater would read as another.
#   test_a_kinds_reason_and_detail_cannot_carry_a_second_line -- a detail with a line feed in it stays one line of output (the
#       feed is escaped in the JSON). Catches a report broken in two lines the updater reads as the last one only.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_hook import Class, Outcome
from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_maintenance.hook import (
    MAX_DETAIL,
    REASON_KIND_FAILED,
    REASON_NOT_APPLIED,
    REASON_RUN_RECORD_FAILED,
    HookStep,
    main_with,
    unwired_record,
)
from hostkeeper_daemon_maintenance.hook_input import BytesInput, FileInput
from hostkeeper_daemon_maintenance.hook_kind import KindError, REASON_UNSUPPORTED_KIND
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_ports import KindState, Unwired
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    RUN,
    Effects,
    FakeKind,
    FakeKinds,
    Host,
    LineEnd,
    done,
    ending,
    failed,
    fakes,
    host_of,
    kind_list,
    log_of,
    maintain,
    params_text,
    same_maintain,
    wires,
)
from hostkeeper_steps.clock import BootId


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _text(kind: LineEnd) -> LineEnd:
    """The ending as standard output holds it: the line and its newline."""
    return LineEnd(kind.outcome, kind.line + "\n")


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def test_prepare_returning_deferred_exits_75_and_writes_nothing_else() raises:
    var effects = Effects()
    var macos = FakeKind.applying(Kind.macos(), "26.2", effects).with_prepare(
        KindError.deferred("disk_short", "the data volume has 12 GB free of the 30 GB needed")
    )
    var host = host_of(effects, fakes(macos, FakeKind.applying(Kind.xcode(), "27.2", effects)))
    var ended = host.run_text(HookStep.prepare(), BytesInput.of_text(params_text(kind_list(Kind.xcode(), Kind.macos()))))
    assert_equal(ended.outcome, Outcome.DEFERRED)
    assert_equal(ended.outcome.code(), 75)
    var expected = ending(
        Outcome.DEFERRED,
        Class.ENVIRONMENT,
        Optional[String](String("disk_short")),
        Optional[String](String("the data volume has 12 GB free of the 30 GB needed")),
    )
    assert_equal(ended, _text(expected))
    assert_equal(host.effects_taken(), log_of("macos prepare"))
    assert_true(host.record.is_empty())


def test_prepare_runs_every_kind_and_exits_0() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.applying(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var ended = host.run_text(HookStep.prepare(), BytesInput.of_text(params_text(kind_list(Kind.xcode(), Kind.macos()))))
    assert_equal(ended.outcome.code(), 0)
    assert_equal(ended, _text(done()))
    assert_equal(host.effects_taken(), log_of("macos prepare", "xcode prepare"))


def test_a_failing_cutover_exits_non_zero_with_a_bounded_reason() raises:
    var effects = Effects()
    # One byte, then two-byte characters: byte 256 is inside one.
    var long = String("x", _repeat("é", 600))
    var linux = FakeKind.applying(Kind.linux(), "6.8.0-60", effects).with_cutover(KindError.failed("apt_failed", long))
    var host = host_of(effects, fakes(linux))
    var ended = host.run(HookStep.cutover(), wires(Kind.linux()))
    var cut = String("x", _repeat("é", 127))
    assert_equal(cut.byte_length(), MAX_DETAIL - 1)
    assert_equal(ended, failed("apt_failed", cut))
    assert_equal(ended.outcome.code(), 1)
    assert_equal(host.effects_taken(), log_of("linux cutover"))
    assert_true(host.record.is_empty())


def test_a_detail_at_the_bound_is_kept_and_a_reason_that_is_no_token_is_kind_failed() raises:
    var effects = Effects()
    var whole = _repeat("d", MAX_DETAIL)
    var linux = FakeKind.applying(Kind.linux(), "6.8.0-60", effects).with_verify(
        KindError.failed("Not A Token", whole)
    )
    var host = host_of(effects, fakes(linux))
    host.record.set(Kind.linux(), KindState.applied())
    var ended = host.run(HookStep.verify(), wires(Kind.linux()))
    assert_equal(ended, failed(REASON_KIND_FAILED, whole))


def _check_refused(host: Host[FakeKinds], step: HookStep, json: String, expected: LineEnd) raises:
    var ended = host.run_text(step, BytesInput.of_text(json))
    assert_equal(ended.outcome, expected.outcome, json)
    assert_equal(ended.line, expected.line + "\n", json)
    var values: List[String] = ["run-7", "27B52", "27352", "25.9.9", "abab", "rrrr"]
    for value in values:
        assert_false(value in ended.line, String(value, " in ", ended.line))


def test_the_parameters_never_appear_in_the_output() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.applying(Kind.macos(), "26.2", effects)))
    var sha = _repeat("ab", 32)
    var full = maintain(wires(Kind.macos(), Kind.xcode()))
    full.xcodes.append(XcodeEntry(String("27.2"), String("27B52"), UInt64(3000000000), sha.copy()))
    full.xcode_remove.append(String("25.9.9"))
    full.xcode_default = String("27.2")
    var json = String(
        '{"runId":"run-7","action":"MAINTAIN_ACTION_RUN","kinds":["MAINTENANCE_KIND_MACOS","MAINTENANCE_KIND_XCODE"],',
        '"xcodes":[{"version":"27.2","build":"27B52","size":"3000000000","sha256":"',
        sha,
        '"}],"xcodeRemove":["25.9.9"],"xcodeDefault":"27.2"}',
    )
    var read = MaintainParams.read(BytesInput.of_text(json))
    assert_true(same_maintain(read.maintain(), MaintainParams.new(full.copy()).maintain()))
    var unsupported = failed(REASON_UNSUPPORTED_KIND, "xcode is not supported on this host")
    var not_maintain = failed("params_invalid", "the parameters are not the JSON of a hostkeeper.agent.v1.Maintain")
    _check_refused(host, HookStep.prepare(), json, unsupported)
    _check_refused(host, HookStep.cutover(), json, unsupported)
    _check_refused(host, HookStep.prepare(), json.replace('"27B52"', "27352"), not_maintain)
    _check_refused(
        host,
        HookStep.prepare(),
        '{"runId":"run-7","kinds":["MAINTENANCE_KIND_MACOS"],"xcodeDefault":{"v":"25.9.9"}}',
        not_maintain,
    )
    _check_refused(
        host,
        HookStep.verify(),
        json.replace("run-7", _repeat("r", 65)),
        failed("params_invalid", "run_id is not 1 to 64 bytes"),
    )


def test_verify_checks_each_kind_once_the_record_holds_it_applied() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.applying(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var kinds = wires(Kind.macos(), Kind.xcode())
    host.record.set(Kind.macos(), KindState.reboot_under_way(BootId.uuid("test", BOOT_A)))
    assert_equal(host.run(HookStep.verify(), kinds), failed(REASON_NOT_APPLIED, "macos is not recorded applied"))
    assert_equal(host.effects_taken(), List[String]())
    host.record.set(Kind.macos(), KindState.applied())
    assert_equal(host.run(HookStep.verify(), kinds), failed(REASON_NOT_APPLIED, "xcode is not recorded applied"))
    assert_equal(host.effects_taken(), log_of("macos verify"))
    host.record.set(Kind.xcode(), KindState.applied())
    assert_equal(host.run(HookStep.verify(), kinds), done())
    assert_equal(host.effects_taken(), log_of("macos verify", "xcode verify"))
    var checking = host.with_kinds(
        FakeKinds(
            fakes(
                FakeKind.applying(Kind.macos(), "26.2", effects),
                FakeKind.applying(Kind.xcode(), "27.2", effects).with_verify(
                    KindError.failed("wrong_build", "the Xcode of 27.2 is build 27B51")
                ),
            )
        )
    )
    assert_equal(
        checking.run(HookStep.verify(), kinds),
        failed("wrong_build", "the Xcode of 27.2 is build 27B51"),
    )


def test_the_parameters_come_from_the_file_params_names() raises:
    var dir = scratch(test_tmpdir(), "mh-params-file")
    var file = join(dir, "params.json")
    _put(file, String('{"runId":"', RUN, '","kinds":["MAINTENANCE_KIND_LINUX"]}'))
    var effects = Effects()
    var host = Host[FakeKinds](effects, FakeKinds(fakes(FakeKind.applying(Kind.linux(), "1", effects))))
    var ports = host.ports_with_record(Unwired())

    var prepared = String()
    assert_equal(main_with(HookStep.prepare(), FileInput(file), ports, prepared), Outcome.SUCCESS)
    assert_equal(prepared, done().line + "\n")
    assert_equal(host.effects_taken(), log_of("linux prepare"))

    var verified = String()
    assert_equal(main_with(HookStep.verify(), FileInput(file), ports, verified), Outcome.FAILURE)
    assert_equal(verified, failed(REASON_NOT_APPLIED, "linux is not recorded applied").line + "\n")

    var missing = join(dir, "missing.json")
    var absent = String()
    assert_equal(main_with(HookStep.prepare(), FileInput(missing), ports, absent), Outcome.FAILURE)
    var expected = failed(
        "params_invalid",
        String("the parameters could not be read: ", missing, ": No such file or directory (os error 2)"),
    )
    assert_equal(absent, expected.line + "\n")


def test_unwired_record_names_the_cutover_alone() raises:
    var refused = unwired_record(HookStep.cutover())
    assert_true(Bool(refused))
    var ending_ = refused.value().copy()
    assert_equal(ending_.outcome, Outcome.FAILURE)
    assert_equal(ending_.reason.value(), String(REASON_RUN_RECORD_FAILED))
    assert_equal(ending_.detail.value(), "this host keeps no run record yet")
    assert_false(Bool(unwired_record(HookStep.prepare())))
    assert_false(Bool(unwired_record(HookStep.verify())))

    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.applying(Kind.reboot(), "1", effects)))
    var ports = host.ports_with_record(Unwired())
    var written = String()
    var outcome = main_with(
        HookStep.cutover(), BytesInput.of_text(params_text(kind_list(Kind.reboot()))), ports, written
    )
    assert_equal(outcome, Outcome.FAILURE)
    assert_equal(written, failed(REASON_RUN_RECORD_FAILED, "this host keeps no run record yet").line + "\n")
    assert_equal(host.effects_taken(), log_of("reboot cutover"))


def test_the_step_words_are_the_three_the_command_line_takes() raises:
    assert_equal(HookStep.from_word("prepare").value(), HookStep.prepare())
    assert_equal(HookStep.from_word("cutover").value(), HookStep.cutover())
    assert_equal(HookStep.from_word("verify").value(), HookStep.verify())
    var others: List[String] = ["rollback", "Prepare", "", "-", "prepare "]
    for word in others:
        assert_false(Bool(HookStep.from_word(word)), word)
    assert_equal(HookStep.prepare().word(), "prepare")
    assert_equal(HookStep.cutover().word(), "cutover")
    assert_equal(HookStep.verify().word(), "verify")
    assert_equal(String(HookStep.prepare()), "Prepare")
    assert_equal(String(HookStep.cutover()), "Cutover")
    assert_equal(String(HookStep.verify()), "Verify")
    assert_true(HookStep.prepare() != HookStep.verify())


def test_each_ending_is_one_json_object_of_the_updaters_contract() raises:
    var effects = Effects()
    var deferring = FakeKind.applying(Kind.linux(), "6.8", effects).with_prepare(
        KindError.deferred("apt_busy", "another apt holds the lock")
    )
    var failing = FakeKind.applying(Kind.reboot(), "1", effects).with_prepare(KindError.failed("no_shutdown", "no"))
    var host = host_of(effects, fakes(deferring, failing, FakeKind.applying(Kind.macos(), "26.2", effects)))
    var ok = host.run(HookStep.prepare(), wires(Kind.macos()))
    assert_equal(ok.line, '{"class":"release","promotion_pending":false}')
    assert_equal(ok.outcome.code(), 0)
    var bad = host.run(HookStep.prepare(), wires(Kind.reboot()))
    assert_equal(bad.line, '{"class":"release","detail":"no","promotion_pending":false,"reason":"no_shutdown"}')
    assert_equal(bad.outcome.code(), 1)
    var later = host.run(HookStep.prepare(), wires(Kind.linux()))
    assert_equal(
        later.line,
        '{"class":"environment","detail":"another apt holds the lock","promotion_pending":false,"reason":"apt_busy"}',
    )
    assert_equal(later.outcome.code(), 75)


def test_a_kinds_reason_and_detail_cannot_carry_a_second_line() raises:
    var effects = Effects()
    var linux = FakeKind.applying(Kind.linux(), "6.8", effects).with_cutover(
        KindError.failed("apt_failed", "first\nsecond")
    )
    var host = host_of(effects, fakes(linux))
    var ended = host.run_text(HookStep.cutover(), BytesInput.of_text(params_text(kind_list(Kind.linux()))))
    assert_equal(ended.outcome.code(), 1)
    assert_true(ended.line.endswith("\n"))
    assert_equal(ended.line.count("\n"), 1)
    assert_true("first\\nsecond" in ended.line)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
