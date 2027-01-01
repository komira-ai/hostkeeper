# =============================================================================
# test_host_health_boot.mojo -- the boot the keeper runs in: read from a scratch root, the boot before and whether it ended
# cleanly, the capacity a keeper sends, and the keeper of a host.
# =============================================================================
#
# The port of four tests of crates/hostkeeper-daemon/tests/host_health.rs: a_linux_boot_is_read_from_its_root,
# the_boot_before_is_unclean_only_after_an_unclean_end, the_capacity_is_sent_in_every_heartbeat and
# the_keeper_gives_the_boot_id_and_boot_time_it_started_with. The other tests of the file are in test_host_health.mojo and
# test_host_health_file.mojo.
#
# Also here, from step H29: a_macs_boot_time_is_read_through_sysctl, of the same Rust file.
#
# Not ported: a_boot_with_no_id_is_followed_by_its_start_time
# (it runs the kernel log's reader and the hardware workers, `kernel_sources` and `hardware_sources`; the keeper's `boot_unix` it
# reads the boot's name from is held by `the_keeper_gives_the_boot_id_and_boot_time_it_started_with`).
#
# New in the Mojo port: a_boot_id_is_cut_to_its_bound, a_hosts_keeper_reads_its_boot_capacity_and_filesystems_under_its_root and
# a_macs_keeper_reads_no_capacity, which hold `BootFacts.read()` to the bound of the boot id and `at_host` to the files of a scratch
# root and the probe of each platform (the OpenRC one over a run directory of the scratch root; the systemd one is built and not
# asked, as it would run the host's `systemctl`).
#
# Changes from the Rust: the clock is `hostkeeper_steps.fakes.FakeClock` (its boot id is set by `reboot`, and an empty one cannot
# be read, as the Rust `lose_boot_id`); the `FakeLaunchctl` of `BootFacts.read()` is the `ScriptedRunner`, whose argv carries the program.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import Baseline, BaselineDisk, BaselineNic, MemoryDevice
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import FakeClock, Notes

from hostkeeper_observe.error import RunError

from hostkeeper_daemon_health.boot_time import TOOL_DEADLINE_MS, boottime_argv
from hostkeeper_daemon_health.capacity import MEMINFO
from hostkeeper_daemon_health.filesystems import MOUNTINFO
from hostkeeper_daemon_health.hardware_source import MACHINE_ID, PROC_STAT
from hostkeeper_daemon_health.health_bounds import MAX_BOOT_ID
from hostkeeper_daemon_health.health_state import HEALTH_FILE, Marker
from hostkeeper_daemon_health.host_health import BootFacts, UncleanBoot, at_host
from hostkeeper_daemon_health.link_seam import HostHealthSource
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.shutdown_probe import GoingDown
from hostkeeper_daemon_health.testing_core import (
    NotesLog,
    boot,
    on_file,
    put_text,
    repeat,
    start,
    within_bounds,
    yes,
)
from hostkeeper_daemon_health.testing_mac import exited, printed
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import ScriptedRunner


# Proves the boot of a Linux or OpenRC host is read from its root: the boot id of the clock, `btime` of `/proc/stat` and
# `/etc/machine-id`; with neither file, 0 and no machine id. Catches the boot time or machine id read from the wrong file, or a
# missing one failing the start.
def test_a_linux_boot_is_read_from_its_root() raises:
    var root = Scratch.new("health-root")
    put_text(root.join(PROC_STAT), "cpu 1 2\nbtime 1795000000\n")
    put_text(root.join(MACHINE_ID), "0123abcd\n")
    var clock = FakeClock()
    clock.reboot("boot-1")
    var kinds = List[PlatformKind]()
    kinds.append(PlatformKind.LINUX)
    kinds.append(PlatformKind.OPENRC)
    for i in range(len(kinds)):
        var facts = BootFacts.read(kinds[i], root.path, clock, ScriptedRunner())
        assert_equal(facts.boot_id.value(), "boot-1")
        assert_equal(facts.boot_unix, UInt64(1795000000))
        assert_equal(facts.machine_id, "0123abcd")
    var empty = Scratch.new("health-root-empty")
    clock.reboot("")
    var unread = BootFacts.read(PlatformKind.LINUX, empty.path, clock, ScriptedRunner())
    assert_false(Bool(unread.boot_id))
    assert_equal(unread.boot_unix, UInt64(0))
    assert_equal(unread.machine_id, "")
    _ = root^
    _ = empty^


