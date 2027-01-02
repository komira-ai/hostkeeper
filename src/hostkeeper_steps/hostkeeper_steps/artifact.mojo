# =============================================================================
# artifact.mojo -- the verified artifact: a staged release tree and the digest
# it had when the updater verified it.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/artifact.rs. Nothing from the tree runs
# unless it still has the digest it was sealed with, and the check is made again
# before every step, resumed ones included (docs/design/hostkeeper-design.md, 5.5
# and 6.2). The staged tree is root-owned and read-only in root-owned parents, so
# it cannot be swapped between this check and the exec; the check is what notices
# a tree that was changed anyway (a bad restore, a disk fault, a root that was
# tricked), and the runner treats it as a `halt`.
#
# A staged tree is named by its real path: `Staged.seal` resolves the links above
# the tree once, so the check, the hook it returns and every reader of
# `Staged.dir` use one path that holds no link. On macOS `/var` is a link to
# `/private/var`, so a version under `/var/lib/hostkeeper/packages` is
# `/private/var/lib/hostkeeper/packages/...` from its seal on. The tree itself is
# never a link.
#
# The tree digest is a public format (docs/tree-digest.md): the seal of every
# unpacked package holds it, and a later release recomputes it. It is the
# lower-case hex SHA-256 of one record per entry below the tree (the tree itself
# is not an entry), in the byte order of the entries' full relative names (`bin`,
# `bin/x`, `manifest.toml`, ...; `/` separates names):
#
#   record  = length header [bytes]
#   length  = u64, little-endian: the length of header plus, for a file or a link, its size
#   header  = kind NUL name NUL mode NUL size NUL
#   kind    = "f" (a regular file), "d" (a directory) or "l" (a symbolic link)
#   name    = the full relative name, as bytes
#   mode    = the permission bits (mode & 0o7777), four octal digits (such as "0400");
#             "0000" for a link, whose own bits mean nothing and differ between systems
#   size    = the file's size in bytes, in decimal; "0" for a directory; the length of the
#             target text for a link
#   bytes   = the file's contents (files only); the link's target text, as `readlink` gives
#             it, never followed or resolved (links only)
#
# Nothing else is hashed: not the owner, not the times. A link is an entry only
# inside the `tree/` directory of a version (its full relative name has `tree` as
# its first component and at least one more: `tree/usr/lib/x`, never `tree`
# itself, `apt/x` or a top-level `x`). A tree holding a link anywhere else, or
# anything other than regular files, directories and those links (a device, a
# pipe), has no digest (`ArtifactError.unsupported`). A tree with no link has the
# digest it had before links were allowed.
#
# Deviations from the Rust:
#   * A path is a `String`; the names of the entries are UTF-8 (komira's `list_dir`
#     and `readlink` refuse a name or a link target that is not, as an I/O error).
#   * The owner of a file is read through the trait `OwnerOf` (a trait parameter
#     where Rust passes a closure): `HostOwner` reads `st_uid` and `st_gid`, a test's
#     port gives a file to another user. `Owner` is the `(uid, gid)` pair.
#   * `walk`, `trusted_owners` and `HostOwner` (the Rust `pub(crate)` `walk`,
#     `trusted_owners` and `host_owner`) are the package's own, for `layout.mojo`'s
#     check of a version: not part of the crate's public surface. `walk` takes the trust
#     as `use_trust`, `trusted` and `owner` (the Rust `Option<(trusted, owner)>`; with
#     `use_trust` false `trusted` and `owner` are not looked at).
#   * `TreeEntry.mode` and `size` are `Int`, `content` is the 32 bytes of the
#     SHA-256 as a `List[UInt8]`.
# =============================================================================

from crypto import Sha256, hex_lower, sha256
from libc.dir_walk import DirEntry
from libc.path_calls import FileKind, FileStat

from hostkeeper_config import debug_str

from hostkeeper_steps._sys import (
    IoError,
    geteuid,
    join,
    list_entries,
    lstat,
    open_nofollow,
    read_some,
    readlink,
    real_path,
)
from hostkeeper_steps.runnable import LIBS

