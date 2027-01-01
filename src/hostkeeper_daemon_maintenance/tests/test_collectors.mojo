# =============================================================================
# test_collectors.mojo -- the collectors of a Linux maintenance look: the package manager chosen by the programs a host root holds,
# the Linux set of the host, the reboot need and that manager, the empty set, and the closed types that carry them.
# =============================================================================
#
# The port of the three Linux tests of crates/hostkeeper-daemon/src/maintenance_collectors_tests.rs
# (the_package_manager_is_the_first_program_the_host_has, a_linux_host_lists_the_host_the_reboot_and_the_package_manager and the
# empty set of a host with no collectors), and of the Mac half of `the_platforms_list_their_collectors` (a Mac lists `macos`, `boot`,
# `mac`, `xcode`, `update-account`, `mdm`); the rows of `collectors_at_host` (Linux and OpenRC name `host` and `reboot`, a Mac names
# its six) are test_collectors_at_host.mojo's.
#
# Deviations from the Rust: the set is a `CollectorSet` over closed types, not a `Vec<Box<dyn Collector>>`, so the tests below read it through `count`, `name_at` and `collect_at`; no test runs a program of the host (the production constructors are
# asserted by name only).
#
# Tests:
#   test_the_package_manager_is_the_first_program_the_host_has  -- apt-get before dnf before apk, none when the host has none of
#       them. Catches a dnf chosen on a host that has apt-get, a manager chosen by name instead of by its program being a file.
#   test_a_linux_host_lists_the_host_the_reboot_and_the_package_manager  -- host, reboot, apt (three), and host, reboot (two) with
#       no package manager. Catches a missing reboot collector, a changed order, a phantom package collector.
#   test_a_host_with_no_collectors_is_the_empty_set  -- no collector, no name, and a collection of index 0 raises `no collector
#       0`. Catches an empty set that answers.
#   test_linux_with_collects_each_collector_through_collect_at  -- over a fake tool and a scratch host: collector 0 gives the
#       host facts, 1 nothing due, 2 the apt updates due, with the programs run in order. Catches an index that reaches another
#       collector, a tool not shared by the three.
#   test_a_collector_past_the_end_raises_naming_its_index  -- `collect_at` past the end raises `no collector <i>` and `name_at`
#       gives an empty name. Catches an index out of range read as the last collector.
#   test_a_package_collector_with_no_manager_raises  -- the NONE choice is named empty and raises `no package manager`. Catches
#       a missing package manager reported as an empty look instead of a failed one.
#   test_host_collectors_forward_the_set_they_hold  -- the Linux set's count and names, and a collection past the end, through
#       `HostCollectors`; with none, the empty set. Catches a wrapper that drops its set.
#   test_a_mac_lists_its_six_collectors_and_collects_each_by_index  -- over fakes and a scratch Mac: the six names in order, each
#       collected by its index to its own section, and an index past the end raising `no collector 6`. Catches an index that reaches
#       another collector, a changed order, and a collector missing from the set.
#   test_the_production_constructors_name_their_collectors  -- `package_manager_at_host` over a scratch root, `linux_under`, and the
#       platform kinds 0, 1 and 2. Catches a changed kind number (D's test asserts equality with its PlatformKind).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect import Collector, CollectorSet, Look
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.collectors import (
    HOST_LINUX,
    HOST_MACOS,
    HOST_OPENRC,
    HostCollectors,
    LinuxCollectors,
    NoCollectors,
    PackageCollector,
    linux_under,
    linux_with,
    package_manager,
    package_manager_at_host,
)
from hostkeeper_daemon_maintenance.collect_listing import SleepWaiter
from hostkeeper_daemon_maintenance.collectors_mac import MacCollectors
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.testing_mac import FixedBoot, FixedName, FixedSpace
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.host import UNAME
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import APK
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.look_dnf import DNF
from hostkeeper_daemon_maintenance.testing_look import host_eq, mkdir, put, put_empty, scratch
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, success
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolCall

comptime WAIT_SECS: UInt64 = 300


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


# A host root holding each of `programs` as a file.
def _root_with(name: String, programs: List[String]) raises -> String:
    var dir = scratch(name)
    for i in range(len(programs)):
        put_empty(dir, programs[i])
    return dir^


def _package_name(dir: String) -> String:
    return package_manager(KeyedToolRunner(), BoundedWaits(WAIT_SECS).lock.copy(), HostRoot.at(dir)).name()


def _failure[S: CollectorSet](set: S, i: Int) raises -> String:
    try:
        _ = set.collect_at(i, _look())
    except e:
        return String(e)
    raise Error("the collection succeeded, a failure was expected")


def _collector_failure[C: Collector](collector: C) raises -> String:
    try:
        _ = collector.collect(_look())
    except e:
        return String(e)
    raise Error("the collection succeeded, a failure was expected")


def _update_args() -> List[String]:
    var out: List[String] = ["update", "-qq"]
    return out^