# Proves a Mac's boot time is the `sec` `sysctl -n kern.boottime` prints when it exits 0, and 0 when it exits otherwise or does not
# run; a Mac has no machine id and reads none of the Linux files whatever the root holds. Catches a failed `sysctl`'s output read as
# the boot time, or a Mac's boot read from the Linux files.
def test_a_macs_boot_time_is_read_through_sysctl() raises:
    var root = Scratch.new("health-mac")
    put_text(root.join(PROC_STAT), "btime 1795000000\n")
    put_text(root.join(MACHINE_ID), "0123abcd\n")
    var clock = FakeClock()
    clock.reboot("boot-1")
    var sysctl = ScriptedRunner()
    sysctl.then(boottime_argv(), printed("{ sec = 1795176765, usec = 482911 }"))
    sysctl.then(boottime_argv(), exited(1, "{ sec = 5, usec = 0 }"))
    sysctl.then_error(boottime_argv(), RunError.timed_out("/usr/sbin/sysctl"))
    var facts = BootFacts.read(PlatformKind.MACOS, root.path, clock, sysctl)
    assert_equal(facts.boot_id.value(), "boot-1")
    assert_equal(facts.boot_unix, UInt64(1795176765))
    assert_equal(facts.machine_id, "")
    assert_equal(BootFacts.read(PlatformKind.MACOS, root.path, clock, sysctl).boot_unix, UInt64(0))
    assert_equal(BootFacts.read(PlatformKind.MACOS, root.path, clock, sysctl).boot_unix, UInt64(0))
    var calls = sysctl.calls()
    assert_equal(len(calls), 3)
    assert_equal(calls[0].deadline_ms, TOOL_DEADLINE_MS)
    _ = root^


# Proves a boot id past its bound is cut to it, at a character boundary. Catches a boot id the coordinator would refuse the whole
# health for.
def test_a_boot_id_is_cut_to_its_bound() raises:
    var root = Scratch.new("health-root-long")
    var clock = FakeClock()
    clock.reboot(repeat("b", MAX_BOOT_ID + 6))
    var facts = BootFacts.read(PlatformKind.LINUX, root.path, clock, ScriptedRunner())
    assert_equal(facts.boot_id.value(), repeat("b", MAX_BOOT_ID))
    _ = root^


def _unclean(keeper_boot: Optional[UncleanBoot], id: String, unix: UInt64) raises:
    assert_true(Bool(keeper_boot))
    assert_true(keeper_boot.value() == UncleanBoot(id, unix))


# Proves the boot before is unclean in a boot whose first start found the file last written in another boot with no clean-shutdown
# marker, and still at a second start in that boot (kept in the file); not at the first start on a host, not after an orderly stop,
# not when the boot id cannot be read, and not over a file moved aside; the keeper says the boot it runs in.
def test_the_boot_before_is_unclean_only_after_an_unclean_end() raises:
    var dir = Scratch.new("health-before")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    assert_false(Bool(keeper.unclean_previous_boot()))
    assert_equal(keeper.boot_id().value(), "boot-1")
    assert_equal(keeper.boot_unix(), UInt64(1795000000))
    var second = start(dir.path, boot("boot-2"), yes(), Notes())
    _unclean(second.unclean_previous_boot(), "boot-1", 1795000000)
    var third = start(dir.path, boot("boot-2"), yes(), Notes())
    _unclean(third.unclean_previous_boot(), "boot-1", 1795000000)
    var file = on_file(dir.path)
    assert_equal(file.previous_boot_id, "boot-1")
    assert_equal(file.previous_boot_unix, UInt64(1795000000))
    _ = third.stopping()
    var fourth = start(dir.path, boot("boot-3"), yes(), Notes())
    assert_false(Bool(fourth.unclean_previous_boot()))
    var unknown = boot("x")
    unknown.boot_id = Optional[String]()
    var fifth = start(dir.path, unknown^, yes(), Notes())
    assert_false(Bool(fifth.unclean_previous_boot()))
    assert_false(Bool(fifth.boot_id()))
    put_text(dir.join(HEALTH_FILE), "{")
    var sixth = start(dir.path, boot("boot-4"), yes(), Notes())
    assert_false(Bool(sixth.unclean_previous_boot()))
    _ = dir^


