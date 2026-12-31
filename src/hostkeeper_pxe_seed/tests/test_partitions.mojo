# =============================================================================
# test_partitions.mojo -- `--extra-partition`: each part of the grammar at its
# bounds, every refusal by its exact message, and the checks of a run's
# partitions as a whole (count, GPT label and mount point given twice).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/partitions.rs (each_field_of_an_extra_partition_is_read,
# the_bounds_of_each_field_are_accepted, each_refusal_says_which_field_is_wrong,
# a_runs_partitions_are_checked_as_a_whole).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config import debug_str
from hostkeeper_pxe_seed.partitions import (
    ExtraPartition,
    ExtraPartitionError,
    ExtraPartitions,
    ExtraPartitionsError,
    Filesystem,
    MAX_EXTRA_PARTITIONS,
)
from hostkeeper_pxe_seed.rig import repeat

comptime _GIB: UInt64 = 1 << 30
comptime _MIB: UInt64 = 1 << 20


def _parse(text: String) raises -> ExtraPartition:
    """The partition `ExtraPartition.parse` reads from `text`."""
    return ExtraPartition.parse(text)


def _error(text: String) raises -> ExtraPartitionError:
    """The refusal `ExtraPartition.parse` gives `text`; raises when it is accepted."""
    try:
        _ = ExtraPartition.parse(text)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(text)))


def test_each_field_of_an_extra_partition_is_read() raises:
    """Proves each field of a partition is read into its own accessor, with and without mount options. Catches a field read into another one, a size in decimal units or off by a unit, options lost or invented, or a file system written as the other."""
    var cache = _parse("tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime")
    assert_equal(cache.label(), "tierstore-cache")
    assert_true(cache.size_bytes() == 220 * _GIB)
    assert_true(cache.filesystem() == Filesystem.XFS)
    assert_equal(cache.mount_point(), "/var/lib/tierstore-cache")
    assert_equal(cache.mount_options().value(), "noatime")
    var data = _parse("data_1.b:512MiB:ext4:/srv/data")
    assert_equal(data.label(), "data_1.b")
    assert_true(data.size_bytes() == 512 * _MIB)
    assert_true(data.filesystem() == Filesystem.EXT4)
    assert_equal(data.mount_point(), "/srv/data")
    assert_true(not data.mount_options())
    assert_equal(
        _parse("x:1MiB:xfs:/x:noatime,logbsize=256k,nodiscard").mount_options().value(),
        "noatime,logbsize=256k,nodiscard",
    )
    assert_equal(Filesystem.XFS.as_str(), "xfs")
    assert_equal(Filesystem.EXT4.as_str(), "ext4")


def test_the_bounds_of_each_field_are_accepted() raises:
    """Proves a 36-character label, the smallest size, the largest size whose bytes fit in 64 bits, a mount point of 255 bytes, options of 255 bytes, and `/boot` as a prefix of a longer component are accepted. Catches a limit one short of its bound, and a `/boot` check that refuses `/bootstrap`."""
    var label = repeat("a", 36)
    assert_equal(_parse(String(label, ":1MiB:xfs:/a")).label(), label)
    assert_true(_parse("a:1MiB:xfs:/a").size_bytes() == _MIB)
    assert_true(_parse("a:1GiB:xfs:/a").size_bytes() == _GIB)
    # 2^34 - 1 GiB is 2^64 - 2^30 bytes, the most GiB that fit.
    assert_true(_parse("a:17179869183GiB:xfs:/a").size_bytes() == UInt64(17179869183) * _GIB)
    var mount = String("/", repeat("m", 254))
    assert_equal(_parse(String("a:1MiB:xfs:", mount)).mount_point(), mount)
    var options = repeat("o", 255)
    assert_equal(_parse(String("a:1MiB:xfs:/a:", options)).mount_options().value(), options)
    assert_equal(_parse("a:1MiB:xfs:/bootstrap").mount_point(), "/bootstrap")
    assert_equal(_parse("a:1MiB:xfs:/srv/boot").mount_point(), "/srv/boot")


def _expect(text: String, why: String) raises:
    """That `ExtraPartition.parse` refuses `text` with the message `why`."""
    assert_equal(String(_error(text)), why, debug_str(text))


