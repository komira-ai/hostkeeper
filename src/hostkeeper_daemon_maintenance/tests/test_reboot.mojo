# =============================================================================
# test_reboot.mojo -- the collector `reboot` of the maintenance look: the reboots the host itself says it needs, by the file
# /run/reboot-required, `needrestart -b` and `needs-restarting -r`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_reboot_tests.rs (eleven tests), over a scratch directory standing for the
# host's files and two scripted programs that record their calls. Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/needrestart/{ksta1,ksta3-services,unknown-line}.txt` from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the scripted programs are `FakeToolRunner`s that answer in call order (the Rust `FakeLaunchctl`
# holds the program and answers by arguments); each recorded call is asserted with its program, arguments and deadline.
#
# Tests:
#   test_the_collector_is_named_reboot_and_is_built_over_the_host  -- the name. Catches a renamed collector.
#   test_a_host_with_no_source_has_nothing_due  -- no file, no program: nothing due and no program run. Catches a program run
#       that is not installed.
#   test_the_reboot_required_file_makes_a_reboot_due  -- the file gives one due item `reboot-required`. Catches a file that is
#       not read or a wrong reason.
#   test_needrestart_with_the_kernel_current_makes_nothing_due  -- kernel state 1, called as `needrestart -b` alone. Catches a
#       current kernel that raises a reboot, and other arguments.
#   test_needrestart_with_a_newer_kernel_makes_a_reboot_due  -- kernel state 3 gives `needrestart`; the service, container,
#       session and microcode lines are known. Catches a service restart taken for a reboot, and known lines counted.
#   test_needrestart_lines_that_are_not_known_are_counted  -- three unknown lines counted, the known one still acts. Catches an
#       unknown line dropped or one that stops the parse.
#   test_a_failing_needrestart_fails_the_collector  -- an exit code and a time out each fail with the step's reason. Catches a
#       failed needrestart read as no reboot.
#   test_needs_restarting_exit_one_makes_a_reboot_due  -- exit 1 is due as `needs-restarting`, exit 0 is not; both ran with
#       `-r`. Catches the two exits swapped.
#   test_needs_restarting_with_another_exit_fails_the_collector  -- exit 3 fails with the code and the first error line.
#       Catches an exit other than 0 and 1 read as a reboot or as nothing.
#   test_every_source_that_says_so_adds_its_reboot_in_order  -- file, needrestart, needs-restarting in this order. Catches a
#       source skipped after another said so, and a changed order.
#   test_the_kernel_state_decides_the_reboot  -- states 2 and 3 are a reboot, 0 is not, a word is one unparsed line. Catches
#       the ABI-change state missed.
#   test_each_program_runs_with_its_own_arguments_and_the_deadline  -- program, arguments and 60 seconds of each call. Catches
#       a changed program path or deadline.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect import Look, Section, reboot_item
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.reboot import (
    DEADLINE_SECS,
    NEEDRESTART,
    NEEDS_RESTARTING,
    NeedrestartListing,
    RebootNeed,
    parse_needrestart,
    reboot_need_at_host,
)
from hostkeeper_daemon_maintenance.testing_look import due_section, put_empty, scratch, section_eq
from hostkeeper_daemon_maintenance.tool_runner import FakeToolRunner, ToolCall, ToolFailure, ToolOutput
from hostkeeper_proto.agent_maintenance import DueItem
from hostkeeper_steps._sys import read_text

comptime KSTA1_FILE = "fixtures/maintenance/needrestart/ksta1.txt"
comptime KSTA3_FILE = "fixtures/maintenance/needrestart/ksta3-services.txt"
comptime UNKNOWN_FILE = "fixtures/maintenance/needrestart/unknown-line.txt"
comptime NEEDRESTART_FILE = "usr/sbin/needrestart"
comptime NEEDS_RESTARTING_FILE = "usr/bin/needs-restarting"


def _one(flag: String) -> List[String]:
    var out: List[String] = [flag]
    return out^


