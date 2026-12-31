# =============================================================================
# filesystems.mojo -- how full the host's local filesystems are, as the heartbeat's host health carries it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/filesystems.rs (`HostHealth.filesystems`, docs/design/host-health-alerts.md
# sections 3.1 and 5.1): for each filesystem, where it is mounted, the bytes an unprivileged writer has and those it may still
# write, as `statvfs` gives them (so the percent used is `df`'s: the blocks reserved for root are in neither). The daemon only
# reports; the coordinator judges a nearly full filesystem (`storage_failing`, never a hardware record, never a cordon).
#
# Which filesystems. The design names none, so the daemon reports those that hold its own state, the hosts' packages and the
# jobs' data, wherever a host mounts them, by reporting every one that could:
#
#   * Linux (`linux_mounts`, from `MOUNTINFO`): every filesystem of a local block device (its source a `/dev/` path, but no
#     `loop`, `ram`, `zram`, `nbd` or `sr` device) mounted read-write, once per source device (a bind mount of one already
#     listed, or another btrfs subvolume of it, is not listed again). No `tmpfs`, `overlay`, network or pseudo filesystem.
#   * macOS: the data volume alone (`DATA_VOLUME`).
#
# The root filesystem first, then the others by mount point; at most `MAX_FILESYSTEMS`, each mount point cut to `MAX_MOUNT`
# bytes. A filesystem `statvfs` cannot read, one it says is read-only and one of no size are left out, and so take no place of
# the eight. Nothing is written, and no program is run.
#
# Deviations from the Rust:
#   * `statvfs` is komira's `libc.path_calls.statvfs`, which gives byte counts and the fragment size and no mount flags: the
#     block counts are the bytes over the fragment size, and a filesystem's `read_only` is False (the table of
#     `linux_mounts` has left out every filesystem mounted `ro`; a filesystem only its superblock makes read-only is read as
#     writable, which `statvfs`'s flag would have left out).
#   * The `&dyn Fn(&Path) -> Option<Usage>` of `usage` is the trait `StatVfs`, whose one implementation here is `SystemStatVfs`;
#     a test gives it a table of its own.
#   * A mount point that is not UTF-8 after its escapes are read back is read lossily, as `String::from_utf8_lossy`.
# =============================================================================

from libc.path_calls import statvfs as _libc_statvfs

from hostkeeper_proto.host_health import FilesystemUse
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps._text import utf8_lossy

from hostkeeper_daemon_health.capacity_text import U64_MAX, lines, split_char
from hostkeeper_daemon_health.health_bounds import MAX_FILESYSTEMS, MAX_MOUNT, cut
from hostkeeper_daemon_health.health_state import byte_less
from hostkeeper_daemon_health.platform_kind import PlatformKind

comptime MOUNTINFO = "proc/self/mountinfo"
"""The kernel's table of this process's mounts, under the host's root."""

comptime DATA_VOLUME = "/System/Volumes/Data"
"""A Mac's data volume."""


def not_disks() -> List[String]:
    """The block devices, by the start of their name under `/dev/`, whose filesystems are not reported."""
    var out = List[String]()
    out.append("loop")
    out.append("ram")
    out.append("zram")
    out.append("nbd")
    out.append("sr")
    return out^