comptime _CHUNK: Int = 65536
"""How many bytes of a file are hashed at a time."""


struct ArtifactError(Copyable, Equatable, Movable, Writable):
    """Why a staged release cannot be used."""

    comptime IO: Int = 0
    """The tree or a directory above it cannot be read (`io`)."""
    comptime UNSUPPORTED: Int = 1
    """The tree holds an entry that is neither a regular file, a directory nor a link inside `tree/` (`path`, relative)."""
    comptime CHANGED: Int = 2
    """The tree is not what it was when it was sealed (`expected`, `found`)."""
    comptime UNTRUSTED: Int = 3
    """The place or an entry breaks a trust rule (`path`, relative to the tree for an entry, absolute for a directory above)."""
    comptime BAD_HOOK_PATH: Int = 4
    """The hook is not a relative path of plain names (`path`)."""
    comptime HOOK_MISSING: Int = 5
    """The hook is not a regular file of the tree, reached without a link (`path`)."""
    comptime NOT_LIBRARIES: Int = 6
    """The `lib` beside a program of the release (`Staged.check_libs`) is not a real directory of regular files (`path`,
    absolute: the `lib`, or the entry of it that is not a file)."""
    var kind: Int
    """Which refusal this is."""
    var path: String
    """The path the refusal names."""
    var expected: String
    """The digest of the sealed tree, for `CHANGED`."""
    var found: String
    """The digest of the tree now, for `CHANGED`."""
    var io: IoError
    """Why the read failed, for `IO`."""

    def __init__(out self, kind: Int, path: String, expected: String, found: String, io: IoError):
        self.kind = kind
        self.path = path.copy()
        self.expected = expected.copy()
        self.found = found.copy()
        self.io = io.copy()

    @staticmethod
    def from_io(io: IoError) -> Self:
        """The tree cannot be read, for the reason `io` (the Rust `From<io::Error>`)."""
        return Self(Self.IO, String(), String(), String(), io)

    @staticmethod
    def unsupported(path: String) -> Self:
        """The entry `path` is neither a regular file nor a directory (nor a link inside `tree/`)."""
        return Self(Self.UNSUPPORTED, path, String(), String(), IoError.other(String()))

    @staticmethod
    def changed(expected: String, found: String) -> Self:
        """The tree was `expected` when it was verified and is `found` now."""
        return Self(Self.CHANGED, String(), expected, found, IoError.other(String()))

    @staticmethod
    def untrusted(path: String) -> Self:
        """The place or the entry `path` is not trusted."""
        return Self(Self.UNTRUSTED, path, String(), String(), IoError.other(String()))

    @staticmethod
    def bad_hook_path(path: String) -> Self:
        """The hook `path` is not a relative path of plain names."""
        return Self(Self.BAD_HOOK_PATH, path, String(), String(), IoError.other(String()))

    @staticmethod
    def hook_missing(path: String) -> Self:
        """The hook `path` is not a regular file of the staged release."""
        return Self(Self.HOOK_MISSING, path, String(), String(), IoError.other(String()))

    @staticmethod
    def not_libraries(path: String) -> Self:
        """The `lib` beside a program, or the entry `path` of it, is not what a runnable directory holds."""
        return Self(Self.NOT_LIBRARIES, path, String(), String(), IoError.other(String()))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot read the staged release: ", self.io)
        elif self.kind == Self.UNSUPPORTED:
            writer.write(
                "the staged release holds ",
                debug_str(self.path),
                ", which is neither a regular file nor a directory (a link is taken only inside tree/)",
            )
        elif self.kind == Self.CHANGED:
            writer.write(
                "the staged release changed after it was verified: it was ", self.expected, ", it is ", self.found
            )
        elif self.kind == Self.UNTRUSTED:
            writer.write(
                debug_str(self.path),
                " is not trusted: it must be an absolute plain path of real directories owned by the updater or root"
                " and closed to group and others, and nothing in the tree may be a link, owned by another user,"
                " setuid, setgid or writable by group or others",
            )
        elif self.kind == Self.BAD_HOOK_PATH:
            writer.write("the hook path ", debug_str(self.path), " is not a relative path of plain names")
        elif self.kind == Self.HOOK_MISSING:
            writer.write("the hook ", debug_str(self.path), " is not a regular file of the staged release")
        else:
            writer.write(
                debug_str(self.path),
                " of the staged release is not a library of a runnable directory: lib/ beside a program is a directory"
                " of regular files only",
            )