def test_each_refusal_says_which_field_is_wrong() raises:
    """Proves every refusal names the field that is wrong, by its exact message: too few or too many fields; a label that is empty, too long, starts with a dot or a dash, or holds a space or a slash; a size of 0, with a leading 0, in decimal units, with no unit, with no number, signed, fractional, spaced, or whose bytes overflow 64 bits; a file system other than xfs and ext4, by case too; a mount point that is `/`, relative, with an empty, `.` or `..` component, a trailing slash, a space, or over 255 bytes; `/boot` and below it; and options that are empty, have an empty item, hold a space, or are over 255 bytes. Catches a value that would put a partition where the installer cannot make it, a mount over the EFI system partition, or an option that breaks the installed system's fstab."""
    var form = "--extra-partition is not <GPT label>:<size>:<file system>:<mount point>[:<mount options>]"
    var label = "--extra-partition's GPT label is not 1 to 36 of A-Za-z0-9._-, starting with a letter or a digit"
    var size = "--extra-partition's size is not <n>MiB or <n>GiB, with n from 1 and no leading 0"
    var filesystem = "--extra-partition's file system is not xfs or ext4"
    var mount = "--extra-partition's mount point is not an absolute path of at most 255 bytes, other than /, whose components are A-Za-z0-9._- and none . or .."
    var options = "--extra-partition's mount options are not a comma-separated list of A-Za-z0-9._=- words of at most 255 bytes"
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.FORM)), form)
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.LABEL)), label)
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.SIZE)), size)
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.FILESYSTEM)), filesystem)
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.MOUNT_POINT)), mount)
    assert_equal(String(ExtraPartitionError(ExtraPartitionError.OPTIONS)), options)
    var form_cases = List[String]()
    form_cases.append(String())
    form_cases.append("a:1MiB:xfs")
    form_cases.append("a:1MiB:xfs:/a:noatime:x")
    for i in range(len(form_cases)):
        _expect(form_cases[i], form)
    var label_cases = List[String]()
    label_cases.append(":1MiB:xfs:/a")
    label_cases.append(String(repeat("a", 37), ":1MiB:xfs:/a"))
    label_cases.append(".a:1MiB:xfs:/a")
    label_cases.append("-a:1MiB:xfs:/a")
    label_cases.append("a b:1MiB:xfs:/a")
    label_cases.append("a/b:1MiB:xfs:/a")
    for i in range(len(label_cases)):
        _expect(label_cases[i], label)
    var size_cases = List[String]()
    size_cases.append("a:0GiB:xfs:/a")
    size_cases.append("a:0MiB:xfs:/a")
    size_cases.append("a:01GiB:xfs:/a")
    size_cases.append("a:1GB:xfs:/a")
    size_cases.append("a:1G:xfs:/a")
    size_cases.append("a:1:xfs:/a")
    size_cases.append("a:GiB:xfs:/a")
    size_cases.append("a:-1GiB:xfs:/a")
    size_cases.append("a:+1GiB:xfs:/a")
    size_cases.append("a:1.5GiB:xfs:/a")
    size_cases.append("a:1 GiB:xfs:/a")
    size_cases.append("a:17179869184GiB:xfs:/a")
    size_cases.append("a:99999999999999999999MiB:xfs:/a")
    for i in range(len(size_cases)):
        _expect(size_cases[i], size)
    var filesystem_cases = List[String]()
    filesystem_cases.append("a:1GiB:btrfs:/a")
    filesystem_cases.append("a:1GiB:XFS:/a")
    filesystem_cases.append("a:1GiB::/a")
    for i in range(len(filesystem_cases)):
        _expect(filesystem_cases[i], filesystem)
    var mount_cases = List[String]()
    mount_cases.append("a:1GiB:xfs:/")
    mount_cases.append("a:1GiB:xfs:")
    mount_cases.append("a:1GiB:xfs:srv/a")
    mount_cases.append("a:1GiB:xfs:/a//b")
    mount_cases.append("a:1GiB:xfs:/a/")
    mount_cases.append("a:1GiB:xfs:/a/./b")
    mount_cases.append("a:1GiB:xfs:/a/../b")
    mount_cases.append("a:1GiB:xfs:/..")
    mount_cases.append("a:1GiB:xfs:/a b")
    mount_cases.append(String("a:1MiB:xfs:/", repeat("m", 255)))
    for i in range(len(mount_cases)):
        _expect(mount_cases[i], mount)
    var options_cases = List[String]()
    options_cases.append("a:1GiB:xfs:/a:")
    options_cases.append("a:1GiB:xfs:/a:noatime,,nodiscard")
    options_cases.append("a:1GiB:xfs:/a:,noatime")
    options_cases.append("a:1GiB:xfs:/a:noatime,")
    options_cases.append("a:1GiB:xfs:/a:no atime")
    options_cases.append('a:1GiB:xfs:/a:context="x"')
    options_cases.append(String("a:1MiB:xfs:/a:", repeat("o", 256)))
    for i in range(len(options_cases)):
        _expect(options_cases[i], options)
    var boots = List[String]()
    boots.append("/boot")
    boots.append("/boot/efi")
    boots.append("/boot/x/y")
    for i in range(len(boots)):
        var refused = _error(String("a:1GiB:xfs:", boots[i]))
        assert_true(refused == ExtraPartitionError.boot(boots[i]), boots[i])
        assert_equal(
            String(ExtraPartitionError.boot(boots[i])),
            String(
                "--extra-partition's mount point ",
                boots[i],
                " is /boot or below it, which the layout's own partitions use",
            ),
        )