@fieldwise_init
struct Blocks(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The block counts of one filesystem, as `statvfs` gives them, each in fragments of `fragment_bytes`."""

    var total: UInt64
    """All its blocks (`f_blocks`)."""
    var free: UInt64
    """Its free blocks, those reserved for root among them (`f_bfree`)."""
    var available: UInt64
    """Its free blocks an unprivileged writer may write (`f_bavail`)."""
    var fragment_bytes: UInt64
    """The bytes of a block (`f_frsize`)."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.total == other.total
            and self.free == other.free
            and self.available == other.available
            and self.fragment_bytes == other.fragment_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, 0 when `b` is the larger."""
    if b > a:
        return 0
    return a - b


def _sat_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, the largest `u64` when the product passes it."""
    if b != 0 and a > U64_MAX // b:
        return U64_MAX
    return a * b


@fieldwise_init
struct Usage(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `statvfs` says of one filesystem."""

    var size_bytes: UInt64
    """The bytes an unprivileged writer has: its blocks less those only root may write (its free blocks less its available ones),
    times its fragment size."""
    var available_bytes: UInt64
    """Its blocks available to an unprivileged writer times its fragment size."""
    var read_only: Bool
    """Whether it is mounted read-only."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.size_bytes == other.size_bytes
            and self.available_bytes == other.available_bytes
            and self.read_only == other.read_only
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Usage { size_bytes: 1, available_bytes: 1, read_only: false }`."""
        writer.write(
            "Usage { size_bytes: ",
            self.size_bytes,
            ", available_bytes: ",
            self.available_bytes,
            ", read_only: ",
            "true" if self.read_only else "false",
            " }",
        )

    @staticmethod
    def of(blocks: Blocks, read_only: Bool) -> Usage:
        """The usage of a filesystem of `blocks`, read-only when `read_only`: its size is its blocks less those reserved for root
        (its free blocks less its available ones), so that the percent used of its available bytes is `df`'s. Each count
        saturates: a filesystem that says more available than free blocks has none reserved, and no product passes `u64::MAX`."""
        var reserved = _sat_sub(blocks.free, blocks.available)
        return Usage(
            _sat_mul(_sat_sub(blocks.total, reserved), blocks.fragment_bytes),
            _sat_mul(blocks.available, blocks.fragment_bytes),
            read_only,
        )


trait StatVfs(Copyable, Movable, Deinitable):
    """What reads one filesystem's usage."""

    def usage_of(self, path: String) -> Optional[Usage]:
        """The usage of the filesystem that holds `path`; none when it cannot be read."""
        ...


struct SystemStatVfs(StatVfs, Copyable, Movable):
    """`statvfs(3)` of a path, as `Usage.of` counts it."""

    def __init__(out self):
        pass

    def usage_of(self, path: String) -> Optional[Usage]:
        return statvfs(path)


def statvfs(path: String) -> Optional[Usage]:
    """`statvfs` of `path`, as `Usage.of` counts it; none when it fails."""
    try:
        var stat = _libc_statvfs(path)
        var fragment = UInt64(max(stat.block_size, 1))
        return Optional[Usage](
            Usage.of(
                Blocks(
                    UInt64(stat.total_bytes) // fragment,
                    UInt64(stat.free_bytes) // fragment,
                    UInt64(stat.available_bytes) // fragment,
                    fragment,
                ),
                False,
            )
        )
    except:
        return None


def linux_mounts(mountinfo: String) -> List[String]:
    """The mount points of `mountinfo` (the text of `MOUNTINFO`) the daemon reports (the module's doc), each source device once,
    in the order of the table. A line that does not parse is passed over."""
    var devices = List[String]()
    var mounts = List[String]()
    var skip = not_disks()
    var rows = lines(mountinfo)
    for r in range(len(rows)):
        var line = rows[r].copy()
        var cut_at = line.find(" - ").or_else(-1)
        if cut_at < 0:
            continue
        var left = split_char(String(line[byte=:cut_at]), UInt8(ord(" ")))
        var right = split_char(String(line[byte = cut_at + 3 :]), UInt8(ord(" ")))
        if len(left) < 6 or len(right) < 2:
            continue
        var source = right[1].copy()
        if not source.startswith("/dev/"):
            continue
        var name = String(source[byte=5:])
        var excluded = False
        for k in range(len(skip)):
            if name.startswith(skip[k]):
                excluded = True
        if excluded:
            continue
        var options = split_char(left[5], UInt8(ord(",")))
        var read_only = False
        for k in range(len(options)):
            if options[k] == "ro":
                read_only = True
        if read_only:
            continue
        var seen = False
        for k in range(len(devices)):
            if devices[k] == source:
                seen = True
        if seen:
            continue
        devices.append(source^)
        mounts.append(_unescape(left[4]))
    return mounts^


def _unescape(text: String) -> String:
    """A mount point of the mount table with its escapes (`\\040` for a space, `\\011` a tab, `\\012` a newline, `\\134` a
    backslash: an octal byte) read back."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i < len(bytes):
        var value = 0
        var octal = False
        if bytes[i] == UInt8(ord("\\")) and i + 4 <= len(bytes):
            octal = True
            for k in range(1, 4):
                if bytes[i + k] < UInt8(ord("0")) or bytes[i + k] > UInt8(ord("7")):
                    octal = False
                else:
                    value = value * 8 + Int(bytes[i + k] - UInt8(ord("0")))
            if value > 255:
                octal = False
        if octal:
            out.append(UInt8(value))
            i += 4
        else:
            out.append(bytes[i])
            i += 1
    return utf8_lossy(Span(out))


def _relative(mount: String) -> String:
    """`mount` without the slashes at its start (`trim_start_matches('/')`)."""
    var bytes = mount.as_bytes()
    var start = 0
    while start < len(bytes) and bytes[start] == UInt8(ord("/")):
        start += 1
    return String(mount[byte=start:])


def _before(a: String, b: String) -> Bool:
    """Whether the mount point `a` is reported before `b`: the root first, then by bytes."""
    if (a == "/") != (b == "/"):
        return a == "/"
    return byte_less(a, b)


def usage[S: StatVfs](root: String, mounts: List[String], stat: S) -> List[FilesystemUse]:
    """How full each of `mounts` is under the host's root `root`, by `stat`: the root filesystem first, then the others by mount
    point, those `stat` cannot read, read-only or of no size left out, at most `MAX_FILESYSTEMS`, each mount point cut to
    `MAX_MOUNT` bytes."""
    var order = List[String]()
    for i in range(len(mounts)):
        var at = len(order)
        while at > 0 and _before(mounts[i], order[at - 1]):
            at -= 1
        order.insert(at, mounts[i].copy())
    var out = List[FilesystemUse]()
    for i in range(len(order)):
        if len(out) >= MAX_FILESYSTEMS:
            break
        var found = stat.usage_of(join(root, _relative(order[i])))
        if not found:
            continue
        var seen = found.value()
        if not seen.read_only and seen.size_bytes > 0:
            out.append(FilesystemUse(cut(order[i], MAX_MOUNT), seen.size_bytes, seen.available_bytes))
    return out^


def read(kind: PlatformKind, root: String) -> List[FilesystemUse]:
    """How full the filesystems of a host of `kind` whose root is `root` are (the module's doc), by `statvfs`; none when its
    mounts cannot be read."""
    var mounts = List[String]()
    if kind == PlatformKind.MACOS:
        mounts.append(String(DATA_VOLUME))
    else:
        try:
            mounts = linux_mounts(read_text(join(root, MOUNTINFO)))
        except:
            pass
    return usage(root, mounts, SystemStatVfs())