# A host whose files are those of `paths`, and the two scripted programs.
struct Machine(Movable):
    var root: String
    var needrestart: FakeToolRunner
    var needs_restarting: FakeToolRunner

    def __init__(out self, name: String, paths: List[String]) raises:
        var dir = scratch(name)
        for i in range(len(paths)):
            put_empty(dir, paths[i])
        self.root = dir^
        self.needrestart = FakeToolRunner()
        self.needs_restarting = FakeToolRunner()

    def collect(self) raises -> Section:
        var look = Look(LinuxScope(LinuxScope.SECURITY), List[String]())
        return RebootNeed(self.needrestart.copy(), self.needs_restarting.copy(), HostRoot.at(self.root)).collect(look)

    def failure(self) raises -> String:
        try:
            _ = self.collect()
        except e:
            return String(e)
        raise Error("the collector succeeded, a failure was expected")


# The reboot items of `reasons`, in order.
def _reasons(reasons: List[String]) -> List[DueItem]:
    var out = List[DueItem]()
    for i in range(len(reasons)):
        out.append(reboot_item(reasons[i], ""))
    return out^


# Whether `section` is the one that holds `due` and `unparsed` and nothing else.
def _is(section: Section, var due: List[DueItem], unparsed: UInt32 = 0) raises -> Bool:
    var expected = due_section(due^)
    expected.unparsed = unparsed
    return section_eq(section, expected)


def _calls_are(calls: List[ToolCall], program: String, flag: String, times: Int) -> Bool:
    if len(calls) != times:
        return False
    for i in range(times):
        if not (calls[i] == ToolCall(program, _one(flag), DEADLINE_SECS)):
            return False
    return True


# Proves the collector's name, which a failed look's reason starts with, and that the one over the host's own programs and files
# is built.
#
# Catches a renamed collector.
def test_the_collector_is_named_reboot_and_is_built_over_the_host() raises:
    assert_equal(reboot_need_at_host().name(), "reboot")
    var machine = Machine("reboot-name", List[String]())
    assert_equal(RebootNeed(machine.needrestart.copy(), machine.needs_restarting.copy(), HostRoot.at(machine.root)).name(), "reboot")


# Proves a host with none of the three sources has nothing due and no program is run.
#
# Catches a program run that is not installed.
def test_a_host_with_no_source_has_nothing_due() raises:
    var machine = Machine("reboot-nothing", List[String]())
    assert_true(_is(machine.collect(), List[DueItem]()))
    assert_equal(len(machine.needrestart.calls()), 0)
    assert_equal(len(machine.needs_restarting.calls()), 0)


# Proves the file `/run/reboot-required` makes a reboot due for the reason `reboot-required`.
#
# Catches a file that is not read, or a wrong reason.
def test_the_reboot_required_file_makes_a_reboot_due() raises:
    var machine = Machine("reboot-file", ["run/reboot-required"])
    assert_true(_is(machine.collect(), _reasons(["reboot-required"])))


# Proves `needrestart -b` is run with `-b` alone when installed, and a kernel state of 1 (the running kernel is the expected one)
# is not a reboot.
#
# Catches a current kernel that raises a reboot, and other arguments.
def test_needrestart_with_the_kernel_current_makes_nothing_due() raises:
    var machine = Machine("reboot-ksta1", [NEEDRESTART_FILE])
    machine.needrestart.always(ToolOutput.success(read_text(KSTA1_FILE)))
    assert_true(_is(machine.collect(), List[DueItem]()))
    assert_true(_calls_are(machine.needrestart.calls(), NEEDRESTART, "-b", 1))


# Proves a kernel state of 3 (a newer kernel installed) makes a reboot due for the reason `needrestart`, and the services that
# need a restart, the containers, the sessions and the microcode lines are known and make nothing else due.
#
# Catches a service restart taken for a reboot, and known lines counted as unparsed.
def test_needrestart_with_a_newer_kernel_makes_a_reboot_due() raises:
    var machine = Machine("reboot-ksta3", [NEEDRESTART_FILE])
    machine.needrestart.always(ToolOutput.success(read_text(KSTA3_FILE)))
    assert_true(_is(machine.collect(), _reasons(["needrestart"])))


# Proves the lines of `needrestart -b` that are not known are counted in the section, and the known ones of the same output still
# act.
#
# Catches an unknown line dropped, or one that stops the parse.
def test_needrestart_lines_that_are_not_known_are_counted() raises:
    var machine = Machine("reboot-unknown", [NEEDRESTART_FILE])
    machine.needrestart.always(ToolOutput.success(read_text(UNKNOWN_FILE)))
    assert_true(_is(machine.collect(), _reasons(["needrestart"]), 3))


