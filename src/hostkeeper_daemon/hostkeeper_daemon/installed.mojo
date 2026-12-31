# =============================================================================
# installed.mojo -- what the host has installed, read from the package
# directory (design section 4.7): `<packages-dir>/<service>/<version>/` per
# version, with the links `current` (the version the host runs) and `previous`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/installed.rs, and of `tombstoned`
# of uninstall.rs (line 83), which lives here so that `locks`, `checks` and
# `ctx` need not import the uninstall.
#
# Deviations from the Rust:
#   * `service_dirs` returns the services sorted by name (the Rust `BTreeMap`
#     keyed by the name); `merge_names` makes the union `status` makes of two.
#   * `tombstoned` takes the `Placer` and not the `Ctx` (the leaf stays below
#     `ctx`).
#   * `Lifecycle` prints Rust's `Debug` text (`Removing`, ...).
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_config.names import ServiceName, Version, is_service_name, is_version
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps._sys import IoError, join, list_names, lstat, readlink

comptime CURRENT = "current"
"""The link to the version a service runs."""
comptime PREVIOUS = "previous"
"""The link to the version it ran before."""


def linked_version(packages_dir: String, service: ServiceName, link: String) -> Optional[Version]:
    """The version the link `link` of `service` names: the last component of its target. `None` when the link is missing or its
    target's last component is not a version."""
    var target: String
    try:
        target = readlink(join(join(packages_dir, service.as_str()), link))
    except:
        return None
    var trimmed = target.copy()
    while trimmed.byte_length() > 1 and trimmed.endswith("/"):
        var shorter = String(trimmed[byte = 0 : trimmed.byte_length() - 1])
        trimmed = shorter^
    var cut = trimmed.rfind("/").or_else(-1)
    var last = trimmed.copy() if cut < 0 else String(trimmed[byte = cut + 1 :])
    if not is_version(last):
        return None
    return Optional[Version](Version(_checked=last))


def service_dirs(dir: String) raises IoError -> List[ServiceName]:
    """The directories under `dir` whose names are service names, by name; nothing when `dir` is missing. Anything else there (the
    lock file, a stray name, a link to a directory) is skipped."""
    var names = List[String]()
    try:
        names = list_names(dir)
    except e:
        if e.errno == 2:
            return List[ServiceName]()
        raise e.copy()
    var out = List[ServiceName]()
    for name in names:
        if not is_service_name(name):
            continue
        var meta = lstat(join(dir, name))
        if meta and meta.value().kind == FileKind.DIRECTORY:
            out.append(ServiceName(_checked=name))
    return out^


def merge_names(a: List[ServiceName], b: List[ServiceName]) -> List[ServiceName]:
    """The union of two lists of services, sorted by name and without a repeat: what `status` makes of the services it knows from
    two places (`BTreeMap::extend`)."""
    var out = List[ServiceName]()
    var i = 0
    var j = 0
    while i < len(a) or j < len(b):
        if j >= len(b):
            _push(out, a[i])
            i += 1
        elif i >= len(a):
            _push(out, b[j])
            j += 1
        elif a[i].as_str() < b[j].as_str():
            _push(out, a[i])
            i += 1
        elif a[i].as_str() > b[j].as_str():
            _push(out, b[j])
            j += 1
        else:
            _push(out, a[i])
            i += 1
            j += 1
    return out^


def _push(mut out: List[ServiceName], service: ServiceName):
    """Appends `service` unless it is the last one there: the lists are sorted, so a repeat is adjacent."""
    if len(out) > 0 and out[len(out) - 1] == service:
        return
    out.append(service.copy())


@fieldwise_init
struct Lifecycle(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a service is in its life on the host (design section 6.1), as the daemon knows it from its own files: its tombstone in
    `placed.json`, `current`, its lock and its step record."""

    var kind: Int
    """Which: `ABSENT`, `INSTALLING`, `RUNNING` or `REMOVING`."""

    comptime ABSENT = Lifecycle(0)
    """No release is installed: `current` names none."""
    comptime INSTALLING = Lifecycle(1)
    """Its first install is under way: no release is installed, and an order holds the service or the step record holds an
    unfinished order."""
    comptime RUNNING = Lifecycle(2)
    """A release is installed: `current` names it."""
    comptime REMOVING = Lifecycle(3)
    """Its uninstall is unfinished: its tombstone stands."""

    @staticmethod
    def of(tombstoned: Bool, installed: Bool, busy: Bool) -> Lifecycle:
        """The lifecycle of a service that is `tombstoned`, has a release `installed`, and is `busy` (an order holds its lock, or
        its record holds an unfinished order)."""
        if tombstoned:
            return Self.REMOVING
        if installed:
            return Self.RUNNING
        if busy:
            return Self.INSTALLING
        return Self.ABSENT

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Absent`, `Installing`, `Running` or `Removing`."""
        if self.kind == 0:
            writer.write("Absent")
        elif self.kind == 1:
            writer.write("Installing")
        elif self.kind == 2:
            writer.write("Running")
        else:
            writer.write("Removing")


def tombstoned[F: Fs, U: UnitControl](placer: Placer[F, U], service: ServiceName) raises PlacedError -> Bool:
    """Whether `placed.json` holds a tombstone for `service`."""
    var record = placer.store().load()
    return Bool(record.tombstone(service.as_str()))
