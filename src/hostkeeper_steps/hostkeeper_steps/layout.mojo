# =============================================================================
# layout.mojo -- a directory of versions with a `current` and a `previous` link:
# the updater's own binaries, or the unpacked versions of one package.
# =============================================================================
#
# The port of the `Layout` of crates/hostkeeper-steps/src/selfupdate.rs: the link
# moves, the staging, the name rules and the checks of a version. The follow-on and
# the settlement are `selfupdate.mojo`; the hand-over's start is `handover.mojo`.
#
# Binary directory (`Layout.new(dir)`):
#
#     <dir>/versions/<version>            one executable (mode 0755) per staged version
#     <dir>/versions/.<version>.stage     the version being staged (no version starts with `.`)
#     <dir>/current  -> versions/<version>
#     <dir>/previous -> versions/<version>
#     <dir>/next     -> versions/<version>    the hand-over link (`NEXT_LINK`)
#     <dir>/current.tmp, previous.tmp, next.tmp   the names a link is made under
#
# Package directory (`Layout.package(dir)`, public format, docs/tree-digest.md):
#
#     <dir>/<version>/        the unpacked sealed tree (root-owned, read-only)
#     <dir>/<version>.seal    the seal, written BEFORE the tree is renamed in
#     <dir>/.stage-<random>/  a tree being unpacked
#     <dir>/current  -> <version>
#     <dir>/previous -> <version>
#     <dir>/current.tmp, previous.tmp
#
# Link targets are relative. Every move is a rename of a link made beside the old
# one, then a directory fsync, so a crash leaves either link whole. The caller gives
# a directory that is root-owned and closed to group and others, in root-owned
# parents: this type does not check it.
#
# Deviations from the Rust:
#   * `SelfUpdateError` and `Settled` are here, not in `selfupdate.mojo`: the
#     settlement calls the hand-over's step 3 (`handover.hand_over_failed`), which
#     returns a `Settled` and raises a `SelfUpdateError`, and Mojo has no cyclic
#     imports. `NEXT_LINK` is the Rust `handover::NEXT`, here for the same reason
#     (the `NEXT` of `handover` is the same text).
#   * A path is a `String`. `stage_tree` compares the parent of the tree with the
#     directory as text, where Rust compares path components: the two spellings of
#     one directory (`a//b`, `a/b/`) are not the same here.
#   * `check_tree_as` takes the owner as an `OwnerOf` (the Rust closure), and
#     `check_tree` is `check_tree_as(HostOwner())`.
#   * `check`, `check_binary`, `check_tree`, `in_place`, `expect_package` and
#     `check_name` are public: `prune.mojo` and `selfupdate.mojo` call them where the
#     Rust has `pub(crate)` or private methods of the same type.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_config import MAX_NAME, is_version

from hostkeeper_steps._sys import (
    IoError,
    copy_new_file,
    fsync_dir,
    join,
    lstat,
    mkdir_p,
    readlink,
    remove_tree,
    rename,
    symlink,
    unlink_if_there,
)
from hostkeeper_steps.artifact import ArtifactError, HostOwner, OwnerOf, trusted_owners, walk
from hostkeeper_steps.bad import BadVersionsError
from hostkeeper_steps.record_store import RecordError
from hostkeeper_steps.seal import Seal, read_seal

comptime NEXT_LINK = "next"
"""The link of the binary directory that names the binary a hand-over waits to start (the `NEXT` of `handover`)."""

comptime PACKAGE_AFFIX: Int = 10
"""What the longest name a package directory derives from a version adds to it: `.<version>.seal.tmp`, the seal
`hostkeeper-install` writes beside a package version before renaming it into place (`<version>.seal` is shorter)."""
comptime BINARY_AFFIX: Int = 7
"""What the longest name the binary directory derives from a version adds to it: `.<version>.stage`, the copy `stage` renames
into `versions/<version>`."""