struct EntryKind(Equatable, ImplicitlyCopyable, Movable):
    """What an entry of a tree is: `FILE`, `DIR`, or `LINK` (a symbolic link inside `tree/`, hashed by its target text)."""

    var _value: Int

    comptime FILE = EntryKind(0)
    comptime DIR = EntryKind(1)
    comptime LINK = EntryKind(2)

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct TreeEntry(Copyable, Equatable, Movable):
    """One entry of a tree as the digest read it."""

    var name: String
    """The full relative name, `/`-separated."""
    var kind: EntryKind
    """File, directory or link."""
    var mode: Int
    """The permission bits (`mode & 0o7777`); 0 for a link."""
    var size: Int
    """The size in bytes; 0 for a directory; the length of the target text for a link."""
    var content: Optional[List[UInt8]]
    """The SHA-256 (32 bytes) of a file's contents or of a link's target text; none for a directory."""

    def __init__(out self, var name: String, kind: EntryKind, mode: Int, size: Int, var content: Optional[List[UInt8]]):
        self.name = name^
        self.kind = kind
        self.mode = mode
        self.size = size
        self.content = content^

    def __eq__(self, other: Self) -> Bool:
        if (
            self.name != other.name
            or self.kind != other.kind
            or self.mode != other.mode
            or self.size != other.size
            or Bool(self.content) != Bool(other.content)
        ):
            return False
        if self.content:
            return self.content.value() == other.content.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Tree(Copyable, Equatable, Movable):
    """A tree read from disk: its digest and its entries in digest order."""

    var digest: String
    """The lower-case hex tree digest."""
    var entries: List[TreeEntry]
    """The entries, in the order they were hashed."""

    def __init__(out self, var digest: String, var entries: List[TreeEntry]):
        self.digest = digest^
        self.entries = entries^

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.entries == other.entries

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Owner(Copyable, Movable):
    """The user and the group that own a file."""

    var uid: UInt32
    """The user id."""
    var gid: UInt32
    """The group id."""

    def __init__(out self, uid: UInt32, gid: UInt32):
        self.uid = uid
        self.gid = gid


trait OwnerOf(Copyable, Deinitable, Movable):
    """How the owner of a file is read: the host's (`HostOwner`), or a test's that gives a file to another user without a
    second user. The Rust closure `Fn(&Metadata) -> (u32, u32)`."""

    def owner(self, stat: FileStat) -> Owner:
        """The owner of the file the facts `stat` describe."""
        ...


struct HostOwner(OwnerOf, Copyable, Movable):
    """The owner the file system holds: `st_uid` and `st_gid` (the Rust `host_owner`)."""

    def __init__(out self):
        pass

    def owner(self, stat: FileStat) -> Owner:
        return Owner(stat.uid, stat.gid)


def trusted_owners() -> List[UInt32]:
    """The owners a check trusts: the running user and root. The package's own, for `layout.mojo`."""
    var out = List[UInt32]()
    out.append(geteuid())
    out.append(UInt32(0))
    return out^


def _trusts(trusted: List[UInt32], uid: UInt32) -> Bool:
    """Whether `uid` is one of `trusted`."""
    for t in trusted:
        if t == uid:
            return True
    return False


