# =============================================================================
# test_host.mojo -- the collector `host` of the maintenance look: what a Linux host runs (its os-release, the running kernel, the
# newest kernel installed), when it booted, and the reboot a newer installed kernel makes due.
# =============================================================================
#
# The port of the collector tests of crates/hostkeeper-daemon/src/maintenance_host_tests.rs (ten tests; the two parser tests are
# test_host_parse.mojo), over a scratch directory standing for the host's files and a scripted `uname`. Files read, staged by the
# BUCK `test_data` of this file: `fixtures/maintenance/host/os-release-ubuntu.txt` and `proc-stat.txt` from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the scripted `uname` is a `KeyedToolRunner` answering the program `/bin/uname` with `-r` (the Rust
# `FakeLaunchctl` holds the program), so one test also asserts the program, the arguments and the deadline of the call; the
# unreadable-file test builds each broken host from scratch instead of removing a file; one test is new (equal versions).
#
# Tests:
#   test_the_collector_is_named_host_and_is_built_over_the_host  -- the name, and the production constructor builds. Catches a
#       renamed collector (a failed look's reason starts with the name).
#   test_an_up_to_date_host_reports_its_facts_and_nothing_due  -- os-release ID and VERSION_ID, running and newest kernel (the
#       greatest, compared as numbers), the boot id and the boot time, nothing due. Catches a kernel chosen by byte order
#       (6.8.0-9 over 6.8.0-45), a wrong os-release key, a due item for a current kernel.
#   test_the_report_carries_the_boot_id  -- the boot id without its line end. Catches a boot id with a newline.
#   test_reboot_is_due_for_a_newer_installed_kernel_with_nothing_to_install  -- a newer kernel directory is the newest and one
#       reboot item `kernel` from the running kernel is due, of kind reboot with needs_reboot. Catches a missing reboot for a
#       kernel installed and not booted.
#   test_a_leftover_modules_directory_is_not_an_installed_kernel  -- a modules directory without `kernel` and a plain file are no
#       kernels. Catches a removed kernel's leftover directory counted as installed (a reboot that never ends).
#   test_with_no_installed_kernel_the_newest_is_the_running_one  -- an empty modules directory (a container). Catches an empty
#       newest kernel or a reboot due on a host that has no kernel files.
#   test_a_missing_stat_file_is_a_boot_time_of_zero_and_long_texts_are_cut  -- no /proc/stat is boot time 0; the os name is cut
#       to 32 bytes and the kernel texts to 64. Catches a missing stat file failing the look, and a report text over its bound.
#   test_a_hung_uname_fails_the_collector_naming_its_deadline  -- a uname that timed out fails with the step and its deadline.
#       Catches a hung uname taken for a kernel.
#   test_a_failing_or_silent_uname_fails_the_collector  -- exit code and first error line; empty output is `uname -r printed
#       nothing`. Catches an empty running kernel reported.
#   test_a_file_that_cannot_be_read_fails_the_collector_naming_it  -- each of os-release, /lib/modules, the boot id and a
#       /proc/stat that is a directory fails the collector naming the file. Catches a file silently skipped.
#   test_uname_is_run_with_r_and_a_sixty_second_deadline  -- the one call is `/bin/uname -r` with 60 seconds. Catches a changed
#       program, argument or deadline.
#   test_equal_versions_keep_the_later_directory  -- two kernel directories that compare equal give the later one in byte
#       order. Catches a tie that keeps the first, which the Rust `max_by` does not.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect import Look, Section, reboot_item
from hostkeeper_daemon_maintenance.collect_proto import new_section_host
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.host import HostFacts, UNAME, UNAME_DEADLINE_SECS, host_facts_at_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.testing_look import describe_host, dues_eq, mkdir, put, scratch, section_eq
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput
from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind
from hostkeeper_steps._sys import read_text

comptime UBUNTU_FILE = "fixtures/maintenance/host/os-release-ubuntu.txt"
comptime STAT_FILE = "fixtures/maintenance/host/proc-stat.txt"
comptime BOOT_ID_VALUE = "5f1d6a0e-33c4-4b9e-8d2a-0c7b9e1f4a21"

# What is missing or odd in a host built by `_host_with`.
comptime STAT_THERE = 0
comptime STAT_MISSING = 1
comptime STAT_A_DIRECTORY = 2


def _uname_args() -> List[String]:
    var out: List[String] = ["-r"]
    return out^


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


