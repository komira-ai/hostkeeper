# =============================================================================
# test_kernel_sources_files.mojo -- the source `sysfs`: the kernel's files read every poll under a scratch root, their mark carried
# from read to read, and the source's state after each.
# =============================================================================
#
# The port of the files tests of crates/hostkeeper-daemon/src/kernel_sources_tests.rs (of its 28 tests):
# a_taint_flag_is_held_once_a_boot_and_again_in_a_new_boot, hardware_corrupted_is_held_when_it_grows_only,
# ext4_error_counts_are_held_on_growth_only, a_read_only_remount_is_asserted_then_deasserted,
# a_remount_whose_mount_is_gone_or_whose_boot_ended_is_deasserted,
# pstore_dumps_are_held_once_and_a_new_dump_of_the_same_second_too, dumps_reads_both_pstore_directories,
# a_large_pstore_file_is_read_from_its_end, a_missing_tainted_file_makes_sysfs_unreadable_but_the_rest_is_read,
# files_that_cannot_be_read_make_sysfs_unreadable and (its files half) a_mark_that_does_not_parse_is_read_as_none.
#
# Added here (the Rust has no test of them): a_files_mark_is_the_json_of_its_fields, a_files_mark_of_the_wrong_shape_is_read_as_none_and_a_loose_one_as_serde_reads_it, the_files_are_named_sysfs_and_read_every_poll_
# secs and a_dump_that_is_a_link_is_not_read.
# Not ported: none of this file's. The Rust's `held` (the records the keeper held, read from its state file) is each read's own
# records here: a record held once is a record given by the read that first saw it, the mark keeping the later reads from giving
# it again.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/kernel/pstore-panic-mce.txt` and `pstore-oops.txt`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import HardwareEvent, HardwareEventState, SourceStatus
from hostkeeper_steps._sys import symlink, unlink

from hostkeeper_daemon_health.kernel_dumps import EXT4_DIR, PSTORE_DIR, SYSTEMD_PSTORE_DIR, dumps
from hostkeeper_daemon_health.kernel_log import digest8
from hostkeeper_daemon_health.kernel_marks import FilesMark
from hostkeeper_daemon_health.kernel_sources import KernelBoot, KernelFiles, MEMINFO, MOUNTS, POLL_SECS, TAINTED
from hostkeeper_daemon_health.testing_kernel import fixture
from hostkeeper_daemon_health.testing_kernel_host import (
    BOOT_A,
    BOOT_B,
    BOOT_UNIX,
    Host,
    KEY_A,
    KEY_B,
    NOW,
    T_POST,
    T_PRE,
    assert_state,
    code_lines,
    ids,
    meminfo,
    mounts,
    put,
    put_at,
    step,
)

comptime _OK: Int = SourceStatus.SOURCE_STATUS_OK
comptime _UNREADABLE: Int = SourceStatus.SOURCE_STATUS_UNREADABLE


def _mark_of(text: Optional[String]) -> FilesMark:
    return FilesMark.read(text)


def _ro_id(now: UInt64) -> String:
    return "sysfs:ro:" + KEY_A + ":" + digest8("/") + ":" + String(now)


# Proves a taint flag is given once a boot, a later flag when it is set, and all again in a new boot. Catches a flag given at every
# poll, or never again after a reboot.
def test_a_taint_flag_is_held_once_a_boot_and_again_in_a_new_boot() raises:
    var host = Host.quiet("kernel-taint")
    put(host.root, TAINTED, "16\n")
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var first = step(files, mark, NOW)
    assert_equal(ids(first.events), "sysfs:taint:" + KEY_A + ":M\n")
    assert_equal(first.events[0].raw, "/proc/sys/kernel/tainted: 16")
    assert_state(first, _OK, "")
    assert_equal(len(step(files, mark, NOW + 60).events), 0)
    put(host.root, TAINTED, "48\n")
    assert_equal(ids(step(files, mark, NOW + 120).events), "sysfs:taint:" + KEY_A + ":B\n")
    files.boot = KernelBoot(BOOT_B, BOOT_UNIX)
    var again = step(files, mark, NOW + 3600)
    assert_equal(ids(again.events), "sysfs:taint:" + KEY_B + ":M\nsysfs:taint:" + KEY_B + ":B\n")
    assert_equal(_mark_of(mark).boot, BOOT_B)
    assert_equal(_mark_of(mark).taint, UInt64(48))
    host.alive()


