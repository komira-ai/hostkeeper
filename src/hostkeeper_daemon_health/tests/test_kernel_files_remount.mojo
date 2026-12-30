# =============================================================================
# test_kernel_files_remount.mojo -- the read-only remount sequences over the mount table: asserted once, deasserted when the mount
# is writable again, gone, or its boot ended; each as whole records.
# =============================================================================
#
# The port of the five remount tests of crates/hostkeeper-daemon/src/kernel_files_tests.rs (of its 36):
# remount_events_assert_once_then_deassert_when_writable_again, remount_events_never_assert_a_mount_read_only_from_the_start,
# remount_events_deassert_an_unmounted_mount, remount_events_forget_unmounted_points_as_writable and
# remounts_ended_deassert_every_asserted_mount_and_empty_the_mark.
#
# Added here (the Rust has no test of them): a_mark_keeps_its_points_in_order_and_each_once.
# Not ported: none.
#
# Where the Mojo differs from the Rust: a mark has no equality, so it is compared as `mark_text` writes it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.kernel_files import Asserted, RemountMark, parse_mounts, remount_events, remounts_ended
from hostkeeper_daemon_health.testing_kernel import assert_events, events_of
from hostkeeper_daemon_health.testing_kernel_files import RO, RW, asserted_record, deasserted_record, mark_text, sysfs_event
from hostkeeper_daemon_health.kernel_files import Mount


def _none() -> List[Mount]:
    return List[Mount]()


# Proves read-write, then read-only, asserts once; read-only again gives nothing; read-write again deasserts, each as a whole
# record. Catches an assertion made again at each read, or a deassertion that does not name its assertion.
def test_remount_events_assert_once_then_deassert_when_writable_again() raises:
    var mark = RemountMark()
    assert_equal(len(remount_events(parse_mounts(RW), mark, "boot1", 10)), 0)
    assert_events(remount_events(parse_mounts(RO), mark, "boot1", 20), events_of(asserted_record(20)))
    assert_equal(len(remount_events(parse_mounts(RO), mark, "boot1", 30)), 0)
    assert_events(
        remount_events(parse_mounts(RW), mark, "boot1", 40),
        events_of(deasserted_record(40, 20, "/data (sda1) is writable again", "/dev/sda1 /data ext4 rw,relatime 0 0")),
    )
    assert_equal(len(mark.read_only), 0)
    assert_true(mark.is_writable("/data"))
    assert_equal(len(remount_events(parse_mounts(RW), mark, "boot1", 50)), 0)


# Proves a mount that is read-only from the first read is never asserted. Catches a read-only root that alerts at every start.
def test_remount_events_never_assert_a_mount_read_only_from_the_start() raises:
    var mark = RemountMark()
    assert_equal(len(remount_events(parse_mounts(RO), mark, "boot1", 10)), 0)
    assert_equal(len(remount_events(parse_mounts(RO), mark, "boot1", 20)), 0)
    assert_true(mark.is_empty())


# Proves an asserted mount that is unmounted is deasserted with an empty raw. Catches an assertion left open for a mount that is
# gone.
def test_remount_events_deassert_an_unmounted_mount() raises:
    var mark = RemountMark()
    _ = remount_events(parse_mounts(RW), mark, "boot1", 10)
    _ = remount_events(parse_mounts(RO), mark, "boot1", 20)
    assert_events(
        remount_events(_none(), mark, "boot1", 30),
        events_of(deasserted_record(30, 20, "/data is no longer mounted", "")),
    )
    assert_true(mark.is_empty())


# Proves a point unmounted is forgotten as writable, so a fresh read-only mount of it is not asserted. Catches a new read-only
# mount of an old point called a remount.
def test_remount_events_forget_unmounted_points_as_writable() raises:
    var mark = RemountMark()
    _ = remount_events(parse_mounts(RW), mark, "boot1", 10)
    assert_equal(len(remount_events(_none(), mark, "boot1", 20)), 0)
    assert_equal(len(mark.writable), 0)
    assert_equal(len(remount_events(parse_mounts(RO), mark, "boot1", 30)), 0)
    assert_equal(len(mark.read_only), 0)


# Proves the end of a boot deasserts every asserted mount, in point order, and empties the mark. Catches an assertion that
# outlives its boot.
def test_remounts_ended_deassert_every_asserted_mount_and_empty_the_mark() raises:
    var rw = "/dev/sda1 /data ext4 rw 0 0\n/dev/mapper/vg-var /var ext4 rw 0 0\n"
    var ro = "/dev/sda1 /data ext4 ro 0 0\n/dev/mapper/vg-var /var ext4 ro 0 0\n"
    var mark = RemountMark()
    _ = remount_events(parse_mounts(rw), mark, "boot1", 10)
    var asserted = remount_events(parse_mounts(ro), mark, "boot1", 20)
    assert_equal(len(asserted), 2)
    var ended = remounts_ended(mark, 99)
    assert_events(
        ended,
        events_of(
            sysfs_event(
                asserted[0].event_id + ":end",
                99,
                False,
                HardwareComponent.HARDWARE_COMPONENT_DISK,
                "sda1",
                HardwareSeverity.HARDWARE_SEVERITY_INFO,
                HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
                "filesystem_read_only",
                "/data (sda1): its boot ended",
                "",
                asserted[0].event_id,
            ),
            sysfs_event(
                asserted[1].event_id + ":end",
                99,
                False,
                HardwareComponent.HARDWARE_COMPONENT_DISK,
                "vg-var",
                HardwareSeverity.HARDWARE_SEVERITY_INFO,
                HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
                "filesystem_read_only",
                "/var (vg-var): its boot ended",
                "",
                asserted[1].event_id,
            ),
        ),
    )
    assert_true(mark.is_empty())
    assert_equal(len(remounts_ended(mark, 100)), 0)


# Proves a mark keeps its writable points and its assertions in key order, each once, and an assertion made again for a point
# takes the place of the one it had. Catches a mark that lists a point twice or that writes its map out of order, which would
# change the bytes of its JSON.
def test_a_mark_keeps_its_points_in_order_and_each_once() raises:
    var mark = RemountMark()
    mark.add_writable("/var")
    mark.add_writable("/data")
    mark.add_writable("/var")
    mark.add_writable("/zz")
    assert_equal(mark_text(mark), "writable: /data /var /zz; read_only:")
    mark.assert_read_only(Asserted("/var", "id-1", "vg-var"))
    mark.assert_read_only(Asserted("/data", "id-2", "sda1"))
    mark.assert_read_only(Asserted("/var", "id-3", "vg-var2"))
    mark.assert_read_only(Asserted("/zz", "id-4", "sdb"))
    assert_equal(
        mark_text(mark), "writable: /data /var /zz; read_only: /data=id-2/sda1 /var=id-3/vg-var2 /zz=id-4/sdb"
    )
    assert_equal(mark.asserted_at("/var"), 1)
    assert_equal(mark.asserted_at("/nowhere"), -1)
    assert_false(mark.is_writable("/nowhere"))
    assert_false(mark.is_empty())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
