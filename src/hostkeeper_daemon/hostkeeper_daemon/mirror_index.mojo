# =============================================================================
# mirror_index.mojo -- the pure parts of the private repositories' mirror: what an `InRelease` lists, and what stays.
# =============================================================================
#
# The port of the constants, `wanted`, `prune`, `holds_only` and `under`'s users of crates/hostkeeper-daemon/src/mirror.rs
# (docs/design/hostgroups.md, 6.6). `mirror` is the `Mirror` over the coordinator and uses them; a pushed set of repositories
# (`repository_push`) calls `prune` when it is applied.
#
# Deviations from the Rust:
#   * `wanted` returns a `List[Listed]` in the order of the paths (the Rust `BTreeMap<String, (String, u64)>`), and its error
#     is the text (`raises String`).
#   * `under` is `repository_swap.under`, which this module and `mirror` share.
#   * The API sketch's `wanted(release_text)` plus `listed_for` is one function here, `wanted(release, components,
#     architecture)`, as in the Rust: the Rust checks `under` and the duplicate rule of the wanted paths only, and a line of
#     the list that no component of the entry wants is skipped, so a split would refuse what the Rust takes.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_release.registry import is_private
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, join, list_names, lstat

from hostkeeper_daemon.repository_swap import remove_path, under

comptime INRELEASE_MAX: UInt64 = 1048576
"""The most bytes of an `InRelease` (1 << 20)."""
comptime INDEX_MAX: UInt64 = 536870912
"""The most bytes of an index file (512 << 20)."""
comptime INRELEASE_SECS: UInt64 = 120
"""Seconds an `InRelease` may take to arrive."""
comptime INDEX_SECS: UInt64 = 1800
"""Seconds an index file may take to arrive."""
comptime POOL_SECS: UInt64 = 3600
"""Seconds a package file may take to arrive; also the bound of each connection of the host's transport to the coordinator."""
comptime MIRROR_DIR_MODE: Int = 0o700
"""The mode of a mirror directory: root's alone, since a private repository's package may carry a secret."""
comptime MIRROR_FILE_MODE: Int = 0o600
"""The mode of a mirror file."""


struct Listed(Copyable, Equatable, Movable):
    """One file an `InRelease` lists: its SHA-256 (lower case), its size and its path under `dists/<suite>/`."""

    var sha256: String
    var size: UInt64
    var path: String

    def __init__(out self, sha256: String, size: UInt64, path: String):
        self.sha256 = sha256.copy()
        self.size = size
        self.path = path.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.sha256 == other.sha256 and self.size == other.size and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _lines(text: String) -> List[String]:
    """The lines of `text` as `str::lines` splits them: at each line feed, a carriage return before it dropped, and no empty
    line after the last line feed."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        var line = String(parts[i])
        if i + 1 == len(parts) and line.byte_length() == 0:
            break
        if line.endswith("\r"):
            out.append(String(line[byte = 0 : line.byte_length() - 1]))
        else:
            out.append(line^)
    return out^


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text` as `str::parse::<u64>` reads it: decimal digits with an optional leading `+`, and no overflow."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 1 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value: UInt64 = 0
    while at < len(bytes):
        var b = bytes[at]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        var digit = UInt64(b - UInt8(ord("0")))
        if value > (0xFFFFFFFFFFFFFFFF - digit) // 10:
            return None
        value = value * 10 + digit
        at += 1
    return Optional[UInt64](value)


def _is_hex(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
    )


def _is_sha256(text: String) -> Bool:
    """Whether `text` is 64 hexadecimal digits."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(64):
        if not _is_hex(bytes[i]):
            return False
    return True


