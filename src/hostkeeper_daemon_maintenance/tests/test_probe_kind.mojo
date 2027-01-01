# =============================================================================
# test_probe_kind.mojo -- the `probe` kind of a Mac: the programs it runs on a drained Mac, the probe file it keeps and its refusals.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/probe_tests.rs (five tests), over a fake Mac whose programs answer by
# path and exact arguments (a `KeyedToolRunner`), a clock fixed at one second and a scratch directory standing for the run's.
# Tests of the archive check the kind may be given are written with a fake `ArchiveSteps`.
#
# Deviations from the Rust: the programs run through a `ToolRunner` (the Rust's `Programs` port is the hook's macOS kind's, which
# another package holds); a run with no answer is the fake's `the fake has no answer` spawn failure, where the Rust's was `No
# such file or directory (os error 2)`; a run directory that is not there fails with this port's `IoError` text.
#
# Tests:
#   test_a_probe_runs_each_step_in_order_and_keeps_what_each_gave  -- all eight programs once in order at the step deadline; the
#       whole probe file; `verify` passes. Catches a step left out, run twice or out of order, another program or arguments.
#   test_a_program_that_fails_is_a_result_and_the_probe_goes_on  -- exit 1, a deadline, a signal and a program that cannot start are
#       kept and the later programs run. Catches a probe that stops at the first failure.
#   test_an_output_keeps_both_streams_and_is_cut_to_its_bound_at_a_character  -- `joined`, `bounded` and a cut output of a run.
#       Catches standard error dropped, an output over the bound or a cut inside a character.
#   test_a_probe_whose_file_cannot_be_written_fails  -- no run directory and a directory that is not there fail
#       `probe_unwritten`. Catches an applied probe with nothing kept.
#   test_verify_finds_this_runs_probe_or_fails  -- no file, another run's probe, a file over its bound and garbage fail
#       `probe_missing`; `after_reboot` is unsupported. Catches an earlier run's probe taken for this run's.
#   test_a_new_probe_replaces_the_last_whole  -- the second replaces the first and no staged file stays. Catches an appended probe.
#   test_an_archive_in_the_order_is_prepared_and_its_steps_replace_the_probes  -- with an archive named and a check, `prepare` and
#       the check's steps run in place of the eight programs; with none named the eight run and the check is not asked. Catches an
#       archive check run for a probe of none.
#   test_a_kind_with_no_check_ignores_the_archive_the_order_names  -- no check: prepare does nothing and the eight run. Catches a
#       probe that fails for an order the kind cannot check.
#   test_the_steps_are_the_programs_the_proof_reads  -- the table of steps. Catches a changed program or name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind as WireKind, MaintenanceProbe, MaintenanceProbeStep, XcodeEntry
from hostkeeper_steps._sys import IoError, join, list_names, write_atomic
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, maintain_of
from hostkeeper_daemon_maintenance.probe_file import MAX_PROBE_FILE_BYTES, PROBE_FILE, read_probe
from hostkeeper_daemon_maintenance.probe_kind import (
    NoArchive,
    ProbeKind,
    ArchiveSteps,
    REASON_PROBE_MISSING,
    REASON_PROBE_UNWRITTEN,
    STEP_DEADLINE_SECS,
    probe_steps,
    bounded,
    joined,
)
from hostkeeper_daemon_maintenance.report_bounds import MAX_PROBE_OUTPUT
from hostkeeper_daemon_maintenance.testing_look import repeat, scratch
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput
from hostkeeper_daemon_maintenance.unix_source import UnixSource

comptime NOW: UInt64 = 1_800_000_000
"""The clock's second."""


struct FakeArchive(ArchiveSteps, Copyable, Movable):
    """A check of an archive that records what it was asked and answers one step. A handle: copies share one record."""

    var asked: Notes
    var prepare_failure: Optional[KindError]

    def __init__(out self, asked: Notes, prepare_failure: Optional[KindError] = None):
        self.asked = asked.copy()
        self.prepare_failure = prepare_failure.copy()

    def present(self) -> Bool:
        return True

    def prepare(self, xcodes: List[XcodeEntry]) raises KindError:
        self.asked.add("prepare " + String(len(xcodes)))
        if self.prepare_failure:
            raise self.prepare_failure.value().copy()

    def steps(self, xcodes: List[XcodeEntry]) -> List[MaintenanceProbeStep]:
        self.asked.add("steps " + String(len(xcodes)))
        var out = List[MaintenanceProbeStep]()
        out.append(MaintenanceProbeStep(String("archive"), Optional[Int32](Int32(0)), String("checked"), False))
        return out^