# A host with Ubuntu's os-release, the boot id, the kernel counters and, under /lib/modules, one kernel for each of `kernels`;
# each of the four parts can be left out (`os_release`, `modules`, `boot_id`) or changed (`stat`).
def _host_with(
    name: String,
    kernels: List[String],
    os_release: Bool = True,
    modules: Bool = True,
    boot_id: Bool = True,
    stat: Int = STAT_THERE,
) raises -> String:
    var dir = scratch(name)
    if os_release:
        put(dir, "etc/os-release", read_text(UBUNTU_FILE))
    if boot_id:
        put(dir, "proc/sys/kernel/random/boot_id", String(BOOT_ID_VALUE) + "\n")
    if stat == STAT_THERE:
        put(dir, "proc/stat", read_text(STAT_FILE))
    elif stat == STAT_A_DIRECTORY:
        mkdir(dir, "proc/stat")
    if modules:
        mkdir(dir, "lib/modules")
    for i in range(len(kernels)):
        mkdir(dir, "lib/modules/" + kernels[i] + "/kernel")
    return dir^


def _host(name: String, kernels: List[String]) raises -> String:
    return _host_with(name, kernels)


def _uname(var answer: ToolOutput) -> KeyedToolRunner:
    var fake = KeyedToolRunner()
    fake.always(UNAME, _uname_args(), answer^)
    return fake^


def _running(release: String) -> KeyedToolRunner:
    return _uname(success(release + "\n"))


def _collect(dir: String, fake: KeyedToolRunner) raises -> Section:
    return HostFacts(fake.copy(), HostRoot.at(dir)).collect(_look())


def _failure(dir: String, fake: KeyedToolRunner) raises -> String:
    try:
        _ = _collect(dir, fake)
    except e:
        return String(e)
    raise Error("the collector succeeded, a failure was expected")


def _one_reboot(from_: String) -> List[DueItem]:
    var due = List[DueItem]()
    due.append(reboot_item("kernel", from_))
    return due^


# Proves the collector's name, which a failed look's reason starts with, and that the one over the host's own programs and files
# is built.
#
# Catches a renamed collector.
def test_the_collector_is_named_host_and_is_built_over_the_host() raises:
    assert_equal(host_facts_at_host().name(), "host")
    var facts = HostFacts(KeyedToolRunner(), HostRoot.at("/nowhere"))
    assert_equal(facts.name(), "host")


# Proves the facts of an up-to-date host: the `ID` and `VERSION_ID` of os-release, the running kernel, the newest installed (the
# greatest, compared as numbers) and the boot time, with nothing due while the running kernel is the newest.
#
# Catches a newest kernel chosen by byte order, a wrong os-release key, or a due item for a current kernel.
def test_an_up_to_date_host_reports_its_facts_and_nothing_due() raises:
    var kernels: List[String] = ["6.8.0-9-generic", "6.8.0-45-generic", "6.8.0-4-generic"]
    var dir = _host("host-up-to-date", kernels)
    var section = _collect(dir, _running("6.8.0-45-generic"))
    var expected = Section.empty()
    expected.host = new_section_host("ubuntu", "24.04", "6.8.0-45-generic", "6.8.0-45-generic", BOOT_ID_VALUE, 1_760_000_000)
    assert_true(section_eq(section, expected), describe_host(section.host))


# Proves the report carries the boot id the kernel gives, without its line end.
#
# Catches a boot id with its newline.
def test_the_report_carries_the_boot_id() raises:
    var kernels: List[String] = ["6.8.0-45-generic"]
    var section = _collect(_host("host-boot-id", kernels), _running("6.8.0-45-generic"))
    assert_equal(section.host.boot_id, "5f1d6a0e-33c4-4b9e-8d2a-0c7b9e1f4a21")