# Proves the capacity set on the keeper is sent in every heartbeat's `baseline`, within the health's bounds, and a capacity of none
# sends none.
def test_the_capacity_is_sent_in_every_heartbeat() raises:
    var dir = Scratch.new("health-capacity")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var capacity = Baseline(
        33554432, List[MemoryDevice](), 12, 12, String(), List[BaselineDisk](), List[BaselineNic]()
    )
    keeper.set_capacity(Optional[Baseline](capacity^))
    var health = keeper.health()
    assert_true(Bool(health.baseline))
    assert_equal(health.baseline.value().mem_total_kib, UInt64(33554432))
    assert_equal(health.baseline.value().cpus_present, UInt32(12))
    assert_equal(health.baseline.value().cpus_online, UInt32(12))
    within_bounds(health)
    keeper.set_capacity(Optional[Baseline]())
    assert_false(Bool(keeper.health().baseline))
    _ = dir^


# Proves the keeper gives the boot id and the boot time it was opened with, and no boot id when the start could not read one.
def test_the_keeper_gives_the_boot_id_and_boot_time_it_started_with() raises:
    var dir = Scratch.new("health-boot-facts")
    var keeper = start(dir.path, boot("boot-7"), yes(), Notes())
    assert_equal(keeper.boot_id().value(), "boot-7")
    assert_equal(keeper.boot_unix(), UInt64(1795000000))
    var unread = BootFacts(Optional[String](), 1795000123, "m-1")
    var second = start(dir.path, unread^, yes(), Notes())
    assert_false(Bool(second.boot_id()))
    assert_equal(second.boot_unix(), UInt64(1795000123))
    _ = dir^


# Proves the keeper of an OpenRC host reads its boot, its capacity and its filesystems under the root it is given, and its probe
# is OpenRC's: the runlevel `shutdown` in the run directory makes the stop clean. Catches a host's keeper that reads the real `/proc`
# and `/etc`, or a probe of the wrong platform.
def test_a_hosts_keeper_reads_its_boot_capacity_and_filesystems_under_its_root() raises:
    var host = Scratch.new("health-at-host")
    var root = host.join("root")
    put_text(join(root, PROC_STAT), "btime 1795000000\n")
    put_text(join(root, MACHINE_ID), "0123abcd\n")
    put_text(join(root, MEMINFO), "MemTotal:       16384 kB\n")
    put_text(join(root, MOUNTINFO), "22 1 259:2 / / rw,relatime - ext4 /dev/nvme0n1p2 rw\n")
    put_text(join(root, "run/openrc/softlevel"), "shutdown\n")
    var clock = FakeClock()
    clock.reboot("boot-1")
    var log = Notes()
    var state = host.join("state")
    put_text(join(state, "marker"), "x")
    var keeper = at_host(PlatformKind.OPENRC, root, join(root, "run/openrc"), state, clock, NotesLog(log), ScriptedRunner())
    var health = keeper.health()
    assert_equal(health.boot_id, "boot-1")
    assert_equal(health.boot_unix, UInt64(1795000000))
    assert_equal(health.baseline.value().mem_total_kib, UInt64(16384))
    assert_equal(len(health.filesystems), 1)
    assert_equal(health.filesystems[0].mount, "/")
    assert_equal(on_file(state).machine_id, "0123abcd")
    assert_equal(keeper.stopping().kind, GoingDown.YES)
    assert_true(on_file(state).marker == Marker.CLEAN)
    var systemd = at_host(PlatformKind.LINUX, root, join(root, "run/openrc"), state, clock, NotesLog(log), ScriptedRunner())
    assert_equal(systemd.health().boot_id, "boot-1")
    _ = host^


# Proves the keeper of a Mac reads its filesystems (the data volume) and no capacity, and its probe counts every SIGTERM. Catches a
# Mac reporting the Linux capacity files.
def test_a_macs_keeper_reads_no_capacity() raises:
    var host = Scratch.new("health-at-mac")
    var root = host.join("root")
    put_text(join(root, MEMINFO), "MemTotal:       16384 kB\n")
    var clock = FakeClock()
    clock.reboot("boot-1")
    var state = host.join("state")
    put_text(join(state, "marker"), "x")
    var keeper = at_host(PlatformKind.MACOS, root, "", state, clock, NotesLog(Notes()), ScriptedRunner())
    var health = keeper.health()
    assert_false(Bool(health.baseline))
    assert_equal(len(health.filesystems), 0)
    assert_equal(health.boot_id, "boot-1")
    assert_equal(health.boot_unix, UInt64(0))
    assert_equal(keeper.stopping().kind, GoingDown.YES)
    assert_true(on_file(state).marker == Marker.CLEAN)
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