def _components(path: String) -> List[String]:
    """The parts of `path` as Rust's `Path::components` gives them, the root left out: empty parts (doubled and
    trailing slashes) and `.` parts are left out, except a `.` that begins a relative path."""
    var out = List[String]()
    var absolute = path.startswith("/")
    var bytes = path.as_bytes()
    var n = len(bytes)
    var start = 0
    var i = 0
    while i <= n:
        if i == n or bytes[i] == UInt8(ord("/")):
            if i > start:
                var piece = String(path[byte=start:i])
                var skip = piece == "." and (absolute or len(out) > 0)
                if not skip:
                    out.append(piece^)
            start = i + 1
        i += 1
    return out^


def _all_plain(parts: List[String]) -> Bool:
    """Whether every part is a plain name: neither `.` nor `..`."""
    for part in parts:
        if part == "." or part == "..":
            return False
    return True


def _lstat(path: String) raises ArtifactError -> FileStat:
    """The facts of `path`, a link described and not followed; a path with nothing at it is `NotFound`."""
    var found: Optional[FileStat]
    try:
        found = lstat(path)
    except e:
        raise ArtifactError.from_io(e)
    if not found:
        raise ArtifactError.from_io(IoError.os(2))
    return found.value()


def _check_place[O: OwnerOf](dir: String, trusted: List[UInt32], owner: O) raises ArtifactError:
    """The tree and every directory above it are real directories (not links) owned by a trusted user and not
    writable by group or others. The path is absolute and made of plain names: `Staged.seal` makes no other."""
    var parts = _components(dir)
    var at = String("/")
    var i = 0
    while True:
        var st = _lstat(at)
        # One comparison; a link is not a directory here, so a linked component fails it.
        if (
            st.kind != FileKind.DIRECTORY
            or not _trusts(trusted, owner.owner(st).uid)
            or (st.mode & 0o022) != 0
        ):
            raise ArtifactError.untrusted(at)
        if i == len(parts):
            return
        at = join(at, parts[i])
        i += 1


def _is_sound(at: String, last: Bool) -> Bool:
    """Whether `at`, looked at without following it, is a regular file (`last`) or a directory (a part on the way to
    the hook)."""
    var sound = False
    try:
        var found = lstat(at)
        if found:
            var kind = found.value().kind
            if last:
                sound = kind == FileKind.REGULAR
            else:
                sound = kind == FileKind.DIRECTORY
    except:
        sound = False
    return sound