# Proves a `needrestart` that fails or hangs fails the collector with the step's reason.
#
# Catches a failed needrestart read as no reboot.
def test_a_failing_needrestart_fails_the_collector() raises:
    var machine = Machine("reboot-needrestart-fails", [NEEDRESTART_FILE])
    machine.needrestart.then(ToolOutput.exit(2, "needrestart: no\nmore\n"))
    assert_equal(machine.failure(), "needrestart -b failed with exit code 2: needrestart: no")
    machine.needrestart.then_failure(ToolFailure.timed_out())
    assert_equal(machine.failure(), "needrestart -b did not finish within its deadline")


# Proves `needs-restarting -r` exiting 1 makes a reboot due for the reason `needs-restarting`, and exiting 0 makes nothing due.
#
# Catches the two exits swapped.
def test_needs_restarting_exit_one_makes_a_reboot_due() raises:
    var machine = Machine("reboot-needs-restarting", [NEEDS_RESTARTING_FILE])
    machine.needs_restarting.then(ToolOutput.exit(1, "Core libraries or services have been updated:\n"))
    machine.needs_restarting.then(ToolOutput.success("No core libraries\n"))
    assert_true(_is(machine.collect(), _reasons(["needs-restarting"])))
    assert_true(_is(machine.collect(), List[DueItem]()))
    assert_true(_calls_are(machine.needs_restarting.calls(), NEEDS_RESTARTING, "-r", 2))


# Proves any other exit of `needs-restarting` fails the collector, with the code and the first line of its error.
#
# Catches an exit other than 0 and 1 read as a reboot or as nothing.
def test_needs_restarting_with_another_exit_fails_the_collector() raises:
    var machine = Machine("reboot-needs-restarting-fails", [NEEDS_RESTARTING_FILE])
    machine.needs_restarting.always(ToolOutput.exit(3, "Error: no rpm database\n"))
    assert_equal(machine.failure(), "needs-restarting -r failed with exit code 3: Error: no rpm database")


# Proves the three sources add up in the order file, `needrestart`, `needs-restarting`.
#
# Catches a source skipped after another said so, and a changed order.
def test_every_source_that_says_so_adds_its_reboot_in_order() raises:
    var machine = Machine(
        "reboot-all", ["run/reboot-required", NEEDRESTART_FILE, NEEDS_RESTARTING_FILE]
    )
    machine.needrestart.always(ToolOutput.success(read_text(KSTA3_FILE)))
    machine.needs_restarting.always(ToolOutput.exit(1, ""))
    assert_true(_is(machine.collect(), _reasons(["reboot-required", "needrestart", "needs-restarting"])))


# Proves a kernel state of 2 (the kernel's ABI changed) is a reboot, 0 is not, and a state that is not a number is one unparsed
# line.
#
# Catches the ABI-change state missed, and a word read as a number.
def test_the_kernel_state_decides_the_reboot() raises:
    assert_true(parse_needrestart("NEEDRESTART-KSTA: 2\n").reboot)
    assert_false(parse_needrestart("NEEDRESTART-KSTA: 0\n").reboot)
    assert_equal(parse_needrestart("NEEDRESTART-KSTA: x\n"), NeedrestartListing(False, 1))
    assert_equal(parse_needrestart(read_text(KSTA3_FILE)), NeedrestartListing(True, 0))


# Proves each program is run as the design names it: `/usr/sbin/needrestart -b` and `/usr/bin/needs-restarting -r`, each with a
# deadline of 60 seconds.
#
# Catches a changed program path, argument or deadline.
def test_each_program_runs_with_its_own_arguments_and_the_deadline() raises:
    var machine = Machine("reboot-calls", [NEEDRESTART_FILE, NEEDS_RESTARTING_FILE])
    machine.needrestart.always(ToolOutput.success(""))
    machine.needs_restarting.always(ToolOutput.success(""))
    _ = machine.collect()
    assert_true(_calls_are(machine.needrestart.calls(), "/usr/sbin/needrestart", "-b", 1))
    assert_true(_calls_are(machine.needs_restarting.calls(), "/usr/bin/needs-restarting", "-r", 1))
    assert_equal(DEADLINE_SECS, UInt64(60))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
