# =============================================================================
# rig.mojo -- what the tests stand on: a scratch directory that is the root of a host's state directory, unit directory and
# package directories, with the fakes, and the helpers the tests share.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/support/mod.rs (the `World`, with its `snapshot`) and of the helpers the tests of
# the crate write for themselves. `World.new(base, name)` makes a fresh directory `placed-<name>` below `base`, which a test
# takes from `runtime_paths.test_tmpdir()` (the library does not import it; the tests and the README's examples do), with
# `/var/lib/hostkeeper/packages` and `/etc/systemd/system` below it. Its `fs` records every write in its `log`, which its fake
# unit control shares.
#
# Deviations from the Rust: a list of writes, calls or events is compared as text (`writes_text`, `unit_calls_text`,
# `events_text`), and `snapshot` is one text; a `ServiceName` or a `Version` is `ServiceName.parse` of
# `hostkeeper_config.names`; `json_member` and `canonical_json` are what Rust's `serde_json::Value` comparison and indexing
# are (objects by their members, whatever their order, written compact); the launchd world is not here (a `Roots.new()` with
# the unit directory does it).
# =============================================================================

from json import parse_json_value
from libc.path_calls import FileKind as _StatKind
from std.testing import assert_equal

from hostkeeper_placed._json import sort_keys
from hostkeeper_placed._sys import (
    IoError,
    join,
    list_names,
    lstat,
    mkdir_p,
    mkfifo,
    read_file,
    read_text,
    readlink,
    remove_tree,
    symlink,
    unlink,
    write_nofollow,
)
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fakes import Event, FakeUnitControl, FaultFs, Log
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.store import PlacedRecord, Store


def lines(*items: String) -> List[String]:
    """The strings given, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def expect_list(got: List[String], want: List[String]) raises:
    """Fails unless the two lists hold the same strings in the same order."""
    assert_equal(" | ".join(got), " | ".join(want))
    assert_equal(len(got), len(want))


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def text_of(bytes: List[UInt8]) -> String:
    """The text of `bytes`, which are UTF-8."""
    return String(unsafe_from_utf8=Span(bytes))


def put(path: String, text: String) raises IoError:
    """Writes the file at the on-disk path `path` with `text`."""
    write_nofollow(path, text.as_bytes())


def there(path: String) -> Bool:
    """Whether anything is at the on-disk path `path` (a link is looked at, not followed)."""
    try:
        return Bool(lstat(path))
    except:
        return False


def fifo(path: String) raises IoError:
    """Makes a named pipe at the on-disk path `path`: what is neither a file, a directory nor a link."""
    mkfifo(path, 0o644)


def canonical_json(text: String) raises -> String:
    """`text` as compact JSON with every object's members in the byte order of their keys: what two values compare by."""
    return sort_keys(parse_json_value(text)).serialize()


def json_member(text: String, key: String) raises -> String:
    """The member `key` of the JSON object `text`, as `canonical_json` writes it."""
    var value = parse_json_value(text)
    if not value.has(key):
        raise Error("no member " + key + " in " + text)
    return sort_keys(value.get(key)).serialize()


def scratch(base: String, name: String) raises IoError -> String:
    """A new empty directory, `name` below `base`: what an earlier run left is removed first."""
    var dir = join(base, name)
    remove_tree(dir)
    mkdir_p(dir)
    return dir^


def _walk(root: String, dir: String, mut out: List[String]) raises IoError:
    """Appends a line for each path below the host path `dir`, in the byte order of the names."""
    for name in list_names(dir):
        var path = join(dir, name)
        var logical = String(path[byte = root.byte_length() :])
        var found = lstat(path).value()
        if found.kind == _StatKind.DIRECTORY:
            out.append(logical + " dir")
            _walk(root, path, out)
        elif found.kind == _StatKind.SYMLINK:
            out.append(logical + " link " + readlink(path))
        elif found.kind == _StatKind.REGULAR:
            out.append(logical + " file inode " + String(found.inode) + " " + String(len(read_file(path))) + " " + text_of(read_file(path)))
        else:
            out.append(logical + " other")


