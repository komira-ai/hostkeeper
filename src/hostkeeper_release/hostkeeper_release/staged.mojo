# =============================================================================
# staged.mojo -- a manifest against the tree its installer staged.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/staged.rs: the hook program is a
# regular file of the tree, and every `place` source a regular file (a directory
# too, for a file entry), each reached through no link. The tree is read by the
# caller: `check_staged` asks it what each path is, and each leading part of a
# path is asked before the path, so a link part way is found before anything
# below it is asked.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_proto.release import Manifest

from hostkeeper_release.manifest import PLACE_UNIT


@fieldwise_init
struct TreeEntry(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a path of the staged tree is, read without following a link."""

    var _value: Int

    comptime FILE = TreeEntry(0)
    """A regular file."""
    comptime DIRECTORY = TreeEntry(1)
    """A directory."""
    comptime LINK = TreeEntry(2)
    """A symbolic link, whatever it points at."""
    comptime OTHER = TreeEntry(3)
    """Anything else: a device, a fifo, a socket."""
    comptime MISSING = TreeEntry(4)
    """Nothing is there."""

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("File")
        elif self._value == 1:
            writer.write("Directory")
        elif self._value == 2:
            writer.write("Link")
        elif self._value == 3:
            writer.write("Other")
        else:
            writer.write("Missing")

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct TreeProblem(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """What is wrong with a path of the tree, at the part of it named."""

    comptime MISSING: Int = 0
    """The part is not in the tree."""
    comptime LINK: Int = 1
    """The part is a link."""
    comptime NOT_A_DIRECTORY: Int = 2
    """A leading part is not a directory."""
    comptime KIND: Int = 3
    """The path is not of a kind it may be."""

    var kind: Int
    """One of the kinds above."""
    var part: String
    """The part named, for every kind but `KIND`."""
    var directory: Bool
    """Whether a directory was allowed, for `KIND`."""

    def __init__(out self, kind: Int, part: String, directory: Bool):
        self.kind = kind
        self.part = part.copy()
        self.directory = directory

    @staticmethod
    def missing(part: String) -> Self:
        """The part `part` is not in the tree."""
        return Self(Self.MISSING, part, False)

    @staticmethod
    def link(part: String) -> Self:
        """The part `part` is a link."""
        return Self(Self.LINK, part, False)

    @staticmethod
    def not_a_directory(part: String) -> Self:
        """The leading part `part` is not a directory."""
        return Self(Self.NOT_A_DIRECTORY, part, False)

    @staticmethod
    def kind_(directory: Bool) -> Self:
        """The path is not a regular file, or a directory when `directory` allows one."""
        return Self(Self.KIND, "", directory)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MISSING:
            writer.write("is not in the tree: ", self.part, " is missing")
        elif self.kind == Self.LINK:
            writer.write("passes through the link ", self.part)
        elif self.kind == Self.NOT_A_DIRECTORY:
            writer.write("passes through ", self.part, ", which is not a directory")
        else:
            writer.write("is not a regular file")
            if self.directory:
                writer.write(" or a directory")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct StagedError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a manifest is refused against the staged tree."""

    comptime HOOK_PROGRAM: Int = 0
    """The hook program is not a regular file of the tree reached through no link."""
    comptime PLACE_SOURCE: Int = 1
    """A `place` source is not a file of the tree reached through no link."""

    var kind: Int
    """One of the kinds above."""
    var program: String
    """The program, for `HOOK_PROGRAM`."""
    var entry: String
    """The source, for `PLACE_SOURCE`."""
    var why: TreeProblem
    """What is wrong with it."""

    def __init__(out self, kind: Int, program: String, entry: String, var why: TreeProblem):
        self.kind = kind
        self.program = program.copy()
        self.entry = entry.copy()
        self.why = why^

    @staticmethod
    def hook_program(program: String, var why: TreeProblem) -> Self:
        """The hook program `program` breaks the rule `why`."""
        return Self(Self.HOOK_PROGRAM, program, "", why^)

    @staticmethod
    def place_source(entry: String, var why: TreeProblem) -> Self:
        """The `place` source `entry` breaks the rule `why`."""
        return Self(Self.PLACE_SOURCE, "", entry, why^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.HOOK_PROGRAM:
            writer.write("hook.command names the program ", debug_str(self.program), ", which ", self.why)
        else:
            writer.write("the place source ", debug_str(self.entry), " ", self.why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait StagedTree:
    """The staged tree, as the caller reads it."""

    def entry(mut self, path: String) -> TreeEntry:
        """What `path`, relative to the version's `tree/`, is, read without following a link."""
        ...


def _reached(part: String, found: TreeEntry) raises TreeProblem -> TreeEntry:
    if found == TreeEntry.MISSING:
        raise TreeProblem.missing(part)
    if found == TreeEntry.LINK:
        raise TreeProblem.link(part)
    return found


def _walk[T: StagedTree](path: String, directory: Bool, mut tree: T) raises TreeProblem:
    """Asks each leading part of `path`, then `path` itself: every leading part a directory, and `path` a regular
    file, or a directory when `directory` allows one.
    """
    var bytes = path.as_bytes()
    for at in range(len(bytes)):
        if bytes[at] == 47:
            var part = String(path[byte=0:at])
            if _reached(part, tree.entry(part)) != TreeEntry.DIRECTORY:
                raise TreeProblem.not_a_directory(part)
    var found = _reached(path, tree.entry(path))
    if found == TreeEntry.FILE or (found == TreeEntry.DIRECTORY and directory):
        return
    raise TreeProblem.kind_(directory)


def check_staged[T: StagedTree](manifest: Manifest, mut tree: T) raises StagedError:
    """Checks the hook program and every `place` source of `manifest` against the tree `tree` reads. A unit source and
    the program must be regular files; a file source may also be a directory.
    """
    if manifest.hook:
        ref hook = manifest.hook.value()
        if len(hook.command) > 0:
            var program = hook.command[0].copy()
            try:
                _walk(program, False, tree)
            except why:
                raise StagedError.hook_program(program, why^)
    for i in range(len(manifest.place)):
        ref place = manifest.place[i]
        var directory = place.kind != PLACE_UNIT
        try:
            _walk(place.source, directory, tree)
        except why:
            raise StagedError.place_source(place.source, why^)
