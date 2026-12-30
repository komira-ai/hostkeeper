# =============================================================================
# placer.mojo -- the placer: what the daemon keeps of the host's `current` and `previous` links and of `placed.json`, and
# the service manager's reload.
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/placer.rs (its `PlacedLock` is in `lock`, and what `archive.rs` adds to `Placer`
# is free functions in `archive`).
#
# `Placer.switch_current` sets `previous` first, `current` second, each a link made under a temporary name and renamed over the
# old one (`set_link`); `Placer.reload` runs `daemon-reload` under the lock; `Placer.lock` is the lock every writer of
# `placed.json` holds around its read and write.
#
# `placed.json` is read and written, and `daemon-reload` run, under a short lock of its own (`<state dir>/placed.lock`, design
# section 8.7); the caller holds the service lock around the whole sequence. Temporary names are `.hk~<owner>~tmp`, `<owner>`
# being the service (or `placed.json`), or a hash of a long service name (`temporary_name`): `~` is outside the path grammar,
# so no placed path has such a name, and the name stays short whatever the length of the link's own name.
#
# A `Placer[F, U]` is over a filesystem `F` and a unit control `U`, both handles: it holds copies, which share what the ones
# the caller keeps hold. A lock is a value that lives to its last use: a function that holds one across a call ends with
# `_ = lock^`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version, is_version

from libc.owned_fd import OwnedFd

from hostkeeper_placed._sys import IoError, join, open_lock, try_lock
from hostkeeper_placed.error import Owner, PlacedError
from hostkeeper_placed.fs import FileKind, Fs
from hostkeeper_placed.lock import PlacedLock
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.store import Store
from hostkeeper_placed.unit_control import UnitControl

comptime TEMPORARY_PREFIX = ".hk~"
"""The prefix of every temporary name this crate writes."""
comptime TEMPORARY_SUFFIX = "~tmp"
"""The suffix of every temporary name this crate writes."""
comptime MAX_SPELLED_OWNER: Int = 64
"""The longest owner a temporary name spells out; a longer one is named by its hash."""


def _fnv1a(bytes: Span[UInt8, _]) -> UInt64:
    """The 64-bit FNV-1a hash of `bytes`."""
    var hash = UInt64(0xCBF29CE484222325)
    for byte in bytes:
        hash = (hash ^ UInt64(byte)) * UInt64(0x100000001B3)
    return hash


def _hex16(value: UInt64) -> String:
    """`value` as 16 lowercase hexadecimal digits."""
    var digits = String("0123456789abcdef")
    var out = String()
    for shift in range(15, -1, -1):
        var digit = Int((value >> UInt64(shift * 4)) & UInt64(15))
        out += String(digits[byte=digit : digit + 1])
    return out^


def temporary_name(owner: String) -> String:
    """The temporary name the links of `owner` are made under, in the directory of each: `.hk~<owner>~tmp` for an owner of at
    most `MAX_SPELLED_OWNER` bytes, else `.hk~#<16 hex digits of its hash>~tmp`, so that the name stays far below a path
    component's 255 bytes whatever the length of a service name. `#` is in no service name, so the two forms never meet."""
    if owner.byte_length() <= MAX_SPELLED_OWNER:
        return TEMPORARY_PREFIX + owner + TEMPORARY_SUFFIX
    return TEMPORARY_PREFIX + "#" + _hex16(_fnv1a(owner.as_bytes())) + TEMPORARY_SUFFIX


def is_temporary(name: String) -> Bool:
    """Whether `name` is a temporary name this crate writes."""
    return name.startswith(TEMPORARY_PREFIX) and name.endswith(TEMPORARY_SUFFIX)


def set_link[F: Fs](fs: F, dir: String, name: String, target: String, owner: String) raises PlacedError:
    """Points the link `<dir>/<name>` at `target`: a link made under the temporary name of `owner`, renamed over the old one,
    and an `fsync` of `dir`. A temporary link a crash left is replaced. A crash leaves either link whole."""
    var tmp = join(dir, temporary_name(owner))
    var left: Optional[FileKind]
    try:
        left = fs.kind(tmp)
    except e:
        raise PlacedError.io("inspect", tmp, e)
    if left:
        try:
            fs.remove_file(tmp)
        except e:
            raise PlacedError.io("remove", tmp, e)
    try:
        fs.symlink(target, tmp)
    except e:
        raise PlacedError.io("link", tmp, e)
    try:
        fs.rename(tmp, join(dir, name))
    except e:
        raise PlacedError.io("rename", tmp, e)
    try:
        fs.sync_dir(dir)
    except e:
        raise PlacedError.io("fsync", dir, e)


def occupant[F: Fs](fs: F, path: String) raises PlacedError -> Optional[Owner]:
    """What is at `path` on disk, as the `Owner` a conflict would name: `None` when nothing is."""
    var kind: Optional[FileKind]
    try:
        kind = fs.kind(path)
    except e:
        raise PlacedError.io("inspect", path, e)
    if not kind:
        return None
    if kind.value() == FileKind.SYMLINK:
        try:
            return Optional[Owner](Owner.link(fs.read_link(path)))
        except e:
            raise PlacedError.io("read the link", path, e)
    if kind.value() == FileKind.FILE:
        return Optional[Owner](Owner.file())
    if kind.value() == FileKind.DIR:
        return Optional[Owner](Owner.directory())
    return Optional[Owner](Owner.other())


struct Placer[F: Fs, U: UnitControl](Copyable, Movable):
    """The links and the record of one host."""

    var _roots: Roots
    var _fs: Self.F
    var _units: Self.U

    def __init__(out self, roots: Roots, fs: Self.F, units: Self.U):
        """Works under `roots`, reading and writing through `fs`, and asking `units` for reloads."""
        self._roots = roots.copy()
        self._fs = fs.copy()
        self._units = units.copy()

    @staticmethod
    def new(roots: Roots, fs: Self.F, units: Self.U) -> Self:
        """Works under `roots`, reading and writing through `fs`, and asking `units` for reloads."""
        return Self(roots, fs, units)

    def roots(self) -> Roots:
        """The directories this placer works under."""
        return self._roots.copy()

    def fs(self) -> Self.F:
        """The filesystem this placer reads and writes through (a handle)."""
        return self._fs.copy()

    def reload_units(self) raises PlacedError:
        """`daemon-reload` through the unit control, without the lock: the caller holds it."""
        try:
            self._units.daemon_reload()
        except e:
            raise PlacedError.units(e)

    def store(self) -> Store[Self.F]:
        """`placed.json` of this host."""
        return Store[Self.F](self._fs, self._roots.state_dir())

    def lock(self) raises PlacedError -> PlacedLock:
        """Takes the lock of `placed.json` (`<state dir>/placed.lock`, opened without following a link), or
        `PlacedError.locked` when another holder has it. A caller that changes the record itself (the tombstone of
        uninstall) holds it from its read to its write."""
        var path = self._roots.lock_file()
        var host = self._fs.host_path(path)
        var fd: OwnedFd
        try:
            fd = open_lock(host)
        except e:
            raise PlacedError.io("open", path, e)
        var taken: Bool
        try:
            taken = try_lock(fd)
        except e:
            raise PlacedError.locked(path, e)
        if not taken:
            raise PlacedError.locked(path, IoError.own(IoError.WOULD_BLOCK, "operation would block"))
        return PlacedLock(fd^, host)

    def _read_version(self, link: String) raises PlacedError -> Optional[String]:
        """The version the link `link` names, `None` when there is no link. The link must name a version directory beside it:
        its target one component that is a version. Any other target (another service's directory, an absolute path), or
        anything but a link, is a `PlacedError.path_conflict`."""
        var found = occupant(self._fs, link)
        if not found:
            return None
        var owner = found.value().copy()
        if owner.kind == Owner.LINK and is_version(owner.target):
            return Optional[String](owner.target.copy())
        raise PlacedError.path_conflict(link, owner)

    def current(self, service: String) raises PlacedError -> Optional[String]:
        """The version `current` of `service` points at, `None` before its first switch."""
        return self._read_version(self._roots.packages().current(service))

    def previous(self, service: String) raises PlacedError -> Optional[String]:
        """The version `previous` of `service` points at."""
        return self._read_version(self._roots.packages().previous(service))

    def switch_current(self, service: ServiceName, to: Version) raises PlacedError -> Bool:
        """Switches `current` of `service` to `to`, setting `previous` to the version `current` named first, then `current`,
        each by rename. A repeat after a crash between the two compares both links and writes only what is still missing; a
        repeat after both writes nothing. With no `current` yet (a first install) only `current` is written. `True` when a
        link was written."""
        var name = service.as_str()
        var dir = self._roots.packages().service(name)
        var current = self.current(name)
        if current and current.value() == to.as_str():
            return False
        if current:
            var previous = self.previous(name)
            if not previous or previous.value() != current.value():
                set_link(self._fs, dir, "previous", current.value(), name)
        set_link(self._fs, dir, "current", to.as_str(), name)
        return True

    def reload(self) raises PlacedError:
        """`daemon-reload`, under the lock."""
        var lock = self.lock()
        self.reload_units()
        _ = lock^

