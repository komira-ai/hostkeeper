# =============================================================================
# program.mojo -- the hook program of a native package's entry (packages-native.md section 10.2), resolved in the tree as
# the installed system would.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/program.rs. The manifest's `hook.command` names the program by the absolute path
# the package installs it at (`/usr/bin/tierstore` in `["/usr/bin/tierstore", "update-hook"]`), and the daemon runs that
# file's copy in the version's extracted tree, `tree/usr/bin/tierstore`, which the seal covers.
#
# `resolve` finds the file the path names in a tree as the installed system would: each link met on the way is followed
# inside the tree, an absolute target from the tree's root and a relative one from the link's directory, and `..` never
# climbs above the root, as in a `chroot`. `check` also asks that the file be a regular file with an execute bit: the one rule
# on a native hook, checked at `stage`, against the bytes the package installs.
#
# Deviations from the Rust: a path is a `String` (the answer relative to the tree is `""` for the root, the Rust empty
# `PathBuf`), and `ProgramError` is one struct with a kind and the Rust `Display` text.
# =============================================================================

from libc.path_calls import FileKind, FileStat

from hostkeeper_install._sys import join, lstat, readlink

comptime MAX_LINKS: Int = 40
"""The most links followed while one path is resolved, as Linux's `MAXSYMLINKS`."""


struct ProgramError(Copyable, Equatable, Movable, Writable):
    """Why a hook program is not a file the package installs."""

    comptime NOT_ABSOLUTE: Int = 0
    """The program is not an absolute path."""
    comptime MISSING: Int = 1
    """The program is not a file the package installs."""
    comptime LOOP: Int = 2
    """The program passes through more than `MAX_LINKS` links."""
    comptime NOT_FILE: Int = 3
    """The program is not a regular file."""
    comptime NOT_EXECUTABLE: Int = 4
    """The program has no execute bit."""
    var kind: Int
    """Which refusal this is."""
    var program: String
    """The program, as the manifest names it."""

    def __init__(out self, kind: Int, program: String):
        self.kind = kind
        self.program = program.copy()

    @staticmethod
    def not_absolute(program: String) -> Self:
        return Self(Self.NOT_ABSOLUTE, program)

    @staticmethod
    def missing(program: String) -> Self:
        return Self(Self.MISSING, program)

    @staticmethod
    def loop(program: String) -> Self:
        return Self(Self.LOOP, program)

    @staticmethod
    def not_file(program: String) -> Self:
        return Self(Self.NOT_FILE, program)

    @staticmethod
    def not_executable(program: String) -> Self:
        return Self(Self.NOT_EXECUTABLE, program)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.program == other.program

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_ABSOLUTE:
            writer.write(self.program, " is not an absolute path")
        elif self.kind == Self.MISSING:
            writer.write(self.program, " is not a file the package installs")
        elif self.kind == Self.LOOP:
            writer.write(self.program, " passes through more than ", MAX_LINKS, " links in the package")
        elif self.kind == Self.NOT_FILE:
            writer.write(self.program, " is not a regular file in the package")
        else:
            writer.write(self.program, " is not executable in the package")


def _names(path: String) -> List[String]:
    """The plain and `..` components of `path`, in order; `.` and empty parts are no component."""
    var out = List[String]()
    for part in path.split("/"):
        var name = String(part)
        if name.byte_length() > 0 and name != ".":
            out.append(name^)
    return out^


def _parent(at: String) -> String:
    """`at` without its last component (`PathBuf::pop`); nothing is above the root."""
    var cut = at.rfind("/").or_else(-1)
    if cut < 0:
        return String()
    return String(at[byte=:cut])


def _below(tree: String, rel: String) -> String:
    """Where the tree-relative `rel` is on the disk; `""` is the tree itself."""
    if rel.byte_length() == 0:
        return tree.copy()
    return join(tree, rel)


def resolve(tree: String, program: String) raises ProgramError -> String:
    """The path, relative to `tree` and holding no link, of the file the absolute `program` names in it; `program` itself
    when no link is on its way."""
    if not program.startswith("/"):
        raise ProgramError.not_absolute(program)
    # The components still to walk, the next one last; and the real directories walked so far.
    var pending = List[String]()
    var parts = _names(program)
    for i in range(len(parts) - 1, -1, -1):
        pending.append(parts[i].copy())
    var at = String()
    var links = 0
    while len(pending) > 0:
        var name = pending.pop()
        if name == "..":
            at = _parent(at)
            continue
        var next = name.copy()
        if at.byte_length() > 0:
            next = join(at, name)
        var kind = FileKind.OTHER
        var seen = False
        try:
            var st = lstat(_below(tree, next))
            if st:
                kind = st.value().kind
                seen = True
        except:
            pass
        if not seen:
            raise ProgramError.missing(program)
        if kind != FileKind.SYMLINK:
            if len(pending) > 0 and kind != FileKind.DIRECTORY:
                raise ProgramError.missing(program)
            at = next^
            continue
        links += 1
        if links > MAX_LINKS:
            raise ProgramError.loop(program)
        var target: String
        try:
            target = readlink(_below(tree, next))
        except:
            raise ProgramError.missing(program)
        # The rest of the path is walked after the link's target. An absolute target starts again at the tree's root; a
        # relative one from the link's directory, `at` as it is.
        var rest = List[String]()
        for i in range(len(pending) - 1, -1, -1):
            rest.append(pending[i].copy())
        var walk = _names(target)
        walk.extend(rest^)
        pending = List[String]()
        for i in range(len(walk) - 1, -1, -1):
            pending.append(walk[i].copy())
        if target.startswith("/"):
            at = String()
    return at^


def check(tree: String, program: String) raises ProgramError -> String:
    """`resolve`, then the rule of a hook program: a regular file with an execute bit. Answers the path relative to `tree`."""
    var rel = resolve(tree, program)
    var st = Optional[FileStat]()
    try:
        st = lstat(_below(tree, rel))
    except:
        pass
    if not st:
        raise ProgramError.missing(program)
    if st.value().kind != FileKind.REGULAR:
        raise ProgramError.not_file(program)
    if (st.value().mode & 0o111) == 0:
        raise ProgramError.not_executable(program)
    return rel^
