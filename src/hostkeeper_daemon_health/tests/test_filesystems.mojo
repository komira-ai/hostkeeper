# =============================================================================
# test_filesystems.mojo -- how full the host's filesystems are: the mounts chosen, their order and bounds, the size as df counts it,
# statvfs, and a Linux host's and a Mac's read.
# =============================================================================
#
# The port of eight tests of crates/hostkeeper-daemon/tests/filesystems.rs: the_local_read_write_disks_of_the_mount_table_are_chosen,
# a_mount_points_escapes_are_read_back, the_root_is_first_and_the_unreadable_read_only_and_empty_are_left_out,
# nine_filesystems_send_eight_and_a_long_mount_point_is_cut, the_size_leaves_out_the_blocks_reserved_for_root,
# statvfs_reads_a_filesystem_and_not_a_missing_path, a_linux_hosts_filesystems_are_read_from_its_root and
# a_macs_filesystem_is_its_data_volume. The ninth, every_heartbeat_carries_the_filesystems_unless_the_health_is_full, is in
# test_filesystems_keeper.mojo.
#
# Changes from the Rust: the fake `statvfs` is `FakeStat` of `testing_core_fs`; a list of filesystems is compared as the text
# `show_filesystems` renders; komira's statvfs gives no read-only flag, so `statvfs` reports every filesystem read-write (the module's
# header); the Mac test's data volume is a directory of the scratch root.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir_p

from hostkeeper_daemon_health.filesystems import (
    DATA_VOLUME,
    MOUNTINFO,
    Blocks,
    SystemStatVfs,
    Usage,
    linux_mounts,
    read,
    statvfs,
    usage,
)
from hostkeeper_daemon_health.health_bounds import MAX_FILESYSTEMS, MAX_MOUNT
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.testing_core import put_text, repeat
from hostkeeper_daemon_health.testing_core_capacity import show_filesystems
from hostkeeper_daemon_health.testing_core_fs import FakeStat, rw
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime BUILD_HOST = (
    "22 1 259:2 / / rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw,errors=remount-ro\n"
    "23 22 0:21 / /proc rw,nosuid,nodev,noexec,relatime shared:12 - proc proc rw\n"
    "24 22 0:22 / /sys rw,nosuid,nodev,noexec,relatime shared:2 - sysfs sysfs rw\n"
    "25 22 0:24 / /run rw,nosuid,nodev,noexec,relatime shared:5 - tmpfs tmpfs rw,size=3267480k\n"
    "30 22 259:1 / /boot/efi rw,relatime shared:30 - vfat /dev/nvme0n1p1 rw,fmask=0077\n"
    "31 22 253:0 / /var/lib/js-agent rw,noatime shared:31 - xfs /dev/mapper/vg-jobs rw,attr2\n"
    "32 22 259:2 /srv/data /srv/bind rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw\n"
    "43 22 0:60 /@data /data rw,relatime shared:43 - btrfs /dev/sdd1 rw,subvol=/@data\n"
    "44 22 0:61 /@cache /data/cache rw,relatime shared:44 - btrfs /dev/sdd1 rw,subvol=/@cache\n"
    "33 22 7:0 / /snap/core22/1380 ro,nodev,relatime shared:33 - squashfs /dev/loop0 ro\n"
    "34 22 8:17 / /mnt/archive ro,relatime shared:34 - ext4 /dev/sdb1 ro\n"
    "35 22 8:33 / /mnt/My\\040Disk rw,relatime shared:35 - ext4 /dev/sdc1 rw\n"
    "36 22 11:0 / /media/cd ro,relatime shared:36 - iso9660 /dev/sr0 ro\n"
    "37 22 1:0 / /mnt/ram rw,relatime shared:37 - ext2 /dev/ram0 rw\n"
    "38 22 252:0 / /mnt/zram rw,relatime shared:38 - ext4 /dev/zram0 rw\n"
    "39 22 43:0 / /mnt/nbd rw,relatime shared:39 - ext4 /dev/nbd0 rw\n"
    "40 22 0:50 / /mnt/nfs rw,relatime shared:40 - nfs4 server:/export rw\n"
    "41 22 0:51 / /mnt/cut\n"
    "42 22 0:52 / /mnt/nosource rw - ext4\n"
)
"""A build host's mount table: the root and the EFI partition of one NVMe disk, the jobs' data on LVM, the root's device bound again
under `/srv`, a btrfs disk with two subvolumes mounted, a snap, a read-only disk, a disk whose mount point has a space, a CD, a RAM
disk, zram, a network block device, a network filesystem, and the kernel's own filesystems; one line cut short and one with no source."""