# Proves a reboot is due for a newer installed kernel with nothing to install: a kernel under /lib/modules greater than the
# running one is the newest, and the reboot is due for the reason `kernel`, from the running kernel.
#
# Catches a kernel installed and not booted that raises no reboot, or one of another kind.
def test_reboot_is_due_for_a_newer_installed_kernel_with_nothing_to_install() raises:
    var kernels: List[String] = ["6.8.0-45-generic", "6.8.0-100-generic"]
    var section = _collect(_host("host-newer-kernel", kernels), _running("6.8.0-45-generic"))
    assert_equal(section.host.newest_kernel, "6.8.0-100-generic")
    assert_true(dues_eq(section.due, _one_reboot("6.8.0-45-generic")))
    assert_equal(len(section.due), 1)
    assert_equal(section.due[0].kind.number(), MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    assert_true(section.due[0].needs_reboot)


# Proves a directory of /lib/modules without a `kernel` directory (the leftover of a removed kernel) is not an installed kernel,
# and a file there is not one either.
#
# Catches a leftover directory counted as an installed kernel, which would raise a reboot that no boot clears.
def test_a_leftover_modules_directory_is_not_an_installed_kernel() raises:
    var kernels: List[String] = ["6.8.0-45-generic"]
    var dir = _host("host-leftover", kernels)
    mkdir(dir, "lib/modules/6.8.0-100-generic")
    put(dir, "lib/modules/6.9.0-1-generic", "a file")
    var section = _collect(dir, _running("6.8.0-45-generic"))
    assert_equal(section.host.newest_kernel, "6.8.0-45-generic")
    assert_equal(len(section.due), 0)


# Proves that with no installed kernel at all (a container) the newest is the running kernel and nothing is due.
#
# Catches an empty newest kernel or a reboot on a host with no kernel files.
def test_with_no_installed_kernel_the_newest_is_the_running_one() raises:
    var section = _collect(_host("host-no-kernel", List[String]()), _running("6.8.0-45-generic"))
    assert_equal(section.host.newest_kernel, "6.8.0-45-generic")
    assert_equal(len(section.due), 0)


# Proves a missing /proc/stat is a boot time of 0, not a failure, and that a host text is cut to its bound.
#
# Catches a missing stat file that fails the look, and a text longer than its report bound.
def test_a_missing_stat_file_is_a_boot_time_of_zero_and_long_texts_are_cut() raises:
    var dir = _host_with("host-no-stat", List[String](), stat=STAT_MISSING)
    put(dir, "etc/os-release", "ID=" + _repeat("a", 40) + "\nVERSION_ID=1\n")
    var long = "6.8.0-" + _repeat("9", 80)
    var cut = "6.8.0-" + _repeat("9", 58)
    var section = _collect(dir, _running(long))
    assert_equal(section.host.boot_unix, UInt64(0))
    assert_equal(section.host.os_name, _repeat("a", 32))
    assert_equal(section.host.running_kernel, cut)
    assert_equal(section.host.newest_kernel, cut)


# Proves a hung `uname` is killed at its deadline and the collector fails, naming the deadline.
#
# Catches a timed-out uname read as an empty or stale kernel.
def test_a_hung_uname_fails_the_collector_naming_its_deadline() raises:
    var dir = _host("host-hung-uname", List[String]())
    var fake = KeyedToolRunner()
    fake.always_failure(UNAME, _uname_args(), ToolFailure.timed_out())
    assert_equal(_failure(dir, fake), "uname -r did not finish within its deadline")


# Proves a `uname` that fails gives its exit code and the first line of its error, and one that prints nothing is a failure too.
#
# Catches a failing uname whose output is used, and an empty running kernel reported.
def test_a_failing_or_silent_uname_fails_the_collector() raises:
    var dir = _host("host-bad-uname", List[String]())
    assert_equal(
        _failure(dir, _uname(exited(1, "", "uname: broken\nmore\n"))),
        "uname -r failed with exit code 1: uname: broken",
    )
    assert_equal(_failure(dir, _uname(success("\n"))), "uname -r printed nothing")


# Proves each file the collector must read fails it, naming the file, when it cannot be read: a missing os-release, a missing
# /lib/modules, a missing boot id, a /proc/stat that is there and cannot be read.
#
# Catches a file that cannot be read skipped silently, and a failure that does not name the file.
def test_a_file_that_cannot_be_read_fails_the_collector_naming_it() raises:
    var none = List[String]()
    var a = _failure(_host_with("host-no-os-release", none, os_release=False), _running("6.8.0-45-generic"))
    assert_true(a.startswith("/etc/os-release could not be read: "), a)
    var b = _failure(_host_with("host-no-modules", none, modules=False), _running("6.8.0-45-generic"))
    assert_true(b.startswith("/lib/modules could not be read: "), b)
    var c = _failure(_host_with("host-no-boot-id", none, boot_id=False), _running("6.8.0-45-generic"))
    assert_true(c.startswith("/proc/sys/kernel/random/boot_id could not be read: "), c)
    var d = _failure(_host_with("host-stat-dir", none, stat=STAT_A_DIRECTORY), _running("6.8.0-45-generic"))
    assert_true(d.startswith("/proc/stat could not be read: "), d)


# Proves the one call of the collector is `/bin/uname -r` with a deadline of 60 seconds.
#
# Catches a changed program, argument or deadline.
def test_uname_is_run_with_r_and_a_sixty_second_deadline() raises:
    var fake = _running("6.8.0-45-generic")
    _ = _collect(_host("host-uname-call", List[String]()), fake)
    var expected = List[ToolCall]()
    expected.append(ToolCall("/bin/uname", _uname_args(), 60))
    assert_true(fake.calls() == expected, "the calls of uname")
    assert_equal(String(UNAME), "/bin/uname")
    assert_equal(UNAME_DEADLINE_SECS, UInt64(60))


# Proves two installed kernels whose versions compare equal (a leading zero) give the later directory in byte order as the newest,
# as `Iterator::max_by` keeps the last of equal ones, and a reboot is due from the running kernel.
#
# Catches a tie that keeps the first directory.
def test_equal_versions_keep_the_later_directory() raises:
    var kernels: List[String] = ["6.8.0-45-generic", "6.8.0-045-generic"]
    var section = _collect(_host("host-equal-versions", kernels), _running("6.8.0-1-generic"))
    assert_equal(section.host.newest_kernel, "6.8.0-45-generic")
    assert_true(dues_eq(section.due, _one_reboot("6.8.0-1-generic")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