def _many(count: Int) raises -> List[ExtraPartition]:
    """`count` partitions of distinct labels and mount points."""
    var out = List[ExtraPartition]()
    for n in range(count):
        out.append(_parse(String("p", n, ":1GiB:xfs:/p", n)))
    return out^


def _partitions_error(partitions: List[ExtraPartition]) raises -> ExtraPartitionsError:
    """The refusal `ExtraPartitions.new(...)` gives `partitions`; raises when they are accepted."""
    try:
        _ = ExtraPartitions.new(partitions)
    except e:
        return e.copy()
    raise Error("accepted")


def test_a_runs_partitions_are_checked_as_a_whole() raises:
    """Proves a run's partitions keep their order, none and up to the limit are accepted, and over the limit, a GPT label given twice and a mount point given twice are refused with their exact messages. Catches partitions reordered on the disk, a limit one off, and two partitions the installer would refuse (one label) or mount over each other (one mount point)."""
    assert_true(ExtraPartitions.new(List[ExtraPartition]()) == ExtraPartitions())
    assert_equal(len(ExtraPartitions().partitions()), 0)
    var most = ExtraPartitions.new(_many(MAX_EXTRA_PARTITIONS)).partitions()
    assert_equal(len(most), 16)
    for n in range(MAX_EXTRA_PARTITIONS):
        assert_equal(most[n].label(), String("p", n))
    var refused = _partitions_error(_many(MAX_EXTRA_PARTITIONS + 1))
    assert_true(refused == ExtraPartitionsError.too_many(17))
    assert_equal(String(refused), "--extra-partition is given 17 times, over 16")
    var labels = List[ExtraPartition]()
    labels.append(_parse("cache:1GiB:xfs:/a"))
    labels.append(_parse("hot:1GiB:xfs:/b"))
    labels.append(_parse("cache:1GiB:xfs:/c"))
    assert_equal(String(_partitions_error(labels)), "--extra-partition's GPT label cache is given twice")
    var mounts = List[ExtraPartition]()
    mounts.append(_parse("a:1GiB:xfs:/srv/a"))
    mounts.append(_parse("b:1GiB:ext4:/srv/a"))
    assert_equal(String(_partitions_error(mounts)), "--extra-partition's mount point /srv/a is given twice")
    # The label is judged before the mount point, over every earlier partition.
    var both = List[ExtraPartition]()
    both.append(_parse("a:1GiB:xfs:/srv/a"))
    both.append(_parse("b:1GiB:xfs:/srv/b"))
    both.append(_parse("b:1GiB:xfs:/srv/a"))
    assert_true(_partitions_error(both) == ExtraPartitionsError.duplicate_label("b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