struct Settled(Equatable, ImplicitlyCopyable, Writable):
    """What `settle` found at the start of a binary."""

    var _value: Int

    comptime CONFIRMED = Settled(0)
    """The new binary runs: the update is recorded `Succeeded`."""
    comptime FELL_BACK = Settled(1)
    """Another binary runs: the update is recorded `Failed` after the commit, and its version is bad here."""
    comptime NOT_PENDING = Settled(2)
    """No update waited for the restart; nothing was written."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("Confirmed")
        elif self._value == 1:
            writer.write("FellBack")
        else:
            writer.write("NotPending")


struct SelfUpdateError(Copyable, Equatable, Movable, Writable):
    """Why the updater's own update could not go on."""

    comptime ARTIFACT: Int = 0
    """The new binary could not be taken from its verified release (transparent)."""
    comptime RECORD: Int = 1
    """The step record could not be used (transparent)."""
    comptime BAD_VERSIONS: Int = 2
    """The list of bad versions could not be used (transparent)."""
    comptime IO: Int = 3
    """The binary directory could not be read or changed."""
    comptime NO_UPDATE: Int = 4
    """The step record holds no unfinished update to the version: there is nothing to wait for the restart."""
    var kind: Int
    """Which."""
    var artifact: ArtifactError
    """`ARTIFACT`: the cause."""
    var record: RecordError
    """`RECORD`: the cause."""
    var bad: BadVersionsError
    """`BAD_VERSIONS`: the cause."""
    var io: IoError
    """`IO`: the cause."""
    var version: String
    """`NO_UPDATE`: the version."""

    def __init__(
        out self,
        kind: Int,
        artifact: ArtifactError,
        record: RecordError,
        bad: BadVersionsError,
        io: IoError,
        version: String,
    ):
        self.kind = kind
        self.artifact = artifact.copy()
        self.record = record.copy()
        self.bad = bad.copy()
        self.io = io.copy()
        self.version = version.copy()

    @staticmethod
    def _of(kind: Int) -> Self:
        """An error of `kind` whose other members hold nothing."""
        return Self(
            kind,
            ArtifactError.from_io(IoError.other(String())),
            RecordError.corrupt(String()),
            BadVersionsError.garbage(String(), String()),
            IoError.other(String()),
            String(),
        )

    @staticmethod
    def from_artifact(e: ArtifactError) -> Self:
        """The `From<ArtifactError>`."""
        var out = Self._of(Self.ARTIFACT)
        out.artifact = e.copy()
        return out^

    @staticmethod
    def from_record(e: RecordError) -> Self:
        """The `From<RecordError>`."""
        var out = Self._of(Self.RECORD)
        out.record = e.copy()
        return out^

    @staticmethod
    def from_bad(e: BadVersionsError) -> Self:
        """The `From<BadVersionsError>`."""
        var out = Self._of(Self.BAD_VERSIONS)
        out.bad = e.copy()
        return out^

    @staticmethod
    def from_io(e: IoError) -> Self:
        """The `From<io::Error>`."""
        var out = Self._of(Self.IO)
        out.io = e.copy()
        return out^

    @staticmethod
    def no_update(version: String) -> Self:
        """The record holds no unfinished update to `version`."""
        var out = Self._of(Self.NO_UPDATE)
        out.version = version.copy()
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ARTIFACT:
            writer.write(self.artifact)
        elif self.kind == Self.RECORD:
            writer.write(self.record)
        elif self.kind == Self.BAD_VERSIONS:
            writer.write(self.bad)
        elif self.kind == Self.IO:
            writer.write("cannot use the binary directory: ", self.io)
        else:
            writer.write("the step record holds no unfinished update to ", self.version)


def check_version(version: String) raises IoError:
    """A version names a file: it keeps `is_version` (`InvalidInput` otherwise)."""
    if not is_version(version):
        raise IoError.own(IoError.INVALID_INPUT, "a version that is not a plain file name")