struct Staged(Copyable, Equatable, Movable):
    """A staged release and its digest.

    Its fields are private: a `Staged` is made only by `Staged.seal`, so every one names a tree as it was when it was
    sealed, and what runs from it is reached through `Staged.check`."""

    var _dir: String
    """The absolute path of the tree."""
    var _digest: String
    """The lower-case hex tree digest at the time it was verified."""

    def __init__(out self, *, var _dir: String, var _digest: String):
        self._dir = _dir^
        self._digest = _digest^

    @staticmethod
    def seal(dir: String) raises ArtifactError -> Staged:
        """The tree at `dir` as it is now. Called by the step that verified the release, once, right after the
        verification and before anything else touches the tree.

        `dir` must be absolute, made of plain names and not the root (`ArtifactError.untrusted` otherwise): the checks
        of its ancestors would else be made on something else than the tree that runs. The links above the tree are
        resolved here, once: the `Staged` names the real path of its parent joined with the tree's own name, which is
        not resolved, so a tree that is itself a link stays one and `Staged.check` refuses it. A parent that cannot be
        resolved is `ArtifactError.from_io`. A tree holding a link outside `tree/`, or anything else that is neither
        a regular file, a directory nor a link inside `tree/`, is `ArtifactError.unsupported`.
        """
        var parts = _components(dir)
        if not dir.startswith("/") or not _all_plain(parts) or len(parts) == 0:
            raise ArtifactError.untrusted(dir)
        var parent = String("/")
        for i in range(len(parts) - 1):
            parent = join(parent, parts[i])
        var resolved: String
        try:
            resolved = real_path(parent)
        except e:
            raise ArtifactError.from_io(e)
        var real = join(resolved, parts[len(parts) - 1])
        var digest = tree_digest(real)
        return Staged(_dir=real^, _digest=digest^)

    def dir(self) -> String:
        """The absolute path of the tree: its real path, as `Staged.seal` resolved it."""
        return self._dir.copy()

    def digest(self) -> String:
        """The lower-case hex SHA-256 of the tree at the time it was sealed."""
        return self._digest.copy()

    def check(self, hook: String) raises ArtifactError -> String:
        """Checks the tree still has its digest and returns the hook executable inside it.

        What the launcher may rely on: the returned path is a regular file of a tree that was not changed since it
        was sealed, and the tree and every directory above it were, at this check, real directories (no link) owned
        by the running user or root and closed to group and others. The updater's staged trees are root-owned,
        read-only and in root-owned parents, so the digest and the place together mean the file cannot be swapped
        before the exec. A launcher that runs the path must run it from here, not from a path it built.

        `hook` is the program of the manifest's `[hook] command`: relative, plain names only, a regular file of the
        tree reached without passing a link at any component (each is looked at without following it), so it cannot
        lead out of the tree.
        """
        return self.check_as(hook, trusted_owners(), HostOwner())

    def check_as[O: OwnerOf](self, hook: String, trusted: List[UInt32], owner: O) raises ArtifactError -> String:
        """`check` with the trusted owners and the way an owner is read given, so that a test can refuse a foreign
        owner without a second user.

        Besides the digest: the tree and every directory above it must be real directories owned by a trusted user and
        not writable by group or others, and every entry inside the tree must be a regular file or a directory, or a
        link inside `tree/`, owned by a trusted user; a file or directory is also not setuid or setgid and not
        writable by group or others (a link's own mode is not looked at). Any other link is `ArtifactError.untrusted`
        naming the entry, as is any entry that breaks a rule.
        """
        self.check_tree_as(trusted, owner)
        var parts = _components(hook)
        if hook.startswith("/") or len(parts) == 0 or not _all_plain(parts):
            raise ArtifactError.bad_hook_path(hook)
        # `hook` is plain names, and each component is looked at without following it: every one but the last a real
        # directory, the last a regular file, so a link inside `tree/` is never on the way.
        var at = self._dir.copy()
        for i in range(len(parts)):
            at = join(at, parts[i])
            if not _is_sound(at, i + 1 == len(parts)):
                raise ArtifactError.hook_missing(hook)
        return at^

    def check_libs(self, binary: String) raises ArtifactError -> List[String]:
        """The libraries of the runnable directory whose program is `binary` (docs/design/mojo-hostkeeper.md, step H33): the
        regular files of `lib/` beside the program in the tree, in name order, each its path in the tree. None when the tree
        has nothing named `lib` there: the program is one file. The tree is checked first as `check` checks it, and `binary`
        with it; a `lib` that is not a real directory (a link, a file), or that holds anything but regular files, is
        `ArtifactError.not_libraries` naming it."""
        var program = self.check(binary)
        var cut = program.rfind("/").or_else(-1)
        var lib = join(String(program[byte=:cut]), String(LIBS))
        var found: Optional[FileStat]
        try:
            found = lstat(lib)
        except e:
            raise ArtifactError.from_io(e)
        var libs = List[String]()
        if not found:
            return libs^
        if found.value().kind != FileKind.DIRECTORY:
            raise ArtifactError.not_libraries(lib)
        var entries: List[DirEntry]
        try:
            entries = list_entries(lib)
        except e:
            raise ArtifactError.from_io(e)
        for entry in entries:
            var path = join(lib, entry.path)
            if entry.stat.kind != FileKind.REGULAR:
                raise ArtifactError.not_libraries(path)
            libs.append(path^)
        return libs^

    def check_tree(self) raises ArtifactError:
        """`check` without a hook: the place, every entry's trust and the digest, with the host's trusted owners. For a
        release whose steps are built in and run nothing from the tree."""
        self.check_tree_as(trusted_owners(), HostOwner())

    def check_tree_as[O: OwnerOf](self, trusted: List[UInt32], owner: O) raises ArtifactError:
        """`check_tree` with the trusted owners and the way an owner is read given."""
        _check_place(self._dir, trusted, owner)
        var tree = walk(self._dir, True, trusted, owner)
        if tree.digest != self._digest:
            raise ArtifactError.changed(self._digest, tree.digest)

    def __eq__(self, other: Self) -> Bool:
        return self._dir == other._dir and self._digest == other._digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def tree_digest(dir: String) raises ArtifactError -> String:
    """The digest of the tree below `dir` (the format is in the module header). Lower-case hex. Links are never
    followed: a link inside `tree/` is hashed by its target text, and a tree holding one anywhere else has no digest."""
    return read_tree(dir).digest.copy()