def _ascii_lower(text: String) -> String:
    """`text` with each ASCII upper-case letter lower-cased."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def _no_file(line: String) -> String:
    return "has the line " + debug_str(line) + ", which is no file of the list"


def wanted(release_text: String, components: List[String], architecture: String) raises String -> List[Listed]:
    """The files `release_text` lists under its `SHA256:` field that the host needs: those under `<component>/binary-<architecture>/`,
    `<component>/binary-all/` and `<component>/i18n/`, in the order of their paths, with their SHA-256 and size. The error says why
    the text is no list: no `SHA256:` field, a line that is not `<sha256> <size> <path>`, a path that is not a plain relative one,
    or a path listed twice."""
    var all = _lines(release_text)
    var at = 0
    while at < len(all) and all[at] != "SHA256:":
        at += 1
    if at >= len(all):
        raise String("lists no SHA256 files")
    at += 1
    var prefixes = List[String]()
    for component in components:
        prefixes.append(component + "/binary-" + architecture + "/")
        prefixes.append(component + "/binary-all/")
        prefixes.append(component + "/i18n/")
    var files = List[Listed]()
    while at < len(all):
        var line = all[at].copy()
        at += 1
        if not line.startswith(" "):
            break
        var fields = line.split()
        if len(fields) != 3:
            raise _no_file(line)
        var sha256 = String(fields[0])
        var path = String(fields[2])
        var parsed = _parse_u64(String(fields[1]))
        if not parsed or not _is_sha256(sha256):
            raise _no_file(line)
        var size = parsed.value()
        var wanted_path = False
        for prefix in prefixes:
            if path.startswith(prefix):
                wanted_path = True
                break
        if not wanted_path:
            continue
        if not under(path, ""):
            raise "lists the path " + debug_str(path) + ", which is not a plain relative path"
        # The place of `path` among the files, by binary search: a path already there is listed twice.
        var low = 0
        var high = len(files)
        while low < high:
            var mid = (low + high) // 2
            if files[mid].path < path:
                low = mid + 1
            else:
                high = mid
        if low < len(files) and files[low].path == path:
            raise "lists " + path + " twice"
        files.insert(low, Listed(_ascii_lower(sha256), size, path))
    return files^


def holds_only(dists: String, suite: String) -> Bool:
    """Whether the directory `dists` holds no suite but `suite` (or is not there)."""
    var names: List[String]
    try:
        names = list_names(dists)
    except:
        return True
    for name in names:
        if name != suite:
            return False
    return True


def _in(names: List[String], name: String) -> Optional[Int]:
    """Where `name` is among `names`, the last place when it is there more than once."""
    var found = Optional[Int]()
    for i in range(len(names)):
        if names[i] == name:
            found = Optional[Int](i)
    return found


comptime _ROOT_ABSENT = 0
comptime _ROOT_DIR = 1
comptime _ROOT_OTHER = 2


def _kind_of(root: String) raises IoError -> Int:
    """What `root` is for `prune`: absent, a directory (or a link, which a listing follows), or something that is not
    one (a file, which `fs::read_dir` refuses with ENOTDIR). `lstat` answers a missing path as none, so an error here is one
    that is not a missing path (a parent that is a file, a directory that cannot be searched) and is the caller's."""
    var found = lstat(root)
    if not found:
        return _ROOT_ABSENT
    var kind = found.value().kind
    if kind == FileKind.DIRECTORY or kind == FileKind.SYMLINK:
        return _ROOT_DIR
    return _ROOT_OTHER


def prune(root: String, entries: List[RepositoryEntry]) raises IoError:
    """Removes the mirror directories under `root` that `entries` (a pushed set) do not keep: a directory that is not a private
    entry's name, and one whose `dists/` holds another suite than the entry's one (a host that changed group loses its old
    group's files). The staging directory of a kept entry (`.<name>.next`) is left to the fill that may be making it, which
    replaces it whole. Nothing is removed when `root` is not there. The first file that could not be listed or removed is the
    error; the rest were still tried."""
    var kept_names = List[String]()
    var kept_suites = List[String]()
    for i in range(len(entries)):
        if not is_private(entries[i]) or len(entries[i].suites) == 0:
            continue
        var at = _in(kept_names, entries[i].name)
        if at:
            kept_suites[at.value()] = entries[i].suites[0].copy()
        else:
            kept_names.append(entries[i].name.copy())
            kept_suites.append(entries[i].suites[0].copy())
    var kind_of_root = _kind_of(root)
    if kind_of_root == _ROOT_ABSENT:
        return
    if kind_of_root == _ROOT_OTHER:
        raise IoError.os(20)
    var names: List[String]
    try:
        names = list_names(root)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return
        raise e^
    var first = Optional[IoError]()
    for name in names:
        var staging = False
        if name.startswith("."):
            var rest = String(name[byte=1:])
            if rest.endswith(".next"):
                var stem = String(rest[byte = 0 : rest.byte_length() - 5])
                staging = Bool(_in(kept_names, stem))
        var keep = staging
        if not keep:
            var at = _in(kept_names, name)
            if at:
                keep = holds_only(join(join(root, name), "dists"), kept_suites[at.value()])
        if keep:
            continue
        try:
            remove_path(join(root, name))
        except e:
            if not first:
                first = Optional[IoError](e^)
    if first:
        raise first.take()