# Proves `HardwareCorrupted` is given when it grows only. Catches a record at each poll, or one for a count that fell.
def test_hardware_corrupted_is_held_when_it_grows_only() raises:
    var host = Host.quiet("kernel-corrupted")
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var given = String()
    var last_raw = String()
    var last_time: UInt64 = 0
    var sizes = List[UInt64]()
    sizes.append(2048)
    sizes.append(2048)
    sizes.append(1024)
    sizes.append(4096)
    for i in range(len(sizes)):
        put(host.root, MEMINFO, meminfo(sizes[i]))
        var got = step(files, mark, NOW + 60 * UInt64(i))
        given += ids(got.events)
        if len(got.events) > 0:
            last_raw = got.events[0].raw.copy()
            last_time = got.events[0].time_unix
    assert_equal(given, "sysfs:hwcorrupted:" + KEY_A + ":2048\nsysfs:hwcorrupted:" + KEY_A + ":4096\n")
    assert_equal(last_raw, "HardwareCorrupted: 4096 kB")
    assert_equal(last_time, NOW + 180)
    assert_equal(_mark_of(mark).corrupted_kib, UInt64(4096))
    host.alive()


# Proves ext4 counts are given on growth only, odd devices passed over, and the last error time used (now when it is gone).
# Catches a loop device's errors recorded, or a count given again.
def test_ext4_error_counts_are_held_on_growth_only() raises:
    var host = Host.quiet("kernel-ext4")
    put(host.root, String(EXT4_DIR) + "/sda1/errors_count", "3\n")
    put(host.root, String(EXT4_DIR) + "/sda1/last_error_time", "1795661000\n")
    put(host.root, String(EXT4_DIR) + "/dm-0/errors_count", "0\n")
    put(host.root, String(EXT4_DIR) + "/loop0/errors_count", "9\n")
    put(host.root, String(EXT4_DIR) + "/features/meta_bg", "supported\n")
    put(host.root, String(EXT4_DIR) + "/nvme0n1p2/errors_count", "many\n")
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var first = step(files, mark, NOW)
    assert_equal(ids(first.events), "sysfs:ext4:sda1:3\n")
    assert_equal(first.events[0].time_unix, UInt64(1_795_661_000))
    assert_equal(first.events[0].message, "ext4 on sda1: 3 errors recorded, 3 new")
    assert_equal(first.events[0].raw, "/sys/fs/ext4/sda1/errors_count: 3")
    assert_equal(len(step(files, mark, NOW + 60).events), 0)
    put(host.root, String(EXT4_DIR) + "/sda1/errors_count", "5\n")
    unlink(host.root.join(String(EXT4_DIR) + "/sda1/last_error_time"))
    var grown = step(files, mark, NOW + 120)
    assert_equal(ids(grown.events), "sysfs:ext4:sda1:5\n")
    assert_equal(grown.events[0].time_unix, NOW + 120)
    host.alive()


@fieldwise_init
struct Remounted(Movable):
    """A quiet host, its files and mark: `/` seen writable at `NOW` and read-only at `NOW + 60`."""

    var host: Host
    var files: KernelFiles
    var mark: Optional[String]
    var asserted: List[HardwareEvent]
    """What the read at `NOW + 60` gave."""


def _remounted(name: String) raises -> Remounted:
    var host = Host.quiet(name)
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(files, mark, NOW)
    put(host.root, MOUNTS, mounts("ro,relatime"))
    var got = step(files, mark, NOW + 60)
    return Remounted(host^, files^, mark^, got.events.copy())


# Proves a read-only remount is asserted once, and deasserted when the mount is writable again, each whole. Catches an assertion
# made again at each poll, or a deassertion that does not name its assertion.
def test_a_read_only_remount_is_asserted_then_deasserted() raises:
    var made = _remounted("kernel-remount")
    assert_equal(len(made.asserted), 1)
    var up = made.asserted[0].copy()
    assert_equal(up.event_id, _ro_id(NOW + 60))
    assert_equal(up.state.value, HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)
    assert_equal(up.message, "/ (sda1) was remounted read-only")
    assert_equal(up.raw, "/dev/sda1 / ext4 ro,relatime 0 0")
    assert_equal(len(step(made.files, made.mark, NOW + 120).events), 0)
    assert_equal(len(_mark_of(made.mark).remounts.read_only), 1)
    put(made.host.root, MOUNTS, mounts("rw,relatime"))
    var down = step(made.files, made.mark, NOW + 180)
    assert_equal(len(down.events), 1)
    assert_equal(down.events[0].event_id, _ro_id(NOW + 60) + ":end")
    assert_equal(down.events[0].about, _ro_id(NOW + 60))
    assert_equal(down.events[0].state.value, HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED)
    assert_equal(down.events[0].message, "/ (sda1) is writable again")
    assert_equal(down.events[0].raw, "/dev/sda1 / ext4 rw,relatime 0 0")
    assert_equal(len(_mark_of(made.mark).remounts.read_only), 0)


