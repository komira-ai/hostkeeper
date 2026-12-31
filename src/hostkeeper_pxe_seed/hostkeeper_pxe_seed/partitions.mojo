# =============================================================================
# partitions.mojo -- the partitions a seed makes on the install disk beside root
# (`--extra-partition`, repeatable).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/partitions.rs. Each is checked once
# when it is made, so the seed cannot fail: a node's own file systems, such as
# tierstore's cache, which is an xfs partition of the node's SSD and not a loop
# image on root.
#
# One value is `<GPT label>:<size>:<file system>:<mount point>[:<mount options>]`,
# such as `tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime`:
#
#   * the GPT partition name, 1 to 36 of `A-Za-z0-9._-` starting with a letter or
#     a digit;
#   * the size, `<n>MiB` or `<n>GiB` with `n` from 1 and no leading 0;
#   * the file system, `xfs` or `ext4`;
#   * the mount point, an absolute path of components of `A-Za-z0-9._-` (none `.`
#     or `..`), at most 255 bytes, not `/` and not `/boot` or below it, which the
#     layout's own partitions use;
#   * the mount options, when given, a comma-separated list of `A-Za-z0-9._=-`
#     words, at most 255 bytes; without them the mount takes the installer's
#     default.
#
# `ExtraPartitions` holds the values of one run, in the order given, which is
# their order on the disk: at most `MAX_EXTRA_PARTITIONS`, no label and no mount
# point twice.
# =============================================================================

from hostkeeper_pxe_seed._text import all_word_bytes, is_alnum, parse_u64, same_optional, slice, split, tail

comptime MAX_EXTRA_PARTITIONS: Int = 16
"""The most extra partitions one seed makes."""

comptime MAX_PARTITION_LABEL: Int = 36
"""The longest GPT partition name, in characters: GPT's own limit."""

comptime MAX_MOUNT_POINT: Int = 255
"""The longest mount point, in bytes."""

comptime MAX_MOUNT_OPTIONS: Int = 255
"""The longest list of mount options, in bytes."""

comptime _MIB: UInt64 = 1 << 20
"""Bytes in a MiB."""

comptime _GIB: UInt64 = 1 << 30
"""Bytes in a GiB."""


struct Filesystem(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The file system of an extra partition."""

    var _index: Int

    comptime XFS = Filesystem(0)
    """`xfs`."""
    comptime EXT4 = Filesystem(1)
    """`ext4`."""

    def __init__(out self, index: Int):
        self._index = index

    def as_str(self) -> String:
        """The spelling of the flag and of the installer's `fstype`: `xfs` or `ext4`."""
        if self == Self.XFS:
            return String("xfs")
        return String("ext4")

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct ExtraPartitionError(Copyable, Equatable, Movable, Writable):
    """Why an `--extra-partition` value was refused."""

    comptime FORM: Int = 0
    """The value is not `<GPT label>:<size>:<file system>:<mount point>[:<mount options>]`."""
    comptime LABEL: Int = 1
    """The GPT label is not 1 to 36 of `A-Za-z0-9._-`, starting with a letter or a digit."""
    comptime SIZE: Int = 2
    """The size is not `<n>MiB` or `<n>GiB`, with n from 1 and no leading 0."""
    comptime FILESYSTEM: Int = 3
    """The file system is not xfs or ext4."""
    comptime MOUNT_POINT: Int = 4
    """The mount point is not an absolute path of at most 255 bytes, other than /, of plain components."""
    comptime BOOT: Int = 5
    """The mount point is /boot or below it (`mount_point`)."""
    comptime OPTIONS: Int = 6
    """The mount options are not a comma-separated list of `A-Za-z0-9._=-` words of at most 255 bytes."""

    var kind: Int
    """Which refusal this is."""
    var mount_point: String
    """For `BOOT`: the mount point."""

    def __init__(out self, kind: Int, mount_point: String = String()):
        self.kind = kind
        self.mount_point = mount_point.copy()

    @staticmethod
    def boot(mount_point: String) -> Self:
        """The refusal of the mount point `mount_point`, which is `/boot` or below it."""
        return Self(Self.BOOT, mount_point)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.mount_point == other.mount_point

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FORM:
            writer.write("--extra-partition is not <GPT label>:<size>:<file system>:<mount point>[:<mount options>]")
        elif self.kind == Self.LABEL:
            writer.write(
                "--extra-partition's GPT label is not 1 to 36 of A-Za-z0-9._-, starting with a letter or a digit"
            )
        elif self.kind == Self.SIZE:
            writer.write("--extra-partition's size is not <n>MiB or <n>GiB, with n from 1 and no leading 0")
        elif self.kind == Self.FILESYSTEM:
            writer.write("--extra-partition's file system is not xfs or ext4")
        elif self.kind == Self.MOUNT_POINT:
            writer.write(
                "--extra-partition's mount point is not an absolute path of at most 255 bytes, other than /, whose components are A-Za-z0-9._- and none . or .."
            )
        elif self.kind == Self.BOOT:
            writer.write(
                "--extra-partition's mount point ",
                self.mount_point,
                " is /boot or below it, which the layout's own partitions use",
            )
        else:
            writer.write(
                "--extra-partition's mount options are not a comma-separated list of A-Za-z0-9._=- words of at most 255 bytes"
            )


def _is_label(text: String) -> Bool:
    """Whether `text` is a GPT label this package writes."""
    var size = text.byte_length()
    return size >= 1 and size <= MAX_PARTITION_LABEL and all_word_bytes(text, "._-") and is_alnum(Int(text.as_bytes()[0]))


def _size_bytes(text: String) -> Optional[UInt64]:
    """The bytes of a size `<n>MiB` or `<n>GiB`; nothing for any other text, and for one whose bytes do not fit in 64
    bits."""
    var number = String()
    var unit = _MIB
    var cut = text.byte_length() - 3
    if text.endswith("MiB"):
        number = slice(text, 0, cut)
    elif text.endswith("GiB"):
        number = slice(text, 0, cut)
        unit = _GIB
    else:
        return Optional[UInt64]()
    var bytes = number.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) < 48 or Int(bytes[i]) > 57:
            return Optional[UInt64]()
    if number.byte_length() == 0 or number.startswith("0"):
        return Optional[UInt64]()
    var count = parse_u64(number)
    if not count:
        return Optional[UInt64]()
    var value = count.value()
    # `checked_mul`: the product must fit in 64 bits.
    if value > UInt64.MAX // unit:
        return Optional[UInt64]()
    return Optional[UInt64](value * unit)