def _simulate_args() -> List[String]:
    var out: List[String] = ["--simulate", "-qq", "dist-upgrade"]
    return out^


def _uname_args() -> List[String]:
    var out: List[String] = ["-r"]
    return out^


# A Debian host: os-release, boot id, kernel counters, an installed kernel, and apt-get as a file; the files of the host are those
# of `dir`.
def _debian(name: String) raises -> String:
    var dir = scratch(name)
    put(dir, "etc/os-release", 'ID=debian\nVERSION_ID="12"\n')
    put(dir, "proc/sys/kernel/random/boot_id", "5f1d6a0e-33c4-4b9e-8d2a-0c7b9e1f4a21\n")
    put(dir, "proc/stat", "btime 1760000000\n")
    mkdir(dir, "lib/modules/6.1.0-25-amd64/kernel")
    put_empty(dir, APT_GET)
    return dir^


# Proves each package manager is chosen by its program being a file, `apt-get` before `dnf` before `apk`, and a host with none has
# no package collector.
#
# Catches a dnf chosen on a host that has apt-get, and a manager chosen by anything but its program being a file.
def test_the_package_manager_is_the_first_program_the_host_has() raises:
    var all: List[String] = [APT_GET, DNF, APK]
    var dnf_apk: List[String] = [DNF, APK]
    var apk_only: List[String] = [APK]
    assert_equal(_package_name(_root_with("collectors-all", all)), "apt")
    assert_equal(_package_name(_root_with("collectors-dnf", dnf_apk)), "dnf")
    assert_equal(_package_name(_root_with("collectors-apk", apk_only)), "apk")
    var none = package_manager(
        KeyedToolRunner(), BoundedWaits(WAIT_SECS).lock.copy(), HostRoot.at(_root_with("collectors-none", List[String]()))
    )
    assert_true(none.is_none())
    assert_equal(none.name(), "")


# Proves a Linux host lists the host's facts, the reboot need, and then its package manager, and one with no package manager lists
# the first two alone.
#
# Catches a missing reboot collector, a changed order, and a package collector that exists on a host with no manager.
def test_a_linux_host_lists_the_host_the_reboot_and_the_package_manager() raises:
    var apt: List[String] = [APT_GET]
    var root = HostRoot.at(_root_with("collectors-linux", apt))
    var set = linux_with(KeyedToolRunner(), RecordedWaits(), root, root, WAIT_SECS)
    assert_equal(set.count(), 3)
    assert_equal(set.name_at(0), "host")
    assert_equal(set.name_at(1), "reboot")
    assert_equal(set.name_at(2), "apt")
    var bare = HostRoot.at(_root_with("collectors-bare", List[String]()))
    var small = linux_with(KeyedToolRunner(), RecordedWaits(), bare, bare, WAIT_SECS)
    assert_equal(small.count(), 2)
    assert_equal(small.name_at(0), "host")
    assert_equal(small.name_at(1), "reboot")
    assert_equal(small.name_at(2), "")


# Proves a host with no collectors is the empty set: nothing to name, and a collection of any index fails.
#
# Catches an empty set that answers.
def test_a_host_with_no_collectors_is_the_empty_set() raises:
    var none = NoCollectors()
    assert_equal(none.count(), 0)
    assert_equal(none.name_at(0), "")
    assert_equal(_failure(none, 0), "no collector 0")


# Proves the Linux set over a fake tool collects through `collect_at`: the host's facts, nothing due from the reboot need, and the
# updates the package manager lists, each by its index and over the one tool, in the order of the calls.
#
# Catches an index that reaches another collector, and a tool that the three collectors do not share.
def test_linux_with_collects_each_collector_through_collect_at() raises:
    var root = HostRoot.at(_debian("collectors-with"))
    var fake = KeyedToolRunner()
    fake.always(UNAME, _uname_args(), success("6.1.0-25-amd64\n"))
    fake.always(APT_GET, _update_args(), success(""))
    fake.always(
        APT_GET,
        _simulate_args(),
        success("Inst openssl [3.0.11-1~deb12u2] (3.0.14-1~deb12u1 Debian-Security:12/stable-security [amd64])\n"),
    )
    var set = linux_with(fake.copy(), RecordedWaits(), root, root, WAIT_SECS)
    var facts = set.collect_at(0, _look())
    assert_equal(facts.host.os_name, "debian")
    assert_equal(facts.host.os_version, "12")
    assert_equal(facts.host.running_kernel, "6.1.0-25-amd64")
    assert_equal(len(facts.due), 0)
    assert_equal(len(set.collect_at(1, _look()).due), 0)
    var updates = set.collect_at(2, _look())
    assert_equal(len(updates.due), 1)
    assert_equal(updates.due[0].label, "openssl")
    assert_true(updates.due[0].security)
    assert_true(host_eq(updates.host, new_host()))
    var expected = List[ToolCall]()
    expected.append(ToolCall("/bin/uname", _uname_args(), 60))
    expected.append(ToolCall("/usr/bin/apt-get", _update_args(), 600))
    expected.append(ToolCall("/usr/bin/apt-get", _simulate_args(), 300))
    assert_true(fake.calls() == expected, "the calls of the three collectors")