def _step_args(i: Int) -> List[String]:
    return probe_steps()[i].args.copy()


def _nobody_logged_in() raises -> KeyedToolRunner:
    """A Mac as the farm's were read with nobody logged in: root at the console, nobody in `who`, the hook as root in the System
    domain with an empty environment, macOS 27.2.1 and FileVault off."""
    var tool = KeyedToolRunner()
    tool.always("/usr/bin/stat", args("-f", "%Su", "/dev/console"), success("root\n"))
    tool.always("/usr/bin/who", List[String](), success(""))
    tool.always("/usr/bin/id", List[String](), success("uid=0(root) gid=0(wheel) groups=0(wheel),1(daemon)\n"))
    tool.always("/bin/launchctl", args("managername"), success("System\n"))
    tool.always("/usr/bin/env", List[String](), success(""))
    tool.always(
        "/usr/bin/sw_vers",
        List[String](),
        success("ProductName:\t\tmacOS\nProductVersion:\t\t27.2.1\nBuildVersion:\t\t26B131\n"),
    )
    tool.always("/usr/bin/fdesetup", args("status"), success("FileVault is Off.\n"))
    tool.always("/usr/bin/fdesetup", args("supportsauthrestart"), success("true\n"))
    return tool^


def _probe(tool: KeyedToolRunner, dir: Optional[String]) -> ProbeKind[KeyedToolRunner, UnixSource, NoArchive]:
    return ProbeKind[KeyedToolRunner, UnixSource, NoArchive](tool.copy(), UnixSource.manual(NOW), dir, NoArchive())


def _params(run_id: String) raises -> MaintainParams:
    return MaintainParams.new(maintain_of(run_id, [WireKind(WireKind.MAINTENANCE_KIND_PROBE)]))


def _kept(name: String, code: Optional[Int32], output: String, cut: Bool) -> MaintenanceProbeStep:
    return MaintenanceProbeStep(name, code, output, cut)


def _every_step_ran() -> List[ToolCall]:
    """Every program of `STEPS`, each at the step deadline, in order."""
    var out = List[ToolCall]()
    var table = probe_steps()
    for i in range(len(table)):
        out.append(ToolCall(table[i].program, _step_args(i), STEP_DEADLINE_SECS))
    return out^