def _is_mount_point(text: String) -> Bool:
    """Whether `text` is a mount point this package writes, `/boot` and below it aside."""
    if not text.startswith("/"):
        return False
    var rest = tail(text, 1)
    if text.byte_length() > MAX_MOUNT_POINT or rest.byte_length() == 0:
        return False
    var parts = split(rest, 47)
    for i in range(len(parts)):
        var part = parts[i].copy()
        if part.byte_length() == 0 or part == "." or part == ".." or not all_word_bytes(part, "._-"):
            return False
    return True


def _is_mount_options(text: String) -> Bool:
    """Whether `text` is a list of mount options this package writes."""
    if text.byte_length() > MAX_MOUNT_OPTIONS:
        return False
    var options = split(text, 44)
    for i in range(len(options)):
        if options[i].byte_length() == 0 or not all_word_bytes(options[i], "._=-"):
            return False
    return True


struct ExtraPartition(Copyable, Equatable, Movable, Writable):
    """One partition of the install disk beside root, as `ExtraPartition.parse` reads it."""

    var _label: String
    var _size_bytes: UInt64
    var _filesystem: Filesystem
    var _mount_point: String
    var _mount_options: Optional[String]

    def __init__(
        out self,
        *,
        _checked_label: String,
        _checked_size_bytes: UInt64,
        _checked_filesystem: Filesystem,
        _checked_mount_point: String,
        _checked_mount_options: Optional[String],
    ):
        """For `parse` alone, with fields that keep the rules."""
        self._label = _checked_label.copy()
        self._size_bytes = _checked_size_bytes
        self._filesystem = _checked_filesystem
        self._mount_point = _checked_mount_point.copy()
        self._mount_options = _checked_mount_options.copy()

    @staticmethod
    def parse(text: String) raises ExtraPartitionError -> ExtraPartition:
        """The value of `--extra-partition`, as the module says."""
        var fields = split(text, 58)
        if len(fields) != 4 and len(fields) != 5:
            raise ExtraPartitionError(ExtraPartitionError.FORM)
        var label = fields[0].copy()
        var size = fields[1].copy()
        var filesystem_text = fields[2].copy()
        var mount_point = fields[3].copy()
        var options = Optional[String]()
        if len(fields) == 5:
            options = Optional[String](fields[4].copy())
        if not _is_label(label):
            raise ExtraPartitionError(ExtraPartitionError.LABEL)
        var bytes = _size_bytes(size)
        if not bytes:
            raise ExtraPartitionError(ExtraPartitionError.SIZE)
        var filesystem = Filesystem.XFS
        if filesystem_text == "xfs":
            filesystem = Filesystem.XFS
        elif filesystem_text == "ext4":
            filesystem = Filesystem.EXT4
        else:
            raise ExtraPartitionError(ExtraPartitionError.FILESYSTEM)
        if not _is_mount_point(mount_point):
            raise ExtraPartitionError(ExtraPartitionError.MOUNT_POINT)
        if mount_point == "/boot" or mount_point.startswith("/boot/"):
            raise ExtraPartitionError.boot(mount_point)
        if options and not _is_mount_options(options.value()):
            raise ExtraPartitionError(ExtraPartitionError.OPTIONS)
        return ExtraPartition(
            _checked_label=label,
            _checked_size_bytes=bytes.value(),
            _checked_filesystem=filesystem,
            _checked_mount_point=mount_point,
            _checked_mount_options=options,
        )

    def label(self) -> String:
        """The GPT partition name."""
        return self._label.copy()

    def size_bytes(self) -> UInt64:
        """The size, in bytes: a whole number of MiB."""
        return self._size_bytes

    def filesystem(self) -> Filesystem:
        """The file system."""
        return self._filesystem

    def mount_point(self) -> String:
        """The mount point."""
        return self._mount_point.copy()

    def mount_options(self) -> Optional[String]:
        """The mount options, when given."""
        return self._mount_options.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._label == other._label
            and self._size_bytes == other._size_bytes
            and self._filesystem == other._filesystem
            and self._mount_point == other._mount_point
            and same_optional(self._mount_options, other._mount_options)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._label, ":", self._size_bytes, ":", self._filesystem, ":", self._mount_point)
        if self._mount_options:
            writer.write(":", self._mount_options.value())