def read_tree(dir: String) raises ArtifactError -> Tree:
    """The tree below `dir`: its digest and every entry with the SHA-256 of each file's contents, read in one pass."""
    return walk(dir, False, List[UInt32](), HostOwner())


struct _Found(Copyable, Movable):
    """An entry found below the tree: its full relative name and its facts."""

    var rel: String
    var stat: FileStat

    def __init__(out self, var rel: String, stat: FileStat):
        self.rel = rel^
        self.stat = stat


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by their bytes."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    for i in range(min(len(x), len(y))):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _sorted(var found: List[_Found]) -> List[_Found]:
    """`found` in the byte order of the full relative names (a merge sort of indexes)."""
    var n = len(found)
    var order = List[Int](capacity=n)
    for i in range(n):
        order.append(i)
    var scratch = List[Int](length=n, fill=0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var i = lo
            var j = mid
            var k = lo
            while i < mid and j < hi:
                if _less(found[order[j]].rel, found[order[i]].rel):
                    scratch[k] = order[j]
                    j += 1
                else:
                    scratch[k] = order[i]
                    i += 1
                k += 1
            while i < mid:
                scratch[k] = order[i]
                i += 1
                k += 1
            while j < hi:
                scratch[k] = order[j]
                j += 1
                k += 1
            lo = hi
        for m in range(n):
            order[m] = scratch[m]
        width *= 2
    var out = List[_Found](capacity=n)
    for m in range(n):
        out.append(found[order[m]].copy())
    return out^


def _inside_tree(rel: String) -> Bool:
    """Whether the full relative name `rel` is inside `tree/`: `tree` is its first component and it has at least one
    more."""
    return rel.startswith("tree/")


def _entries(dir: String) raises ArtifactError -> List[DirEntry]:
    """The entries of `dir`, each with its facts, a link described and not followed."""
    try:
        return list_entries(dir)
    except e:
        raise ArtifactError.from_io(e)


def _list[
    O: OwnerOf
](
    dir: String,
    rel: String,
    use_trust: Bool,
    trusted: List[UInt32],
    owner: O,
    mut found: List[_Found],
) raises ArtifactError:
    """Every entry below `dir` (`rel` is its name relative to the tree root), each looked at without following it. Only
    regular files, directories and links inside `tree/` are taken."""
    var entries = _entries(dir)
    for i in range(len(entries)):
        var name = entries[i].path.copy()
        var st = entries[i].stat
        var path = join(dir, name)
        var here: String
        if rel.byte_length() == 0:
            here = name.copy()
        else:
            here = join(rel, name)
        var is_link = st.kind == FileKind.SYMLINK
        if use_trust:
            # A link's own mode means nothing: it is read as 0 (no bit to refuse).
            var allowed = is_link and _inside_tree(here)
            var mode = st.mode
            if allowed:
                mode = 0
            # One comparison: a link outside tree/, a foreign owner, setuid or setgid, writable by others.
            if not (
                (allowed or not is_link)
                and _trusts(trusted, owner.owner(st).uid)
                and (mode & 0o6000) == 0
                and (mode & 0o022) == 0
            ):
                raise ArtifactError.untrusted(here)
        if st.kind == FileKind.DIRECTORY:
            _list(path, here, use_trust, trusted, owner, found)
            found.append(_Found(here^, st))
        elif st.kind == FileKind.REGULAR or (is_link and _inside_tree(here)):
            found.append(_Found(here^, st))
        else:
            raise ArtifactError.unsupported(here)


def _octal4(mode: Int) -> String:
    """`mode` in octal, zero-padded to at least four digits: Rust's `{mode:04o}`."""
    var out = String()
    var m = mode
    var count = 0
    while m > 0 or count < 4:
        var prefixed = String(chr(48 + m % 8)) + out
        out = prefixed^
        m //= 8
        count += 1
    return out^


def _put_header(mut hasher: Sha256, kind: UInt8, name: String, mode: Int, size: Int):
    """The header of a record, with the length that covers it and the `size` bytes that follow."""
    var header = List[UInt8]()
    header.append(kind)
    header.append(UInt8(0))
    header.extend(name.as_bytes())
    header.append(UInt8(0))
    header.extend(_octal4(mode).as_bytes())
    header.append(UInt8(0))
    header.extend(String(size).as_bytes())
    header.append(UInt8(0))
    var total = UInt64(len(header) + size)
    var length = List[UInt8]()
    for i in range(8):
        length.append(UInt8((total >> UInt64(8 * i)) & UInt64(255)))
    hasher.update(Span(length))
    hasher.update(Span(header))


def _digest_bytes(mut hasher: Sha256) -> List[UInt8]:
    """The 32 bytes of the digest `hasher` has come to."""
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    var out = List[UInt8]()
    out.extend(Span(digest))
    return out^


def _hash_file(mut tree: Sha256, path: String) raises ArtifactError -> List[UInt8]:
    """Feeds the file's bytes to the tree hasher and returns their own SHA-256. The file is opened without following a
    link."""
    var own = Sha256()
    try:
        var fd = open_nofollow(path, False)
        var chunk = List[UInt8]()
        while True:
            var n = read_some(fd, chunk, _CHUNK)
            if n == 0:
                break
            tree.update(Span(chunk))
            own.update(Span(chunk))
    except e:
        raise ArtifactError.from_io(e)
    return _digest_bytes(own)


def _target_of(path: String) raises ArtifactError -> String:
    """Where the link `path` leads, as it is stored."""
    try:
        return readlink(path)
    except e:
        raise ArtifactError.from_io(e)


def walk[
    O: OwnerOf
](dir: String, use_trust: Bool, trusted: List[UInt32], owner: O) raises ArtifactError -> Tree:
    """Reads the tree below `dir`. With `use_trust`, an entry that breaks a trust rule (`trusted` owners, the way
    `owner` reads them; no setuid or setgid, no write for group or others) is `ArtifactError.untrusted`, a link outside
    `tree/` included; without, such a link is `ArtifactError.unsupported`. The package's own, for `layout.mojo`."""
    var found = List[_Found]()
    _list(dir, String(), use_trust, trusted, owner, found)
    var ordered = _sorted(found^)
    var hasher = Sha256()
    var entries = List[TreeEntry]()
    for i in range(len(ordered)):
        var rel = ordered[i].rel.copy()
        var st = ordered[i].stat
        if st.kind == FileKind.SYMLINK:
            var target = _target_of(join(dir, rel))
            var size = target.byte_length()
            _put_header(hasher, UInt8(ord("l")), rel, 0, size)
            hasher.update(target.as_bytes())
            var own = sha256(target.as_bytes())
            var content = List[UInt8]()
            content.extend(Span(own))
            entries.append(TreeEntry(rel^, EntryKind.LINK, 0, size, Optional[List[UInt8]](content^)))
        elif st.kind == FileKind.DIRECTORY:
            _put_header(hasher, UInt8(ord("d")), rel, st.mode, 0)
            entries.append(TreeEntry(rel^, EntryKind.DIR, st.mode, 0, Optional[List[UInt8]]()))
        else:
            _put_header(hasher, UInt8(ord("f")), rel, st.mode, st.size)
            var content = _hash_file(hasher, join(dir, rel))
            entries.append(TreeEntry(rel^, EntryKind.FILE, st.mode, st.size, Optional[List[UInt8]](content^)))
    var done = _digest_bytes(hasher)
    return Tree(hex_lower(Span(done)), entries^)
