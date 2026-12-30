# =============================================================================
# test_cli_hook_run.mojo -- `hostkeeper maintenance-hook` as the binary runs it: the exit status and the one report line on standard
# output, with no exec, and the refusal of a `cutover` on a host that keeps no run record.
# =============================================================================
#
# The port of the two tests of crates/hostkeeper-daemon/tests/maintenance_hook_params.rs that go through the binary's command line,
# `the_binary_runs_the_hook_and_exits_with_its_code` and `a_cutover_is_refused_while_the_host_keeps_no_run_record`, over the host
# this test runs on (the kinds of its platform, no program of the host's package manager is asked for).
#
# Tests:
#   * test_the_binary_runs_the_hook_and_exits_with_its_code: a parsed line (`run`), `run_from` (with an exec that records and runs
#     nothing) and `run_with` each run a `verify` over a parameters file and exit 1 with the contract's one report line on standard
#     output and nothing on standard error, `run_record_failed` while no run record is beside the file and `not_applied` once one is.
#     Catches `maintenance-hook` dispatched to the daemon or exec'd into another binary, a report said on standard error, and a
#     `verify` that passes a kind the record does not hold applied.
#   * test_a_cutover_is_refused_while_the_host_keeps_no_run_record: `unwired_record` names the `cutover` alone (failed
#     `run_record_failed`, "this host keeps no run record yet"); a `cutover --params -` through `run` and through `hook_main_on`
#     over an input that fails when read exits 1 with that report, so the parameters were never read. Catches a cutover that
#     installs updates on a host that cannot record that it did, and a refusal made after the parameters are read.
#   * test_a_prepare_and_a_verify_on_standard_input_are_not_refused_for_want_of_a_record: a `prepare` and a `verify` over
#     parameters on standard input go on to their kinds (a `verify` is `not_applied`, a `prepare` of a kind the platform has no
#     work for `unsupported_kind`). Catches a refusal of the steps that need no record.
#
# Not ported: the clap exit status 2 of a wrong flag (`test_cli_parse_hook`, `test_cli_run_seams`).
#
# Deviations from the Rust: the report is read back through `testing_hook.failed(..).line` (the Rust `line(..)`); a host that has a
# record is a `MaintenanceStore` over the scratch directory the parameters file is in, as `StoreRecord.beside_params` reads it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Outcome

from hostkeeper_steps._sys import write_private
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_rig import kinds_of, record
from hostkeeper_steps.maintenance_store import MaintenanceStore

from hostkeeper_daemon.cli import run, run_from, run_with
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.cli_parse import parse
from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.maintenance_hook_host import hook_main_on
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_cli import RecordedExec, line
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_maintenance.hook import HookStep, unwired_record
from hostkeeper_daemon_maintenance.hook_input import BytesInput
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, BrokenInput, FakeBootId, failed