# Proves a remount whose mount is gone, and one whose boot ended, are deasserted. Catches an assertion left open for a mount that
# is gone or a boot that is over.
def test_a_remount_whose_mount_is_gone_or_whose_boot_ended_is_deasserted() raises:
    var gone = _remounted("kernel-rogone")
    put(gone.host.root, MOUNTS, "proc /proc proc rw 0 0\n")
    var got = step(gone.files, gone.mark, NOW + 120)
    assert_equal(len(got.events), 1)
    assert_equal(got.events[0].message, "/ is no longer mounted")
    assert_equal(got.events[0].raw, "")
    var ended = _remounted("kernel-roboot")
    ended.files.boot = KernelBoot(BOOT_B, BOOT_UNIX)
    var later = step(ended.files, ended.mark, NOW + 3600)
    assert_equal(len(later.events), 1)
    assert_equal(later.events[0].event_id, _ro_id(NOW + 60) + ":end")
    assert_equal(later.events[0].message, "/ (sda1): its boot ended")
    assert_equal(len(_mark_of(ended.mark).remounts.read_only), 0)


def _pstore_id(name: String, mtime: UInt64) -> String:
    return "sysfs:pstore:" + String(mtime) + ":" + digest8(name)


# Proves the dumps of both directories are given once, and a new dump of the newest second too. Catches a dump given again, or a
# dump of the second the mark reached that is never read.
def test_pstore_dumps_are_held_once_and_a_new_dump_of_the_same_second_too() raises:
    var host = Host.quiet("kernel-pstore")
    var efi = String("dmesg-efi-171234567801001")
    var archived = String("171234567801002")
    put_at(host.root, String(PSTORE_DIR) + "/" + efi, fixture("pstore-panic-mce.txt"), T_PRE)
    put_at(host.root, String(SYSTEMD_PSTORE_DIR) + "/" + archived + "/dmesg.txt", fixture("pstore-oops.txt"), T_POST)
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var first = step(files, mark, NOW)
    assert_equal(ids(first.events), _pstore_id(efi, T_PRE) + "\n" + _pstore_id(archived, T_POST) + "\n")
    assert_equal(code_lines(first.events), "panic_hardware board true\nkernel_oops board false\n")
    assert_equal(first.events[1].raw, "<4>[  512.000100] Oops: 0000 [#1] PREEMPT SMP NOPTI")
    assert_equal(len(step(files, mark, NOW + 60).events), 0)
    assert_equal(_mark_of(mark).pstore_mtime, T_POST)
    var late = String("dmesg-efi-171234567801003")
    put_at(host.root, String(PSTORE_DIR) + "/" + late, "plain log\n", T_POST)
    var third = step(files, mark, NOW + 120)
    assert_equal(code_lines(third.events), "kernel_dump board false\n")
    assert_equal(third.events[0].event_id, _pstore_id(late, T_POST))
    assert_equal(third.events[0].raw, "plain log")
    assert_equal(len(step(files, mark, NOW + 180).events), 0)
    assert_equal(len(_mark_of(mark).pstore_ids), 2)
    host.alive()