struct World(Movable):
    """A host under a scratch directory: `/var/lib/hostkeeper`, `/var/lib/hostkeeper/packages` and `/etc/systemd/system` exist
    below its root. `fs` records every write in `log`, which the fake unit control shares."""

    var _root: String
    var log: Log
    """The writes and unit calls, in order."""
    var fs: FaultFs
    """The filesystem under the root."""
    var units: FakeUnitControl
    """The fake unit control."""
    var roots: Roots
    """The directories of the host."""

    def __init__(out self, base: String, name: String, roots: Roots) raises IoError:
        self._root = scratch(base, "placed-" + name)
        self.log = Log()
        self.fs = FaultFs.new(self._root, self.log)
        self.units = FakeUnitControl.new(self.log)
        self.roots = roots.copy()
        mkdir_p(self.host(roots.packages().dir()))
        mkdir_p(self.host(roots.unit_dir()))

    @staticmethod
    def new(base: String, name: String) raises IoError -> Self:
        """A Linux host in `placed-<name>` below `base`."""
        return Self(base, name, Roots.linux())

    def root(self) -> String:
        """The scratch directory, the host's `/`."""
        return self._root.copy()

    def host(self, path: String) -> String:
        """Where the host path `path` is on disk."""
        if path.startswith("/"):
            return join(self._root, String(path[byte=1:]))
        return join(self._root, path)

    def placer(self) -> Placer[FaultFs, FakeUnitControl]:
        """A placer over `fs` and `units`."""
        return Placer[FaultFs, FakeUnitControl](self.roots, self.fs, self.units)

    def placer_on(self, fs: FaultFs) -> Placer[FaultFs, FakeUnitControl]:
        """A placer over `fs` and `units`."""
        return Placer[FaultFs, FakeUnitControl](self.roots, fs, self.units)

    def failing_at(self, n: UInt64) -> FaultFs:
        """A filesystem under this root whose `n`-th write and every later one fail, sharing the log."""
        return FaultFs.failing_at(self._root, n, self.log)

    def set_link(self, service: String, name: String, version: String) raises IoError:
        """Points the link `<packages>/<service>/<name>` (`current` or `previous`) at `version`, replacing what is there."""
        var link = self.host(self.roots.packages().service(service) + "/" + name)
        if there(link):
            unlink(link)
        symlink(version, link)

    def read_link(self, path: String) -> Optional[String]:
        """The target of the link at the host path `path`, `None` when it is not a link."""
        try:
            return Optional[String](readlink(self.host(path)))
        except:
            return None

    def record(self) raises PlacedError -> PlacedRecord:
        """The record on disk."""
        return Store[FaultFs](self.fs, self.roots.state_dir()).load()

    def placed_text(self) -> Optional[String]:
        """The text of `placed.json`, `None` when there is none."""
        try:
            return Optional[String](read_text(self.host(self.roots.placed_file())))
        except:
            return None

    def snapshot(self) raises IoError -> String:
        """Every path below the root, as a host path, with what is there: one text that changes when anything on the disk does."""
        var out = List[String]()
        _walk(self._root, self._root, out)
        return "\n".join(out)

    def writes_text(self) -> List[String]:
        """The writes logged so far."""
        var out = List[String]()
        for event in self.log.events():
            if event.kind == Event.FS:
                out.append(String(event.write))
        return out^

    def unit_calls_text(self) -> List[String]:
        """The calls of the fake unit control so far."""
        var out = List[String]()
        for event in self.log.events():
            if event.kind == Event.UNIT:
                out.append(String(event.call))
        return out^

    def events_text(self) -> List[String]:
        """Every event so far, in order."""
        var out = List[String]()
        for event in self.log.events():
            out.append(String(event))
        return out^