struct ExtraPartitionsError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the extra partitions of a run were refused."""

    comptime TOO_MANY: Int = 0
    """More than `MAX_EXTRA_PARTITIONS` (`count`)."""
    comptime DUPLICATE_LABEL: Int = 1
    """Two partitions of one GPT label (`text`)."""
    comptime DUPLICATE_MOUNT_POINT: Int = 2
    """Two partitions of one mount point (`text`)."""

    var kind: Int
    """Which refusal this is."""
    var count: Int
    """For `TOO_MANY`: how many partitions were given."""
    var text: String
    """For `DUPLICATE_LABEL`: the label; for `DUPLICATE_MOUNT_POINT`: the mount point."""

    def __init__(out self, kind: Int, count: Int, text: String):
        self.kind = kind
        self.count = count
        self.text = text.copy()

    @staticmethod
    def too_many(count: Int) -> Self:
        """The refusal of `count` partitions."""
        return Self(Self.TOO_MANY, count, String())

    @staticmethod
    def duplicate_label(label: String) -> Self:
        """The refusal of the GPT label `label`, given twice."""
        return Self(Self.DUPLICATE_LABEL, 0, label)

    @staticmethod
    def duplicate_mount_point(mount_point: String) -> Self:
        """The refusal of the mount point `mount_point`, given twice."""
        return Self(Self.DUPLICATE_MOUNT_POINT, 0, mount_point)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write("--extra-partition is given ", self.count, " times, over ", MAX_EXTRA_PARTITIONS)
        elif self.kind == Self.DUPLICATE_LABEL:
            writer.write("--extra-partition's GPT label ", self.text, " is given twice")
        else:
            writer.write("--extra-partition's mount point ", self.text, " is given twice")


struct ExtraPartitions(Copyable, Equatable, Movable):
    """The extra partitions of a run, in the order given: none by default, and then the seed's layout is the installer's
    `direct`, as without this input."""

    var _partitions: List[ExtraPartition]

    def __init__(out self):
        """No partition."""
        self._partitions = List[ExtraPartition]()

    def __init__(out self, *, _checked: List[ExtraPartition]):
        """For `new` alone, with partitions that keep the rules."""
        self._partitions = _checked.copy()

    @staticmethod
    def new(partitions: List[ExtraPartition]) raises ExtraPartitionsError -> ExtraPartitions:
        """`partitions`, in their order, once there are at most `MAX_EXTRA_PARTITIONS` and no two share a GPT label or a
        mount point."""
        if len(partitions) > MAX_EXTRA_PARTITIONS:
            raise ExtraPartitionsError.too_many(len(partitions))
        for index in range(len(partitions)):
            var label = partitions[index].label()
            var mount_point = partitions[index].mount_point()
            for earlier in range(index):
                if partitions[earlier].label() == label:
                    raise ExtraPartitionsError.duplicate_label(label)
            for earlier in range(index):
                if partitions[earlier].mount_point() == mount_point:
                    raise ExtraPartitionsError.duplicate_mount_point(mount_point)
        return ExtraPartitions(_checked=partitions)

    def partitions(self) -> List[ExtraPartition]:
        """The partitions, in their order on the disk."""
        return self._partitions.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._partitions == other._partitions

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