comptime NO_RECORD = "this host keeps no run record yet"
"""What a hook with no run record says of a refused `cutover`."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# The parameters of run `run-1` over `kind` (a wire name such as MAINTENANCE_KIND_LINUX), written as `params.json` in `scratch`.
def _params_file(scratch: Scratch, kind: String) raises -> String:
    var file = scratch.join("params.json")
    var text = '{"runId":"run-1","kinds":["' + kind + '"]}'
    write_private(file, text.as_bytes())
    return file^


# The names of the services of the records these tests write.
def _names() -> List[String]:
    var names = List[String]()
    names.append("a")
    return names^


# How many lines the text holds: the number of its new lines.
def _lines(text: String) -> Int:
    var count = 0
    for byte in text.as_bytes():
        if byte == UInt8(10):
            count += 1
    return count


# Checks `text` is exactly one report line of class release, failed with `reason`, and nothing else.
def _is_one_failure(text: String, reason: String) raises:
    assert_equal(_lines(text), 1, text)
    assert_true(text.startswith('{"class":"release"'), text)
    assert_true(('"reason":"' + reason + '"') in text, text)
    assert_true(text.endswith("}\n"), text)


# Proves `hostkeeper maintenance-hook verify --params <file>` is run by the binary and not handed on: from a parsed line, from
# `run_from` (whose exec records and runs nothing, and is asked for nothing) and from `run_with`, it exits 1 with the contract's one
# report line on standard output and nothing on standard error. While no run record is beside the file the line is
# `run_record_failed`; once the directory holds a run's record that has the kind pending it is `not_applied`, "linux is not
# recorded applied", byte for byte. Catches `maintenance-hook` dispatched to the daemon or exec'd into another binary, a report
# said on standard error, and a `verify` that passes a kind the record does not hold applied.
def test_the_binary_runs_the_hook_and_exits_with_its_code() raises:
    var scratch = Scratch.new("cli-hook-run")
    var file = _params_file(scratch, "MAINTENANCE_KIND_LINUX")
    var words = _words("maintenance-hook", "verify", "--params", file)
    var packaged = List[String]()
    packaged.append("/usr/bin/hostkeeper")
    var exec = RecordedExec()

    var parsed = Streams.captured()
    assert_equal(Int(run(parse(line(words)), parsed)), EXIT_FAILED)
    _is_one_failure(parsed.out.text(), "run_record_failed")
    assert_true("there is no run record" in parsed.out.text(), parsed.out.text())
    assert_equal(parsed.err.text(), "")
    var from_main = Streams.captured()
    var status = run_from(line(words), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, from_main)
    assert_equal(Int(status), EXIT_FAILED)
    assert_equal(from_main.out.text(), parsed.out.text())
    assert_equal(from_main.err.text(), "")
    assert_equal(len(exec.calls()), 0)
    var through = Streams.captured()
    assert_equal(Int(run_with(parse(line(words)), SystemdVars.none(), through)), EXIT_FAILED)
    assert_equal(through.out.text(), parsed.out.text())
    assert_equal(through.err.text(), "")

    MaintenanceStore(scratch.path).save(record(kinds_of(RecordKind.linux()), _names()))
    var expected = failed("not_applied", "linux is not recorded applied").line + "\n"
    var recorded = Streams.captured()
    assert_equal(Int(run(parse(line(words)), recorded)), EXIT_FAILED)
    assert_equal(recorded.out.text(), expected)
    assert_equal(recorded.err.text(), "")
    var again = Streams.captured()
    var ended = run_from(line(words), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, again)
    assert_equal(Int(ended), EXIT_FAILED)
    assert_equal(again.out.text(), expected)
    assert_equal(len(exec.calls()), 0)
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


# Proves the binary's `cutover` is refused before any kind runs while the host keeps no run record: `unwired_record` names the
# `cutover` alone (failed, reason `run_record_failed`, detail "this host keeps no run record yet"; none for `prepare` and `verify`),
# and `cutover --params -` exits 1 with that report as the one line of standard output and nothing on standard error, both through
# `run` and through `hook_main_on` over an input whose every read fails, so the parameters were never read. Catches a cutover that
# installs updates on a host that cannot record that it did, and a refusal made after the parameters are read.
def test_a_cutover_is_refused_while_the_host_keeps_no_run_record() raises:
    var ending = unwired_record(HookStep.cutover())
    assert_true(Bool(ending))
    assert_true(ending.value().outcome == Outcome.FAILURE)
    assert_equal(ending.value().reason.value(), "run_record_failed")
    assert_equal(ending.value().detail.value(), NO_RECORD)
    assert_false(Bool(unwired_record(HookStep.prepare())))
    assert_false(Bool(unwired_record(HookStep.verify())))

    var expected = failed("run_record_failed", NO_RECORD).line + "\n"
    var words = _words("maintenance-hook", "cutover", "--params", "-")
    var streams = Streams.captured()
    assert_equal(Int(run(parse(line(words)), streams)), EXIT_FAILED)
    assert_equal(streams.out.text(), expected)
    assert_equal(streams.err.text(), "")

    var direct = Streams.captured()
    var code = hook_main_on(
        HookArgs("cutover", "-", 300), direct, HostPlatform.linux(), "0.1.0", BrokenInput(), FakeBootId(BOOT_A)
    )
    assert_equal(Int(code), EXIT_FAILED)
    assert_equal(direct.out.text(), expected)
    assert_equal(direct.err.text(), "")


# Proves a `prepare` and a `verify` over parameters on standard input are not refused for want of a run record: the `verify` of a
# kind the host's record does not hold is `not_applied` ("reboot is not recorded applied") and the `prepare` of the kind on a
# platform with no work for it is `unsupported_kind` ("reboot is not supported on this host"), each exit 1 with its own line.
# Catches a refusal of the steps that need no record, which would fail every run whose parameters come on standard input.
def test_a_prepare_and_a_verify_on_standard_input_are_not_refused_for_want_of_a_record() raises:
    var text = '{"runId":"run-1","kinds":["MAINTENANCE_KIND_REBOOT"]}'
    var verify = Streams.captured()
    var verified = hook_main_on(
        HookArgs("verify", "-", 300), verify, HostPlatform.macos(), "0.1.0", BytesInput.of_text(text), FakeBootId(BOOT_A)
    )
    assert_equal(Int(verified), EXIT_FAILED)
    assert_equal(verify.out.text(), failed("not_applied", "reboot is not recorded applied").line + "\n")
    assert_equal(verify.err.text(), "")
    var prepare = Streams.captured()
    var prepared = hook_main_on(
        HookArgs("prepare", "-", 300), prepare, HostPlatform.macos(), "0.1.0", BytesInput.of_text(text), FakeBootId(BOOT_A)
    )
    assert_equal(Int(prepared), EXIT_FAILED)
    assert_equal(prepare.out.text(), failed("unsupported_kind", "reboot is not supported on this host").line + "\n")
    assert_equal(prepare.err.text(), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