# Proves a collection past the end of a set raises `no collector <i>`, and a name past the end is empty.
#
# Catches an index out of range read as the last collector.
def test_a_collector_past_the_end_raises_naming_its_index() raises:
    var apt: List[String] = [APT_GET]
    var root = HostRoot.at(_root_with("collectors-past-end", apt))
    var set = linux_with(KeyedToolRunner(), RecordedWaits(), root, root, WAIT_SECS)
    assert_equal(_failure(set, 3), "no collector 3")
    assert_equal(_failure(set, 7), "no collector 7")
    assert_equal(set.name_at(3), "")


# Proves the choice of no package manager is named empty and fails its collection, `no package manager`.
#
# Catches a missing package manager reported as an empty look instead of a failed one.
def test_a_package_collector_with_no_manager_raises() raises:
    var none = package_manager(
        KeyedToolRunner(), BoundedWaits(WAIT_SECS).lock.copy(), HostRoot.at(_root_with("collectors-no-manager", List[String]()))
    )
    assert_equal(none.name(), "")
    assert_equal(_collector_failure(none), "no package manager")


# Proves `HostCollectors` forwards the Linux set it holds (its count, its names, the failure past its end), and holds the empty set
# when it has none.
#
# Catches a wrapper that drops its set, or answers for a set it does not hold.
def test_host_collectors_forward_the_set_they_hold() raises:
    var apt: List[String] = [APT_GET]
    var root = HostRoot.at(_root_with("collectors-host", apt))
    var held = HostCollectors(Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]](linux_under(root, WAIT_SECS)))
    assert_equal(held.count(), 3)
    assert_equal(held.name_at(0), "host")
    assert_equal(held.name_at(1), "reboot")
    assert_equal(held.name_at(2), "apt")
    assert_equal(_failure(held, 3), "no collector 3")
    var empty = HostCollectors(Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]]())
    assert_equal(empty.count(), 0)
    assert_equal(empty.name_at(0), "")
    assert_equal(_failure(empty, 0), "no collector 0")


# Proves a Mac's set lists `macos`, `boot`, `mac`, `xcode`, `update-account`, `mdm` in that order, collects each by its index to its
# own section, and fails an index past the end with `no collector 6`: over a Mac whose programs answer nothing, the first and third
# fail naming their step, the boot reads its id, the Xcodes and the device-management files find none and the update account has
# no file. Catches an index that reaches another collector, a changed order, and a collector missing from the set.
def test_a_mac_lists_its_six_collectors_and_collects_each_by_index() raises:
    var dir = scratch("collectors-mac")
    var set = MacCollectors[KeyedToolRunner, FixedBoot, HostPlists, FixedName, FixedSpace](
        KeyedToolRunner(),
        FixedBoot.uuid("6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64\n"),
        HostPlists(HostRoot.at(dir)),
        FixedName(Optional[String]()),
        FixedSpace(1),
        HostRoot.at(dir),
    )
    assert_equal(set.count(), 6)
    var names = [String("macos"), String("boot"), String("mac"), String("xcode"), String("update-account"), String("mdm")]
    for i in range(6):
        assert_equal(set.name_at(i), names[i])
    assert_equal(set.name_at(6), "")
    assert_equal(_failure(set, 0), "sw_vers could not be run: the fake has no answer")
    assert_equal(set.collect_at(1, _look()).host.boot_id, "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64")
    assert_equal(_failure(set, 2), "fdesetup status could not be run: the fake has no answer")
    assert_equal(len(set.collect_at(3, _look()).xcodes), 0)
    var account = set.collect_at(4, _look())
    assert_true(account.mac.value().update_account.value().present == False)
    assert_equal(len(set.collect_at(5, _look()).mac.value().mdm_conflicts), 0)
    assert_equal(_failure(set, 6), "no collector 6")


# Proves the production constructors build the collectors they name over a scratch root (nothing is run), and the platform kinds
# are the numbers D's `PlatformKind` has.
#
# Catches a changed kind number, and a production package manager chosen by another program than the root's.
def test_the_production_constructors_name_their_collectors() raises:
    var apt: List[String] = [APT_GET]
    var root = HostRoot.at(_root_with("collectors-production", apt))
    assert_equal(package_manager_at_host(root, WAIT_SECS).name(), "apt")
    var set = linux_under(root, WAIT_SECS)
    assert_equal(set.count(), 3)
    assert_equal(set.name_at(2), "apt")
    assert_equal(HOST_LINUX, 0)
    assert_equal(HOST_OPENRC, 1)
    assert_equal(HOST_MACOS, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