# Proves the filesystems chosen from a mount table: each read-write filesystem of a local block device, LVM's included, once per source
# device (a btrfs disk's second subvolume not again), in the order of the table, a mount point's escape read back. Catches a snap, a RAM
# disk, zram, a network block device, a CD, a read-only disk, a network or pseudo filesystem reported (a squashfs is always 100% full: a
# false critical on every host with a snap), a bind mount or a btrfs disk reported twice, or a line that does not parse failing the read.
def test_the_local_read_write_disks_of_the_mount_table_are_chosen() raises:
    assert_equal(
        ",".join(linux_mounts(String(BUILD_HOST))),
        "/,/boot/efi,/var/lib/js-agent,/data,/mnt/My Disk",
    )
    assert_equal(len(linux_mounts("")), 0)


def _mount_read(written: String) -> String:
    var mounts = linux_mounts("1 0 8:1 / " + written + " rw - ext4 /dev/sda1 rw\n")
    return mounts[0] if len(mounts) == 1 else "<" + String(len(mounts)) + " mounts>"


# Proves a mount point's escapes are read as the kernel writes them: an octal byte of three digits (a space, a tab, a backslash), and
# anything else, a backslash of fewer or other digits or of a value past a byte, as it is.
def test_a_mount_points_escapes_are_read_back() raises:
    var back = String("\\")
    assert_equal(_mount_read("/a\\040b"), "/a b")
    assert_equal(_mount_read("/a\\011b"), "/a" + chr(9) + "b")
    assert_equal(_mount_read("/a\\134b"), "/a" + back + "b")
    assert_equal(_mount_read("/a\\777b"), "/a\\777b")
    assert_equal(_mount_read("/a\\08b"), "/a\\08b")
    assert_equal(_mount_read("/a\\04"), "/a\\04")
    assert_equal(_mount_read("/a\\"), "/a\\")


# Proves the root filesystem is sent first and the others by mount point, each with its size and its available bytes as `statvfs` gives
# them, and that one `statvfs` cannot read, one it says is read-only and one of no size are left out.
def test_the_root_is_first_and_the_unreadable_read_only_and_empty_are_left_out() raises:
    var root = "/host"
    var stat = FakeStat()
    stat.know(root, "/", rw(100, 3))
    stat.know(root, "/boot/efi", rw(512, 500))
    stat.know(root, "/var/lib/js-agent", rw(1 << 40, 1 << 39))
    stat.know(root, "/mnt/ro", Usage(10, 0, True))
    stat.know(root, "/mnt/empty", rw(0, 0))
    var mounts: List[String] = ["/var/lib/js-agent", "/mnt/gone", "/mnt/ro", "/boot/efi", "/mnt/empty", "/"]
    assert_equal(
        show_filesystems(usage(root, mounts, stat)),
        "/=100/3,/boot/efi=512/500,/var/lib/js-agent=" + String(UInt64(1) << 40) + "/" + String(UInt64(1) << 39),
    )
    assert_equal(len(usage(root, List[String](), stat)), 0)


# Proves nine filesystems send eight, the root and the first seven others by mount point, and that a filesystem left out takes none of
# the eight places; a mount point over 32 bytes is cut to 32 on a character's boundary. Catches a health over its bound of 8 filesystems,
# which the coordinator refuses whole.
def test_nine_filesystems_send_eight_and_a_long_mount_point_is_cut() raises:
    var root = "/"
    var stat = FakeStat()
    var mounts = List[String]()
    for n in range(1, 9):
        mounts.append("/srv/disk" + String(n))
        stat.know(root, "/srv/disk" + String(n), rw(100, 50))
    mounts.append("/")
    stat.know(root, "/", rw(100, 50))
    mounts.append("/mnt/ro")
    stat.know(root, "/mnt/ro", Usage(1, 1, True))
    assert_equal(len(mounts), 10)
    var sent = usage(root, mounts, stat)
    assert_equal(len(sent), MAX_FILESYSTEMS)
    var names = List[String]()
    for i in range(len(sent)):
        names.append(sent[i].mount)
    assert_equal(
        ",".join(names),
        "/,/srv/disk1,/srv/disk2,/srv/disk3,/srv/disk4,/srv/disk5,/srv/disk6,/srv/disk7",
    )

    var long = "/" + repeat("d", MAX_MOUNT - 2) + "é"
    assert_equal(long.byte_length(), MAX_MOUNT + 1)
    var long_stat = FakeStat()
    long_stat.know(root, long, rw(1, 1))
    var one: List[String] = [long]
    var cut = usage(root, one, long_stat)
    assert_equal(cut[0].mount, "/" + repeat("d", MAX_MOUNT - 2))


