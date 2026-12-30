# =============================================================================
# test_kernel_files_flags.mojo -- the kernel's files read as records: the taint flags, `HardwareCorrupted`, the ext4 error
# counters and the mount table, all as whole records.
# =============================================================================
#
# The port of the first nineteen tests of crates/hostkeeper-daemon/src/kernel_files_tests.rs (of its 36):
# parse_tainted_reads_a_number_with_its_newline, parse_tainted_gives_none_for_junk, taint_bits_keeps_only_the_hardware_flags,
# taint_events_give_the_new_hardware_flags_as_whole_records, taint_events_name_memory_for_a_bad_page,
# taint_events_give_nothing_for_other_flags_or_seen_ones, hardware_corrupted_is_read_from_meminfo,
# hardware_corrupted_is_none_when_the_line_is_absent, hardware_corrupted_is_none_when_the_line_is_malformed,
# corrupted_event_is_a_whole_memory_record, ext4_event_is_none_at_an_equal_or_lower_count,
# ext4_event_is_a_whole_record_at_the_last_error_time, ext4_event_uses_now_when_the_last_error_time_is_zero,
# ext4_device_read_refuses_loop_ram_and_network_devices, ext4_device_read_accepts_disks_mappers_and_arrays,
# parse_mounts_keeps_block_device_filesystems_and_drops_the_rest, parse_mounts_reads_read_only_from_the_first_option,
# parse_mounts_skips_malformed_lines and device_subject_drops_the_dev_and_mapper_prefixes. The remounts' tests are in
# test_kernel_files_remount.mojo, the pstore dumps' in test_kernel_files_pstore.mojo.
#
# Added here (the Rust has no test of them): the_kinds_and_words_the_files_are_judged_by_are_pinned.
# Not ported: none.
#
# Where the Mojo differs from the Rust: records are compared by every field as `render_event` writes them; the mounts the same,
# by `mount_text`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.kernel_files import (
    Mount,
    corrupted_event,
    device_subject,
    ext4_device_read,
    ext4_event,
    hardware_corrupted_kib,
    hardware_words,
    parse_mounts,
    parse_tainted,
    remount_kinds,
    taint_bits,
    taint_events,
)
from hostkeeper_daemon_health.testing_kernel import assert_events, events_of, strs
from hostkeeper_daemon_health.testing_kernel_files import bit, mount, mount_text, sda1, sysfs_event, taint_record


# Proves a trailing newline is ignored and a number is read. Catches a value read with its newline as junk.
def test_parse_tainted_reads_a_number_with_its_newline() raises:
    assert_equal(parse_tainted("4128\n").value(), UInt64(4128))
    assert_equal(parse_tainted("0").value(), UInt64(0))


# Proves junk, an empty text and a negative number give none. Catches a junk file read as no flags set.
def test_parse_tainted_gives_none_for_junk() raises:
    assert_false(Bool(parse_tainted("tainted\n")))
    assert_false(Bool(parse_tainted("")))
    assert_false(Bool(parse_tainted("-1")))


# Proves only the bits of M, B, D and L are kept. Catches a flag that is not hardware's kept in the mark.
def test_taint_bits_keeps_only_the_hardware_flags() raises:
    assert_equal(taint_bits(0), UInt64(0))
    assert_equal(taint_bits(1 | bit(6) | bit(12)), UInt64(0))
    assert_equal(taint_bits(UInt64.MAX), bit(4) | bit(5) | bit(7) | bit(14))
    assert_equal(taint_bits(bit(4) | bit(6)), bit(4))