# Proves `dumps` reads both directories, groups the files of one second, and gives none for empty directories, files, or a bare
# root. Catches a dump lost, or two dumps of two seconds joined.
def test_dumps_reads_both_pstore_directories() raises:
    var host = Host("kernel-dumps")
    assert_equal(len(dumps(host.root.path)), 0)
    put_at(host.root, String(PSTORE_DIR) + "/dmesg-efi-100", "a\n", 1000)
    put_at(host.root, String(PSTORE_DIR) + "/dmesg-efi-101", "b\n", 1000)
    put_at(host.root, String(PSTORE_DIR) + "/dmesg-efi-102", "c\n", 2000)
    put_at(host.root, String(SYSTEMD_PSTORE_DIR) + "/200/dmesg.txt", "d\n", 3000)
    put_at(host.root, String(SYSTEMD_PSTORE_DIR) + "/201/dmesg-efi-1", "e\n", 4000)
    put_at(host.root, String(SYSTEMD_PSTORE_DIR) + "/201/dmesg-efi-2", "f\n", 4001)
    host.make_dir_at(String(SYSTEMD_PSTORE_DIR) + "/202")
    put(host.root, String(SYSTEMD_PSTORE_DIR) + "/203", "a file")
    var found = dumps(host.root.path)
    var text = String()
    for i in range(len(found)):
        var one = found[i].read()
        text += one.name + "|" + String(one.mtime) + "|" + one.text.replace("\n", "/") + "\n"
    host.alive()
    assert_equal(
        text,
        "dmesg-efi-100|1000|a//b/\ndmesg-efi-102|2000|c/\n200|3000|d/\n201|4000|e//f/\n",
    )


# Proves only the last `PSTORE_FILE_MAX` bytes of a large pstore file are read. Catches a file read whole, or from its start.
def test_a_large_pstore_file_is_read_from_its_end() raises:
    var host = Host("kernel-bigdump")
    var text = String()
    for _ in range(10):
        text += "A"
    for _ in range(262_144):
        text += "B"
    put_at(host.root, String(PSTORE_DIR) + "/dmesg-efi-1", text, 5)
    var found = dumps(host.root.path)
    assert_equal(len(found), 1)
    var one = found[0].read()
    host.alive()
    assert_equal(one.text.byte_length(), 262_144)
    assert_true(one.text.find("A").or_else(-1) < 0)


# Proves a missing tainted file makes sysfs unreadable while the rest is still read. Catches one missing file that stops the other
# reads.
def test_a_missing_tainted_file_makes_sysfs_unreadable_but_the_rest_is_read() raises:
    var host = Host("kernel-notaint")
    put(host.root, MEMINFO, meminfo(100))
    put(host.root, MOUNTS, mounts("rw,relatime"))
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var got = step(files, mark, NOW)
    assert_equal(got.status.value, _UNREADABLE)
    assert_true(got.reason.startswith("/proc/sys/kernel/tainted cannot be read: "), got.reason)
    assert_equal(got.events[0].code, "memory_hardware_corrupted")
    host.alive()


def _unreadable_reason(name: String, tainted: String, directory: String) raises -> String:
    """The reason of a files source over a quiet host with the file `directory` (when it is not empty) put where a directory
    belongs, and `tainted` for the taint flags."""
    var host = Host.quiet(name)
    put(host.root, TAINTED, tainted)
    if directory.byte_length() > 0:
        put(host.root, directory, "not a directory")
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var got = step(files, mark, NOW)
    assert_equal(got.status.value, _UNREADABLE)
    host.alive()
    return got.reason.copy()


# Proves a tainted file that is not a number, and files that cannot be read, say so. Catches an unreadable file read as nothing to
# read.
def test_files_that_cannot_be_read_make_sysfs_unreadable() raises:
    assert_equal(_unreadable_reason("kernel-unread0", "tainted\n", ""), "/proc/sys/kernel/tainted is not a number")
    var ext4 = _unreadable_reason("kernel-unread1", "0\n", EXT4_DIR)
    assert_true(ext4.startswith("/sys/fs/ext4 cannot be read: "), ext4)
    var pstore = _unreadable_reason("kernel-unread3", "0\n", PSTORE_DIR)
    assert_true(pstore.startswith("pstore cannot be read: "), pstore)


# Proves a mark that does not parse is read as none, and replaced. Catches a bad mark that stops the files, or that is kept.
def test_a_files_mark_that_does_not_parse_is_read_as_none() raises:
    var host = Host.quiet("kernel-badfilesmark")
    put(host.root, TAINTED, "16\n")
    var files = host.files(BOOT_A, BOOT_UNIX)
    var mark = Optional[String]('{"taint": "many"}')
    var got = step(files, mark, NOW)
    assert_equal(ids(got.events), "sysfs:taint:" + KEY_A + ":M\n")
    assert_equal(_mark_of(mark).taint, UInt64(16))
    var junk = Optional[String]("not json")
    var again = host.files(BOOT_A, BOOT_UNIX)
    assert_equal(ids(step(again, junk, NOW).events), "sysfs:taint:" + KEY_A + ":M\n")
    host.alive()