def _link_version(link: String) raises IoError -> Optional[String]:
    """The version `link` points at: the last part of its target, none when it is not there."""
    var target: String
    try:
        target = readlink(link)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return None
        raise e^
    var end = target.byte_length()
    while end > 0 and target.as_bytes()[end - 1] == UInt8(ord("/")):
        end -= 1
    var start = end
    while start > 0 and target.as_bytes()[start - 1] != UInt8(ord("/")):
        start -= 1
    var name = String(target[byte=start:end])
    # A target that names no file (`..`, or nothing) names no version.
    if name == "" or name == "..":
        return None
    return Optional[String](name^)


def _trusts(trusted: List[UInt32], uid: UInt32) -> Bool:
    """Whether `uid` is one of `trusted`."""
    for t in trusted:
        if t == uid:
            return True
    return False


struct Layout(Copyable, Movable):
    """A directory of versions with a `current` and a `previous` link: the updater's own binaries (`Layout.new()`) or the
    unpacked versions of one package (`Layout.package`)."""

    var _dir: String
    var _package: Bool

    def __init__(out self, dir: String, package: Bool):
        self._dir = dir.copy()
        self._package = package

    @staticmethod
    def new(dir: String) -> Self:
        """The updater's binary directory: each version one executable in `versions/`."""
        return Self(dir, False)

    @staticmethod
    def package(dir: String) -> Self:
        """A package directory, `packages/<service>`: each version a sealed tree `<version>/` with its seal `<version>.seal`
        beside it."""
        return Self(dir, True)

    def dir(self) -> String:
        """The directory."""
        return self._dir.copy()

    def current_path(self) -> String:
        """The link the unit runs."""
        return join(self._dir, "current")

    def previous_path(self) -> String:
        """The link to the binary run before the last switch."""
        return join(self._dir, "previous")

    def next_path(self) -> String:
        """The link to the binary a hand-over waits to start."""
        return join(self._dir, String(NEXT_LINK))

    def version_path(self, version: String) -> String:
        """Where version `version` is: `versions/<version>` for the binary directory, `<version>` for a package directory.
        `version` is not checked here."""
        return join(self._dir, self._link_target(version))

    def seal_path(self, version: String) -> String:
        """Where the seal of version `version` of a package directory is: `<version>.seal`. `version` is not checked
        here."""
        return join(self._dir, version + ".seal")

    def _link_target(self, version: String) -> String:
        """What `current` and `previous` hold when they name `version`: relative to the directory."""
        if self._package:
            return version.copy()
        return "versions/" + version

    def current(self) raises IoError -> Optional[String]:
        """The version `current` points at, none before the first switch."""
        return _link_version(self.current_path())

    def previous(self) raises IoError -> Optional[String]:
        """The version `previous` points at."""
        return _link_version(self.previous_path())

    def next(self) raises IoError -> Optional[String]:
        """The version `next` points at, none when no hand-over put it there."""
        return _link_version(self.next_path())

    def set_next(self, version: String) raises IoError:
        """Points `next` at the staged `version`, the link a hand-over starts the binary of. The version must be an
        executable file (`check_binary`). Running it again changes nothing. For the binary directory only."""
        self._expect_kind(False)
        self.check(version)
        self._set_link(String(NEXT_LINK), version)

    def remove_next(self) raises IoError:
        """Removes the link `next`; none there is fine. The directory is synced, so that a removal is not undone by a
        crash."""
        if unlink_if_there(self.next_path()):
            fsync_dir(self._dir)

    def stage(self, version: String, binary: String) raises IoError:
        """Puts `binary` beside the others as version `version`, mode 0755, durably. Changes no link. For the binary
        directory only (`InvalidInput` for a package directory, whose versions are trees: `stage_tree`).

        The version `current` or `previous` points at is refused (`AlreadyExists`) and left as it is: a crash between
        staging over it and the switch would leave the unit, or the binary it falls back to, running a binary that was
        never the one it switched to. The copy is made under a name no version can have (`.<version>.stage`), created
        afresh, so that staging one version never writes over the file of another."""
        self._expect_kind(False)
        self._check_stageable(version)
        var versions = join(self._dir, "versions")
        mkdir_p(versions)
        var tmp = join(versions, "." + version + ".stage")
        # What an earlier staging of this version left when it crashed; a directory there is not one, and is an error.
        _ = unlink_if_there(tmp)
        copy_new_file(binary, tmp, 0o755)
        rename(tmp, self.version_path(version))
        fsync_dir(versions)

    def stage_tree(self, version: String, tree: String) raises IoError:
        """Moves the directory `tree` in as version `version` of a package directory, durably, and changes no link. For a
        package directory only (`InvalidInput` for the binary directory). `tree` must be a real directory named `.stage-*`
        directly in the package directory (`InvalidInput` otherwise, before anything is touched): so it is never a version,
        never the destination and never inside one. The caller writes `<version>.seal` first, so a version directory never
        exists without its seal.

        The refusals of `stage` hold: the version `current` or `previous` points at is refused and left as it is, and only
        `<version>` is written: a `<version>` directory already there, staged before and never switched to or left by a
        crash, is removed before the rename, and no other version is touched."""
        self._expect_kind(True)
        self._check_stageable(version)
        var cut = tree.rfind("/").or_else(-1)
        var parent = String(".")
        var name = tree.copy()
        if cut >= 0:
            parent = String(tree[byte=:cut])
            name = String(tree[byte = cut + 1 :])
        var is_dir = False
        try:
            var found = lstat(tree)
            is_dir = Bool(found) and found.value().kind == FileKind.DIRECTORY
        except:
            is_dir = False
        if not (name.startswith(".stage-") and parent == self._dir and is_dir):
            raise IoError.own(
                IoError.INVALID_INPUT,
                "a package version is staged from a .stage-* directory of the package directory",
            )
        var at = self.version_path(version)
        remove_tree(at)
        rename(tree, at)
        fsync_dir(self._dir)

    def _check_stageable(self, version: String) raises IoError:
        """The version is a plain name that `current` and `previous` do not point at."""
        self.check_name(version)
        if self.in_place(version):
            raise IoError.own(
                IoError.ALREADY_EXISTS,
                "the version `current` or `previous` points at is not staged over",
            )

    def check_name(self, version: String) raises IoError:
        """A version keeps `is_version` (`InvalidInput` otherwise), and is short enough that every name the layout derives
        from it fits in `MAX_NAME` bytes (`InvalidFilename` otherwise): the longest is `.<version>.seal.tmp` in a package
        directory and `.<version>.stage` in the binary directory. In a package directory it is also none of the directory's
        own names: not `current` or `previous`, and not ending in `.seal` or `.tmp`, so that a version can never be a link,
        a seal or a temporary file."""
        check_version(version)
        var affix = BINARY_AFFIX
        var longest = String("`.<version>.stage`")
        if self._package:
            affix = PACKAGE_AFFIX
            longest = "`.<version>.seal.tmp`"
        if version.byte_length() + affix > MAX_NAME:
            raise IoError.own(
                IoError.INVALID_FILENAME,
                "a version of "
                + String(version.byte_length())
                + " bytes is too long for the names the layout puts beside it: "
                + longest
                + " would pass "
                + String(MAX_NAME)
                + " bytes",
            )
        var own = version == "current" or version == "previous" or version.endswith(".seal") or version.endswith(".tmp")
        if self._package and own:
            raise IoError.own(
                IoError.INVALID_INPUT,
                "a version may not be a name the package directory holds for itself",
            )

    def expect_package(self) raises IoError:
        """`InvalidInput` unless this is a package directory."""
        self._expect_kind(True)

    def _expect_kind(self, package: Bool) raises IoError:
        if self._package != package:
            raise IoError.own(
                IoError.INVALID_INPUT,
                "a binary directory stages files and a package directory stages trees",
            )

    def switch(self, version: String) raises IoError:
        """Points `current` at the staged `version` and `previous` at what `current` was. Running it again changes
        nothing. The version must be an executable file (binary directory) or a sealed tree that still has its seal's
        digest (`check_tree`)."""
        self.check(version)
        var before = self.current()
        if before and before.value() == version:
            return
        if before:
            self._set_link("previous", before.value())
        self._set_link("current", version)

    def check(self, version: String) raises IoError:
        """What a switch to `version` requires, by the kind of layout."""
        if self._package:
            self.check_tree(version)
        else:
            self.check_binary(version)

    def check_binary(self, version: String) raises IoError:
        """`versions/<version>` is a regular file with an execute bit, not a link (dangling or not) and not a directory:
        what staging makes. `NotFound` when there is nothing, `InvalidData` when it is something else."""
        check_version(version)
        var found = lstat(self.version_path(version))
        if not found:
            raise IoError.os(2)
        var st = found.value()
        if st.kind != FileKind.REGULAR or (st.mode & 0o111) == 0:
            raise IoError.own(IoError.INVALID_DATA, "versions/" + version + " is not an executable file")

    def check_tree(self, version: String) raises IoError:
        """Version `version` of a package directory is whole: `<version>` is a real directory (not a link, dangling or not)
        owned by root or the running user and closed to group and others, every entry in it is a regular file or a
        directory under the trust rules of `Staged.check_as`, its seal `<version>.seal` exists and parses, and the tree's
        digest equals the seal's `tree_digest`. `NotFound` when there is no `<version>`, `InvalidData` when it is anything
        else, and an I/O error as it came (it says nothing about the tree: the caller tries again). For a package
        directory only (`InvalidInput` otherwise)."""
        self.check_tree_as(version, trusted_owners(), HostOwner())

    def check_tree_as[O: OwnerOf](self, version: String, trusted: List[UInt32], owner: O) raises IoError:
        """`check_tree` with the trusted owners and the way an owner is read given, so that a test can refuse a foreign
        owner without a second user."""
        self._expect_kind(True)
        self.check_name(version)
        var dir = self.version_path(version)
        var found = lstat(dir)
        if not found:
            raise IoError.os(2)
        var st = found.value()
        # One comparison: a real directory, a trusted owner, closed to group and others.
        if st.kind != FileKind.DIRECTORY or not _trusts(trusted, owner.owner(st).uid) or (st.mode & 0o022) != 0:
            raise IoError.own(
                IoError.INVALID_DATA,
                version + " is not a directory owned by root or the updater and closed to group and others",
            )
        var bytes: List[UInt8]
        try:
            bytes = read_seal(self.seal_path(version))
        except e:
            if e.kind == IoError.NOT_FOUND:
                raise IoError.own(IoError.INVALID_DATA, version + " has no seal")
            raise e^
        var seal: Seal
        try:
            seal = Seal.parse(Span(bytes))
        except e:
            raise IoError.own(IoError.INVALID_DATA, version + ".seal: " + String(e))
        var digest: String
        try:
            digest = walk(dir, True, trusted, owner).digest.copy()
        except e:
            if e.kind == ArtifactError.IO:
                raise e.io.copy()
            raise IoError.own(IoError.INVALID_DATA, version + ": " + String(e))
        if digest != seal.tree_digest():
            raise IoError.own(
                IoError.INVALID_DATA,
                version
                + " changed after it was sealed: it was "
                + seal.tree_digest()
                + ", it is "
                + digest,
            )

    def in_place(self, version: String) raises IoError -> Bool:
        """Whether `current` or `previous` points at `version`."""
        var now = self.current()
        var before = self.previous()
        return (Bool(now) and now.value() == version) or (Bool(before) and before.value() == version)

    def _set_link(self, name: String, version: String) raises IoError:
        var tmp = join(self._dir, name + ".tmp")
        _ = unlink_if_there(tmp)
        symlink(self._link_target(version), tmp)
        rename(tmp, join(self._dir, name))
        fsync_dir(self._dir)