# Proves only the flags set and not seen give records, in M, B, D, L order, whole. Catches a flag seen before that is recorded
# again, or records in another order.
def test_taint_events_give_the_new_hardware_flags_as_whole_records() raises:
    var tainted = 1 | bit(4) | bit(5) | bit(7) | bit(14)
    var events = taint_events(tainted, bit(5), "boot1", 500)
    assert_events(
        events,
        events_of(
            taint_record("M", "taint_machine_check", tainted),
            taint_record("D", "taint_die", tainted),
            taint_record("L", "taint_soft_lockup", tainted),
        ),
    )
    assert_equal(events[0].severity.value, HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_equal(events[1].component.value, HardwareComponent.HARDWARE_COMPONENT_CPU)


# Proves a bad page is a memory record with the memory subject. Catches a bad page named `CPU`.
def test_taint_events_name_memory_for_a_bad_page() raises:
    var tainted = bit(5)
    assert_events(taint_events(tainted, 0, "boot1", 500), events_of(taint_record("B", "taint_bad_page", tainted)))
    var events = taint_events(tainted, 0, "boot1", 500)
    var event = events[0].copy()
    assert_equal(event.component.value, HardwareComponent.HARDWARE_COMPONENT_MEMORY)
    assert_equal(event.severity.value, HardwareSeverity.HARDWARE_SEVERITY_WARNING)


# Proves flags that are not hardware, or all seen, give nothing. Catches a record for a proprietary-module taint.
def test_taint_events_give_nothing_for_other_flags_or_seen_ones() raises:
    assert_equal(len(taint_events(1 | bit(6) | bit(12), 0, "boot1", 500)), 0)
    var every = bit(4) | bit(5) | bit(7) | bit(14)
    assert_equal(len(taint_events(every, every, "boot1", 500)), 0)
    assert_equal(len(taint_events(0, 0, "boot1", 500)), 0)


# Proves the `HardwareCorrupted` line is found among the others. Catches a line read for another counter.
def test_hardware_corrupted_is_read_from_meminfo() raises:
    var meminfo = "MemTotal:       16318412 kB\nHardwareCorrupted:      12 kB\nAnonHugePages: 0 kB\n"
    assert_equal(hardware_corrupted_kib(meminfo).value(), UInt64(12))
    assert_equal(hardware_corrupted_kib("HardwareCorrupted: 0 kB\n").value(), UInt64(0))


# Proves an absent line gives none. Catches a kernel without memory failure handling read as 0 kB.
def test_hardware_corrupted_is_none_when_the_line_is_absent() raises:
    assert_false(Bool(hardware_corrupted_kib("MemTotal: 1 kB\nMemFree: 1 kB\n")))
    assert_false(Bool(hardware_corrupted_kib("")))


# Proves a line with a value that is not a number, or none, gives none. Catches a malformed line read as 0 kB.
def test_hardware_corrupted_is_none_when_the_line_is_malformed() raises:
    assert_false(Bool(hardware_corrupted_kib("HardwareCorrupted: lots kB\n")))
    assert_false(Bool(hardware_corrupted_kib("HardwareCorrupted:\n")))


# Proves the record of a size of corrupted memory is whole. Catches a field of the record that is left out.
def test_corrupted_event_is_a_whole_memory_record() raises:
    assert_events(
        events_of(corrupted_event(64, "boot1", 700)),
        events_of(
            sysfs_event(
                "sysfs:hwcorrupted:boot1:64",
                700,
                False,
                HardwareComponent.HARDWARE_COMPONENT_MEMORY,
                "memory",
                HardwareSeverity.HARDWARE_SEVERITY_WARNING,
                HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
                "memory_hardware_corrupted",
                "64 kB of memory taken out of use after hardware errors",
                "HardwareCorrupted: 64 kB",
                "",
            )
        ),
    )


# Proves a count that did not grow gives none. Catches a record for a count read again unchanged.
def test_ext4_event_is_none_at_an_equal_or_lower_count() raises:
    assert_false(Bool(ext4_event(sda1(3, 100), 3, 900)))
    assert_false(Bool(ext4_event(sda1(2, 100), 3, 900)))
    assert_false(Bool(ext4_event(sda1(0, 0), 0, 900)))


# Proves a grown count gives a whole record timed at the filesystem's last error. Catches a record timed at the read.
def test_ext4_event_is_a_whole_record_at_the_last_error_time() raises:
    var got = ext4_event(sda1(3, 1_700_000_000), 1, 1_800_000_000)
    assert_true(Bool(got))
    assert_events(
        events_of(got.value().copy()),
        events_of(
            sysfs_event(
                "sysfs:ext4:sda1:3",
                1_700_000_000,
                False,
                HardwareComponent.HARDWARE_COMPONENT_DISK,
                "sda1",
                HardwareSeverity.HARDWARE_SEVERITY_WARNING,
                HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
                "filesystem_errors",
                "ext4 on sda1: 3 errors recorded, 2 new",
                "/sys/fs/ext4/sda1/errors_count: 3",
                "",
            )
        ),
    )


# Proves a last error time of 0 is replaced by now. Catches a record timed at the epoch.
def test_ext4_event_uses_now_when_the_last_error_time_is_zero() raises:
    var got = ext4_event(sda1(1, 0), 0, 1_800_000_000)
    var event = got.value().copy()
    assert_equal(event.time_unix, UInt64(1_800_000_000))
    assert_equal(event.message, "ext4 on sda1: 1 errors recorded, 1 new")


# Proves loop, RAM, compressed RAM and network block devices are refused. Catches a loop device's errors recorded as a disk's.
def test_ext4_device_read_refuses_loop_ram_and_network_devices() raises:
    var refused = strs("loop0", "ram0", "zram0", "nbd0", "")
    for i in range(len(refused)):
        assert_false(ext4_device_read(refused[i]), refused[i])


# Proves partitions, whole NVMe namespaces, device mapper and RAID devices are read. Catches a real disk that is not read.
def test_ext4_device_read_accepts_disks_mappers_and_arrays() raises:
    var read = strs("sda1", "nvme0n1p2", "dm-0", "md0")
    for i in range(len(read)):
        assert_true(ext4_device_read(read[i]), read[i])


# Proves block-device mounts of the judged types are kept, whole, and the rest dropped. Catches a tmpfs, an NFS mount or a vfat
# partition judged for a read-only remount.
def test_parse_mounts_keeps_block_device_filesystems_and_drops_the_rest() raises:
    var table = (
        "/dev/mapper/vg-root / ext4 rw,relatime 0 0\n"
        "tmpfs /run tmpfs rw,nosuid 0 0\n"
        "overlay /var/lib/x overlay rw,lowerdir=/a 0 0\n"
        "proc /proc proc rw 0 0\n"
        "nas:/export /mnt/nas nfs4 rw 0 0\n"
        "/dev/sdb1 /boot/efi vfat rw 0 0\n"
        "/dev/sdc1 /mnt/c btrfs ro,noatime 0 0\n"
        "/dev/sdd1 /mnt/d xfs rw,ro 0 0\n"
    )
    var want = List[Mount]()
    want.append(mount("/dev/mapper/vg-root", "/", "ext4", "rw,relatime"))
    want.append(mount("/dev/sdc1", "/mnt/c", "btrfs", "ro,noatime"))
    want.append(mount("/dev/sdd1", "/mnt/d", "xfs", "rw,ro"))
    assert_equal(mount_text(parse_mounts(table)), mount_text(want))


# Proves the read-only flag is the first option, so `rw,ro` is writable and `ro,...` is read-only. Catches a read-only option
# found anywhere in the list.
def test_parse_mounts_reads_read_only_from_the_first_option() raises:
    var mounts = parse_mounts("/dev/sda1 /a ext4 ro 0 0\n/dev/sda2 /b ext4 rw,ro 0 0\n")
    assert_true(mounts[0].read_only)
    assert_false(mounts[1].read_only)


# Proves lines that are blank or too short are passed over. Catches a short line that stops the reading.
def test_parse_mounts_skips_malformed_lines() raises:
    var table = "\n/dev/sda1\n/dev/sda1 /a\n/dev/sda1 /a ext4\n/dev/sda1 /b ext4 rw 0 0\n"
    var want = List[Mount]()
    want.append(mount("/dev/sda1", "/b", "ext4", "rw"))
    assert_equal(mount_text(parse_mounts(table)), mount_text(want))
    assert_equal(len(parse_mounts("")), 0)


# Proves the subject drops `/dev/` and `mapper/`, and a bare name stays. Catches a subject that keeps the device directory.
def test_device_subject_drops_the_dev_and_mapper_prefixes() raises:
    assert_equal(device_subject("/dev/sda1"), "sda1")
    assert_equal(device_subject("/dev/mapper/vg-root"), "vg-root")
    assert_equal(device_subject("sdb2"), "sdb2")


# Proves the filesystem types and the pstore words the files are judged by are the Rust's, in its order. Catches a type or a word
# added or dropped.
def test_the_kinds_and_words_the_files_are_judged_by_are_pinned() raises:
    var kinds = remount_kinds()
    assert_equal(len(kinds), 6)
    assert_equal(kinds[0] + "," + kinds[1] + "," + kinds[2] + "," + kinds[3] + "," + kinds[4] + "," + kinds[5], "ext2,ext3,ext4,xfs,btrfs,f2fs")
    var words = hardware_words()
    assert_equal(len(words), 6)
    assert_equal(words[0], "Machine Check Exception")
    assert_equal(words[1], "Fatal machine check")
    assert_equal(words[2], "Fatal local machine check")
    assert_equal(words[3], "Uncorrected hardware memory error")
    assert_equal(words[4], "event severity: fatal")
    assert_equal(words[5], "NMI: IOCK error")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