# Proves the size is the blocks less those reserved for root, times the fragment size, so the percent used is `df`'s: an ext4 filesystem
# of 1000 blocks of 4096 bytes, 300 free of which 250 an unprivileged writer may write (50 reserved), is 950 blocks of size and 250
# available, 73% used where the blocks alone would say 75%; a filesystem that says more available than free has none reserved; and no
# product passes `u64::MAX`. Catches a size of all the blocks, which alerts an ext4 disk with its 5% reserve 5 points early, or the
# fragment size left out of either count.
def test_the_size_leaves_out_the_blocks_reserved_for_root() raises:
    var ext4 = Blocks(1000, 300, 250, 4096)
    assert_true(Usage.of(ext4, False) == Usage(950 * 4096, 250 * 4096, False))
    var unreserved = Blocks(1000, 250, 300, 4096)
    assert_equal(Usage.of(unreserved, True).size_bytes, UInt64(1000 * 4096))
    assert_true(Usage.of(unreserved, True).read_only)
    var most = UInt64(18446744073709551615)
    var huge = Blocks(most, most, most, 4096)
    assert_true(Usage.of(huge, False) == Usage(most, most, False))
    assert_true(Usage.of(Blocks(most, 0, 0, 0), False) == Usage(0, 0, False))
    assert_true(Usage.of(ext4, False) != Usage.of(ext4, True))
    assert_true(Blocks(1, 2, 3, 4) != Blocks(1, 2, 3, 5))
    assert_equal(String(Usage(1, 2, True)), "Usage { size_bytes: 1, available_bytes: 2, read_only: true }")


# Proves `statvfs` of a directory gives its filesystem's size and available bytes, read-write, and of a path that is not there gives
# none.
def test_statvfs_reads_a_filesystem_and_not_a_missing_path() raises:
    var dir = Scratch.new("filesystems-statvfs")
    var found = statvfs(dir.path)
    assert_true(Bool(found))
    var seen = found.value()
    assert_true(seen.size_bytes > 0, String(seen))
    assert_true(seen.available_bytes <= seen.size_bytes, String(seen))
    assert_false(seen.read_only)
    assert_false(Bool(statvfs(dir.join("missing"))))
    assert_true(Bool(SystemStatVfs().usage_of(dir.path)))
    _ = dir^


# Proves a Linux host's filesystems are read from its mount table under its root and by `statvfs`: a table naming the root of the
# scratch root gives that filesystem, as `statvfs` reads it; no table gives none.
def test_a_linux_hosts_filesystems_are_read_from_its_root() raises:
    var host = Scratch.new("filesystems-linux")
    assert_equal(len(read(PlatformKind.LINUX, host.path)), 0)
    put_text(join(host.path, MOUNTINFO), "22 1 259:2 / / rw,relatime - ext4 /dev/nvme0n1p2 rw\n")
    var kinds = List[PlatformKind]()
    kinds.append(PlatformKind.LINUX)
    kinds.append(PlatformKind.OPENRC)
    for i in range(len(kinds)):
        var found = read(kinds[i], host.path)
        assert_equal(len(found), 1)
        assert_equal(found[0].mount, "/")
        assert_equal(found[0].size_bytes, statvfs(host.path).value().size_bytes)
    _ = host^


# Proves a Mac's filesystems are its data volume, read under its root, whatever `/Volumes` holds; with no data volume, none.
def test_a_macs_filesystem_is_its_data_volume() raises:
    var host = Scratch.new("filesystems-mac")
    assert_equal(len(read(PlatformKind.MACOS, host.path)), 0, "no data volume")
    mkdir_p(join(host.path, DATA_VOLUME))
    mkdir_p(join(host.path, "Volumes/Share"))
    var found = read(PlatformKind.MACOS, host.path)
    assert_equal(len(found), 1)
    assert_equal(found[0].mount, DATA_VOLUME)
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