def _same(a: List[MaintenanceProbeStep], b: List[MaintenanceProbeStep]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if (
            a[i].name != b[i].name
            or a[i].exit_code != b[i].exit_code
            or a[i].output != b[i].output
            or a[i].cut != b[i].cut
        ):
            return False
    return True


def _failed(reason: String, detail: String) -> KindError:
    return KindError.failed(reason, detail)


def _cutover_of[
    K: MaintenanceKind
](kind: K, run_id: String) raises -> Cutover:
    try:
        return kind.cutover(_params(run_id))
    except e:
        raise Error(String(e))


def _cutover_error[K: MaintenanceKind](kind: K, run_id: String) raises -> KindError:
    var params = _params(run_id)
    try:
        _ = kind.cutover(params)
    except e:
        return e.copy()
    raise Error("the cutover succeeded, a failure was expected")


def _verify_error[K: MaintenanceKind](kind: K, run_id: String) raises -> KindError:
    var params = _params(run_id)
    try:
        kind.verify(params)
    except e:
        return e.copy()
    raise Error("the verify passed, a failure was expected")


# Proves a probe runs each program of its list once, in order, by its absolute path with its deadline, and keeps in the probe file
# the run's id, the clock's second, and for each step its name, its exit code and its output, the lines of a multi-line output
# trimmed and joined by `; `, an empty output kept empty; the `cutover` answers applied. Catches a step left out, run twice or out
# of order, a program run by another path or with other arguments, an output kept with its tabs and newlines, an exit code lost, or
# a probe file that does not say which run wrote it.
def test_a_probe_runs_each_step_in_order_and_keeps_what_each_gave() raises:
    var dir = scratch("probe_kind_all")
    var tool = _nobody_logged_in()
    var probe = _probe(tool, Optional[String](dir))
    probe.prepare(_params("run-1"))
    assert_equal(len(tool.calls()), 0)
    assert_true(probe.cutover(_params("run-1")) == Cutover.applied("8 steps"))
    assert_true(tool.calls() == _every_step_ran())
    var written = read_probe(join(dir, PROBE_FILE))
    assert_equal(written.run_id, "run-1")
    assert_equal(written.probed_unix, NOW)
    var expected = List[MaintenanceProbeStep]()
    expected.append(_kept("console", Optional[Int32](Int32(0)), "root", False))
    expected.append(_kept("who", Optional[Int32](Int32(0)), "", False))
    expected.append(_kept("id", Optional[Int32](Int32(0)), "uid=0(root) gid=0(wheel) groups=0(wheel),1(daemon)", False))
    expected.append(_kept("managername", Optional[Int32](Int32(0)), "System", False))
    expected.append(_kept("env", Optional[Int32](Int32(0)), "", False))
    expected.append(
        _kept(
            "sw_vers",
            Optional[Int32](Int32(0)),
            "ProductName:\t\tmacOS; ProductVersion:\t\t27.2.1; BuildVersion:\t\t26B131",
            False,
        )
    )
    expected.append(_kept("fdesetup_status", Optional[Int32](Int32(0)), "FileVault is Off.", False))
    expected.append(_kept("fdesetup_supportsauthrestart", Optional[Int32](Int32(0)), "true", False))
    assert_true(_same(written.steps, expected))
    probe.verify(_params("run-1"))


# Proves a program that exits non-zero, writes on standard error, cannot be started, is killed at its deadline or ends by a signal
# is kept as a result, with its exit code (none when it did not exit by itself) and what it wrote or why it did not run, and the
# probe goes on to the next program and still answers applied. Catches a probe that stops at the first program that fails (and so
# leaves the later steps, the ones the proof needs, unread), a failed program that halts the host, or a non-zero exit kept as 0.
def test_a_program_that_fails_is_a_result_and_the_probe_goes_on() raises:
    var dir = scratch("probe_kind_fail")
    var tool = _nobody_logged_in()
    tool.always("/usr/bin/fdesetup", args("status"), exited(1, "", "Error: unable to read FileVault status.\n"))
    tool.always_failure("/usr/bin/who", List[String](), ToolFailure.timed_out())
    tool.always("/usr/bin/env", List[String](), ToolOutput.signaled())
    tool.always_failure("/bin/launchctl", args("managername"), ToolFailure.spawn("No such file or directory (os error 2)"))
    var probe = _probe(tool, Optional[String](dir))
    assert_true(probe.cutover(_params("run-2")) == Cutover.applied("8 steps"))
    assert_true(tool.calls() == _every_step_ran())
    var steps = read_probe(join(dir, PROBE_FILE)).steps.copy()
    assert_true(
        _same(
            [steps[1].copy()],
            [_kept("who", Optional[Int32](), "/usr/bin/who was killed at its deadline of 60s", False)],
        )
    )
    assert_true(
        _same(
            [steps[3].copy()],
            [
                _kept(
                    "managername",
                    Optional[Int32](),
                    "/bin/launchctl did not start: No such file or directory (os error 2)",
                    False,
                )
            ],
        )
    )
    assert_true(_same([steps[4].copy()], [_kept("env", Optional[Int32](), "", False)]))
    assert_true(
        _same(
            [steps[6].copy()],
            [_kept("fdesetup_status", Optional[Int32](Int32(1)), "Error: unable to read FileVault status.", False)],
        )
    )
    assert_true(
        _same(
            [steps[7].copy()],
            [_kept("fdesetup_supportsauthrestart", Optional[Int32](Int32(0)), "true", False)],
        )
    )


# Proves an output is the lines of standard output, then of standard error, and one longer than its bound is cut to exactly 128
# bytes at a character's boundary, marked cut; one of exactly 128 bytes is kept whole and not marked. Catches standard error dropped
# or put first, an output over the report's bound (which the coordinator refuses whole, losing the probe), a cut inside a
# character, or a cut that is not said.
def test_an_output_keeps_both_streams_and_is_cut_to_its_bound_at_a_character() raises:
    assert_equal(joined(["a\n\n  b  \n", "warning: c\n"]), "a; b; warning: c")
    assert_equal(joined(["", "\n \n"]), "")
    var exact = repeat("x", MAX_PROBE_OUTPUT)
    var kept = bounded(exact)
    assert_equal(kept[0], exact)
    assert_true(not kept[1])
    var wide = bounded(repeat("x", MAX_PROBE_OUTPUT - 1) + "é")
    assert_equal(wide[0], repeat("x", MAX_PROBE_OUTPUT - 1))
    assert_true(wide[1])
    var plain = bounded(repeat("x", MAX_PROBE_OUTPUT + 1))
    assert_equal(plain[0], exact)
    assert_true(plain[1])

    var dir = scratch("probe_kind_cut")
    var tool = _nobody_logged_in()
    tool.always("/usr/bin/env", List[String](), exited(0, repeat("e=", 100) + "\n", "env: note\n"))
    _ = _cutover_of(_probe(tool, Optional[String](dir)), "run-3")
    var env = read_probe(join(dir, PROBE_FILE)).steps[4].copy()
    assert_true(_same([env^], [_kept("env", Optional[Int32](Int32(0)), repeat("e=", 64), True)]))


# Proves a probe whose file cannot be written fails `probe_unwritten`, naming why: a hook with no run directory (its parameters on
# standard input), which runs no program, and a run directory that is not there. Catches a probe that answers applied with nothing
# kept, so that the run ends done and the operator reads an older probe as this run's.
def test_a_probe_whose_file_cannot_be_written_fails() raises:
    var tool = _nobody_logged_in()
    var none = _cutover_error(_probe(tool, Optional[String]()), "run-4")
    assert_true(
        none == _failed(REASON_PROBE_UNWRITTEN, "the probe file could not be written: the hook keeps no run directory")
    )
    assert_equal(len(tool.calls()), 0)
    var gone = join(scratch("probe_kind_gone"), "gone")
    var missing = _cutover_error(_probe(tool, Optional[String](gone)), "run-4")
    assert_true(
        missing
        == _failed(
            REASON_PROBE_UNWRITTEN, "the probe file could not be written: " + IoError.os(2).message
        )
    )


# Proves `verify` passes only when the probe file holds this run's probe, and fails `probe_missing` naming why for no file, another
# run's probe, a file over its bound and one that is not a probe; `after_reboot`, which a probe never asks for, answers
# `unsupported_kind`. Catches a run that ends done while the report shows an earlier run's probe, or a file that is read whatever its
# size.
def test_verify_finds_this_runs_probe_or_fails() raises:
    var dir = scratch("probe_kind_verify")
    var probe = _probe(_nobody_logged_in(), Optional[String](dir))
    assert_true(
        _verify_error(probe, "run-5")
        == _failed(REASON_PROBE_MISSING, "the probe file could not be read: " + IoError.os(2).message)
    )
    _ = _cutover_of(probe, "run-4")
    assert_true(
        _verify_error(probe, "run-5") == _failed(REASON_PROBE_MISSING, "the probe file holds the probe of run run-4")
    )
    var large = List[UInt8]()
    for _ in range(MAX_PROBE_FILE_BYTES + 1):
        large.append(0x0A)
    write_atomic(dir, PROBE_FILE, Span(large))
    assert_true(
        _verify_error(probe, "run-5")
        == _failed(REASON_PROBE_MISSING, "the probe file could not be read: 8193 bytes, more than 8192")
    )
    write_atomic(dir, PROBE_FILE, Span([UInt8(0xFF)]))
    assert_equal(_verify_error(probe, "run-5").reason, REASON_PROBE_MISSING)
    var after = String()
    try:
        _ = probe.after_reboot(_params("run-5"))
    except e:
        after = String(e)
    assert_equal(after, String(KindError.unsupported(Kind.probe())))
    assert_true(not probe.restart(_params("run-5")))


# Proves a second probe replaces the first whole, and leaves no staged file beside it. Catches a probe file appended to, or a
# staged file left in the run directory.
def test_a_new_probe_replaces_the_last_whole() raises:
    var dir = scratch("probe_kind_again")
    var probe = _probe(_nobody_logged_in(), Optional[String](dir))
    _ = _cutover_of(probe, "run-6")
    _ = _cutover_of(probe, "run-7")
    var written = read_probe(join(dir, PROBE_FILE))
    assert_equal(written.run_id, "run-7")
    assert_equal(len(written.steps), 8)
    assert_equal(list_names(dir), [String(PROBE_FILE)])


def _archive_params(run_id: String) raises -> MaintainParams:
    var maintain = maintain_of(run_id, [WireKind(WireKind.MAINTENANCE_KIND_PROBE)])
    maintain.xcodes.append(XcodeEntry(String("27.2"), String("27B52"), UInt64(3000000000), repeat("ab", 32)))
    return MaintainParams.new(maintain^)


# Proves a kind given an archive check, for an order that names an Xcode archive, runs the check's `prepare` and keeps the check's
# steps in place of the eight programs (none is run); for an order that names none the eight run and the check is not asked; a
# `prepare` that fails is the failure of the kind's. Catches an archive check run for a probe of none, or the eight programs run on
# top of an archive's.
def test_an_archive_in_the_order_is_prepared_and_its_steps_replace_the_probes() raises:
    var dir = scratch("probe_kind_archive")
    var tool = _nobody_logged_in()
    var asked = Notes()
    var probe = _probe(tool, Optional[String](dir)).with_archive_check(FakeArchive(asked))
    probe.prepare(_archive_params("run-8"))
    assert_true(probe.cutover(_archive_params("run-8")) == Cutover.applied("1 steps"))
    assert_equal(asked.lines(), [String("prepare 1"), String("steps 1")])
    assert_equal(len(tool.calls()), 0)
    var written = read_probe(join(dir, PROBE_FILE))
    assert_true(_same(written.steps, [_kept("archive", Optional[Int32](Int32(0)), "checked", False)]))

    var plain = Notes()
    var again = _probe(tool, Optional[String](dir)).with_archive_check(FakeArchive(plain))
    again.prepare(_params("run-9"))
    assert_true(again.cutover(_params("run-9")) == Cutover.applied("8 steps"))
    assert_equal(plain.lines(), [String("prepare 0")])
    assert_equal(len(tool.calls()), 8)

    var refused = KindError.deferred("no_space", "the archive does not fit")
    var failing = _probe(tool, Optional[String](dir)).with_archive_check(FakeArchive(Notes(), Optional[KindError](refused.copy())))
    var failure = KindError.failed("", "")
    var archive_params = _archive_params("run-10")
    try:
        failing.prepare(archive_params)
    except e:
        failure = e.copy()
    assert_true(failure == refused)


# Proves a kind with no archive check ignores the archive an order names: its `prepare` does nothing and the eight programs run.
# Catches a probe that fails for an order the kind cannot check.
def test_a_kind_with_no_check_ignores_the_archive_the_order_names() raises:
    var dir = scratch("probe_kind_nocheck")
    var tool = _nobody_logged_in()
    var probe = _probe(tool, Optional[String](dir))
    probe.prepare(_archive_params("run-11"))
    assert_true(probe.cutover(_archive_params("run-11")) == Cutover.applied("8 steps"))
    assert_equal(len(tool.calls()), 8)


# Proves the probe's programs are the eight the proof reads, by name, absolute path and arguments, in order. Catches a changed
# program, name or argument.
def test_the_steps_are_the_programs_the_proof_reads() raises:
    var names = [
        "console", "who", "id", "managername", "env", "sw_vers", "fdesetup_status", "fdesetup_supportsauthrestart",
    ]
    var programs = [
        "/usr/bin/stat", "/usr/bin/who", "/usr/bin/id", "/bin/launchctl", "/usr/bin/env", "/usr/bin/sw_vers",
        "/usr/bin/fdesetup", "/usr/bin/fdesetup",
    ]
    var table = probe_steps()
    assert_equal(len(table), 8)
    for i in range(8):
        assert_equal(table[i].name, names[i])
        assert_equal(table[i].program, programs[i])
    assert_equal(STEP_DEADLINE_SECS, UInt64(60))
    assert_equal(MAX_PROBE_OUTPUT, 128)
    assert_true(_step_args(0) == args("-f", "%Su", "/dev/console"))
    assert_true(_step_args(7) == args("supportsauthrestart"))
    assert_equal(len(_step_args(1)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