# Proves the mark is the JSON of its fields in order, the maps in key order, and reads back as it was written. Catches a field
# renamed or reordered, which an older daemon could not read.
def test_a_files_mark_is_the_json_of_its_fields() raises:
    var mark = FilesMark()
    mark.boot = String("b")
    mark.taint = 16
    mark.corrupted_kib = 4
    mark.set_ext4("sda1", 3)
    mark.set_ext4("dm-0", 1)
    mark.remounts.add_writable("/data")
    mark.pstore_mtime = 9
    mark.pstore_ids.append("x")
    var text = mark.render()
    assert_equal(
        text,
        '{"boot":"b","taint":16,"corrupted_kib":4,"ext4":{"dm-0":1,"sda1":3},"remounts":{"writable":["/data"],"read_only":{}},'
        '"pstore_mtime":9,"pstore_ids":["x"]}',
    )
    var back = FilesMark.read(Optional[String](text))
    assert_equal(back.render(), text)
    assert_equal(back.ext4_count("sda1"), UInt64(3))
    assert_equal(back.ext4_count("none"), UInt64(0))
    assert_equal(FilesMark.read(Optional[String]("{}")).render(), FilesMark().render())
    assert_equal(FilesMark.read(Optional[String]('{"ext4":3}')).render(), FilesMark().render())
    assert_equal(FilesMark.read(Optional[String]('{"pstore_ids":3}')).render(), FilesMark().render())


# Proves a mark of the wrong shape (a member of the wrong type, a number that is not a `u64`, a value that is not an object) is read
# as none, whichever member it is in, and a mark with members missing, unknown members, points out of order and a point twice is
# read as serde reads it and written back in key order. Catches a half-read mark that keeps some of a bad mark's members, or a mark
# of another daemon's version that is refused.
def test_a_files_mark_of_the_wrong_shape_is_read_as_none_and_a_loose_one_as_serde_reads_it() raises:
    var empty = FilesMark().render()
    var bad = List[String]()
    bad.append("[1]")
    bad.append("null")
    bad.append('{"boot":3}')
    bad.append('{"taint":-1}')
    bad.append('{"taint":1.5}')
    bad.append('{"corrupted_kib":"4"}')
    bad.append('{"ext4":{"sda1":"x"}}')
    bad.append('{"remounts":3}')
    bad.append('{"remounts":{"writable":3}}')
    bad.append('{"remounts":{"writable":[1]}}')
    bad.append('{"remounts":{"read_only":3}}')
    bad.append('{"remounts":{"read_only":{"/":3}}}')
    bad.append('{"remounts":{"read_only":{"/":{"event_id":4}}}}')
    bad.append('{"pstore_mtime":null}')
    bad.append('{"pstore_ids":[1]}')
    for i in range(len(bad)):
        assert_equal(FilesMark.read(Optional[String](bad[i])).render(), empty, msg=bad[i])
    var loose = (
        '{"unknown":[1,2],"taint":4,"remounts":{"writable":["/b","/a","/a"],'
        '"read_only":{"/z":{"event_id":"e","subject":"s"},"/y":{}}}}'
    )
    assert_equal(
        FilesMark.read(Optional[String](loose)).render(),
        '{"boot":"","taint":4,"corrupted_kib":0,"ext4":{},"remounts":{"writable":["/a","/b"],'
        '"read_only":{"/y":{"event_id":"","subject":""},"/z":{"event_id":"e","subject":"s"}}},'
        '"pstore_mtime":0,"pstore_ids":[]}',
    )


# Proves the files are the source `sysfs`, read every `POLL_SECS`. Catches a source named or timed otherwise.
def test_the_files_are_named_sysfs_and_read_every_poll_secs() raises:
    var host = Host.quiet("kernel-filesname")
    var files = host.files(BOOT_A, BOOT_UNIX)
    assert_equal(files.name(), "sysfs")
    assert_equal(files.every_secs(), POLL_SECS)
    host.alive()


# Proves a dump file that is a link is not read: its dump has no text. Catches a link in a pstore directory that is followed to
# another file.
def test_a_dump_that_is_a_link_is_not_read() raises:
    var host = Host("kernel-dumplink")
    put(host.root, "elsewhere", "secret\n")
    host.make_dir_at(PSTORE_DIR)
    symlink(host.root.join("elsewhere"), host.root.join(String(PSTORE_DIR) + "/dmesg-efi-7"))
    var found = dumps(host.root.path)
    var text = String()
    for i in range(len(found)):
        text += found[i].read().text
    assert_equal(text, "")
    host.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
