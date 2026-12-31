# =============================================================================
# package_dirs.mojo -- the start's setting of the modes of the directories that keep packages to the store's layout.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/package_dirs.rs ([`hostkeeper_install.version`] gives the modes and the reason for
# each): the packages directory and each service directory in it `PACKAGES_MODE` and `SERVICE_MODE` (0711, passed through by
# every user, listed by root alone), each version an installer published `VERSION_MODE` (0700, root's alone: it holds the
# package file and a copy of its tree), and each version an earlier release unpacked from hostkeeper's own archive, which its
# service runs from as its own user, `ARCHIVE_VERSION_MODE` (0555, as that release made it).
#
# Earlier releases left these directories otherwise: one left everything open (the packages and service directories 0755, every
# version 0555), and the next closed everything to root (0700), the archive versions too, so that a service run as its own user
# from one could not start again. At each start, before anything is staged, the daemon gives each directory whose mode is not
# its layout's that mode:
#
#   * the packages directory, then each directory in it (a service directory);
#   * in each service directory, each directory not named with a leading `.`: an archive version when it holds a regular file
#     `manifest.toml` and nothing named `target.json` (what the archive's unpack made, and what no installer makes), otherwise a
#     published version;
#   * a directory named with a leading `.` (a publish or a prune under way) is closed (0700) when its group or others can reach
#     it, and otherwise left as it is;
#   * a regular file in the packages directory or in a service directory (a seal, a seal being written, a download) is closed to
#     its owner, its group's and others' bits cleared, when they have any;
#   * then the apt work directories' parent and the mirrors' parent beside the packages directory are closed (0700) the same way.
#
# Nothing below a version directory is changed: the modes there are part of the tree digest its seal holds. A link (`current`,
# `previous`), anything that is neither a directory nor a regular file, and an entry that is not there are left as they are; a
# version whose top cannot be looked at is left as it is and is a failure. What it set is said in one log line, and what it
# could not set is the alert `ALERT_START`; the start goes on either way. The services whose archive version `current` names it
# gave `ARCHIVE_VERSION_MODE` are in its answer: their run units could not start while the version was closed, so the start
# starts them again (`run_units`).
#
# Deviations from the Rust:
#   * A path is a `String`; `Path::file_name` is the text after the last `/`.
#   * The wanted-mode closure of `set_when` is the one function `_set_when(dir, done, mode, closing)`: `give` passes the mode
#     its layout wants and `closing` False (a directory of another mode is set to `mode`); `close` passes `CLOSED` and `closing`
#     True (a directory its group or others can reach is set to `CLOSED`).
#   * `fs::symlink_metadata` raising `NotFound` is `lstat` answering `None`.
#   * The paths of a listing are in byte order of the names (`list_names`), which is the order `PathBuf`s sort in for entries of
#     one directory.
# =============================================================================

from libc.path_calls import FileKind, FileStat

from hostkeeper_install.version import ARCHIVE_VERSION_MODE, PACKAGES_MODE, SERVICE_MODE, VERSION_MODE
from hostkeeper_steps._sys import IoError, chmod, join, list_names, lstat, readlink

from hostkeeper_daemon.alerts import ALERT_START
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.ports import DaemonPorts

comptime CLOSED: Int = 0o700
"""The mode the start gives a directory beside the packages directory, or a directory under way in a service directory, that its
group or others can reach."""
comptime ARCHIVE_MANIFEST = "manifest.toml"
"""The file at the top of an archive version: the archive's own manifest."""
comptime _CURRENT = "current"
"""The link in a service directory to the version the host runs."""
comptime _TARGET_FILE = "target.json"
"""The file at the top of a version an installer published."""


struct ModeSet(Copyable, Equatable, Movable):
    """A directory or file whose mode was set, with the mode it was given."""

    var path: String
    var mode: Int

    def __init__(out self, path: String, mode: Int):
        self.path = path.copy()
        self.mode = mode

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.mode == other.mode

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DirFailure(Copyable, Movable):
    """A directory that could not be looked at, listed or set, and why."""

    var path: String
    var error: IoError

    def __init__(out self, path: String, var error: IoError):
        self.path = path.copy()
        self.error = error^


struct DirSet(Copyable, Movable):
    """What `set_dirs` did (the Rust `Set`)."""

    var set: List[ModeSet]
    """The directories and files whose mode was set, outermost first, each with the mode it was given."""
    var opened: List[String]
    """The services, by the name of their directory, whose archive version `current` names was given `ARCHIVE_VERSION_MODE`, in
    name order, each once."""
    var failed: List[DirFailure]
    """The directories that could not be looked at, listed or set, and why."""

    def __init__(out self):
        self.set = List[ModeSet]()
        self.opened = List[String]()
        self.failed = List[DirFailure]()


struct PackageDirs(Copyable, Equatable, Movable):
    """What the start did to the package directories: `DirSet.set` and `DirSet.opened` of `set_dirs`."""

    var set: List[ModeSet]
    """The directories and files whose mode was set, outermost first, each with the mode it was given."""
    var opened: List[String]
    """The services whose archive version `current` names was opened to their users."""

    def __init__(out self):
        self.set = List[ModeSet]()
        self.opened = List[String]()

    def __init__(out self, var set: List[ModeSet], var opened: List[String]):
        self.set = set^
        self.opened = opened^

    def __eq__(self, other: Self) -> Bool:
        return self.set == other.set and self.opened == other.opened

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _octal4(mode: Int) -> String:
    """`{mode:04o}`: the mode in octal, at least four digits, zero-padded."""
    var digits = String()
    var rest = mode
    if rest == 0:
        digits = String("0")
    while rest > 0:
        var shifted = String(rest % 8) + digits
        digits = shifted^
        rest = rest // 8
    while digits.byte_length() < 4:
        var padded = String("0") + digits
        digits = padded^
    return digits^


def _file_name(path: String) -> String:
    """The last component of `path` (`Path::file_name`)."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return path.copy()
    return String(path[byte = cut + 1 :])


def set_package_dirs[P: DaemonPorts](ctx: Ctx[P]) -> PackageDirs:
    """Sets the modes of the daemon's package directories and of the apt work directories' and mirrors' parents (the module
    header), says so, and answers what it set."""
    var dirs = ctx.ports.repository_port().dirs.copy()
    var beside = List[String]()
    beside.append(dirs.work.copy())
    beside.append(dirs.mirror.copy())
    var done = set_dirs(ctx.dirs.packages, beside)
    if len(done.set) > 0:
        var paths = String()
        for i in range(len(done.set)):
            if i > 0:
                paths += " "
            paths += done.set[i].path + "=" + _octal4(done.set[i].mode)
        ctx.log(
            "level=info set the package directories an earlier release left otherwise to the modes of the store's layout: "
            + paths
        )
    if len(done.failed) > 0:
        var failed = String()
        for i in range(len(done.failed)):
            if i > 0:
                failed += "; "
            failed += done.failed[i].path + ": " + String(done.failed[i].error)
        ctx.alert(
            String(ALERT_START),
            "a package directory was not given the mode of the store's layout: " + failed,
        )
    return PackageDirs(done.set.copy(), done.opened.copy())


def set_dirs(packages: String, beside: List[String]) -> DirSet:
    """Sets `packages`, each directory in it and each directory in those to their layout's modes, then closes each of `beside`
    (the module header), each one before what is in it."""
    var done = DirSet()
    if give(packages, PACKAGES_MODE, done):
        for service in subdirs(packages, done):
            if give(service, SERVICE_MODE, done):
                for version in subdirs(service, done):
                    set_version(service, version, done)
    for dir in beside:
        _ = close(dir, done)
    return done^


def set_version(service: String, version: String, mut done: DirSet):
    """Gives the entry `version` of `service`, when it is a directory, the mode of its kind, or closes it when it is under way
    (a leading `.`) or a regular file (a seal, a download). A link (`current`, `previous`) and an entry gone since the listing
    are left as they are."""
    var meta: Optional[FileStat]
    try:
        meta = lstat(version)
    except e:
        done.failed.append(DirFailure(version, e^))
        return
    if not meta:
        return
    var kind = meta.value().kind
    if kind == FileKind.REGULAR:
        _ = close(version, done)
        return
    if kind != FileKind.DIRECTORY:
        return
    if _file_name(version).startswith("."):
        _ = close(version, done)
        return
    var archive: Bool
    try:
        archive = is_archive(version)
    except e:
        done.failed.append(DirFailure(version, e^))
        return
    if archive:
        var before = len(done.set)
        _ = give(version, ARCHIVE_VERSION_MODE, done)
        var opened = len(done.set) > before and is_current(service, version)
        var name = _file_name(service)
        if opened and name not in done.opened:
            done.opened.append(name^)
    else:
        _ = give(version, VERSION_MODE, done)


def is_current(service: String, version: String) -> Bool:
    """Whether `service`'s `current` link names `version` (the version its run units start from)."""
    try:
        return readlink(join(service, _CURRENT)) == _file_name(version)
    except:
        return False


def _found(version: String, name: String) raises IoError -> Optional[FileStat]:
    """What is at `version/name`, a link not followed; `None` when nothing is."""
    return lstat(join(version, name))


def is_archive(version: String) raises IoError -> Bool:
    """Whether the directory `version` is an archive version: a regular file `ARCHIVE_MANIFEST` at its top and nothing named
    `target.json`. Anything else is not one; a top that cannot be looked at is an error."""
    var manifest = _found(version, ARCHIVE_MANIFEST)
    if not manifest or manifest.value().kind != FileKind.REGULAR:
        return False
    return not Bool(_found(version, _TARGET_FILE))


def give(dir: String, mode: Int, mut done: DirSet) -> Bool:
    """Sets `dir` to `mode` when it is a directory of another mode, and answers whether it is a directory (to look into). A
    failure is kept in `done`."""
    return _set_when(dir, done, mode, False)


def close(dir: String, mut done: DirSet) -> Bool:
    """Sets `dir` to `CLOSED` when it is a directory its group or others can reach, and answers whether it is a directory. A
    failure is kept in `done`."""
    return _set_when(dir, done, CLOSED, True)


def _set_when(dir: String, mut done: DirSet, mode: Int, closing: Bool) -> Bool:
    """Sets `dir` to the mode wanted for its present mode, if any, when it is a directory, and answers whether it is one: with
    `closing` False a directory of a mode other than `mode` is set to it, with `closing` True a directory its group or others can
    reach is set to `mode`. A regular file at `dir` is closed to its owner instead (its group's and others' bits cleared, and any
    set-id or sticky bit with them, when it has any of the first two), and is not a directory; anything else is left as it is. A
    directory that is not there is not one; a failure to look or to set is kept in `done`, and is not one."""
    var looked: Optional[FileStat]
    try:
        looked = lstat(dir)
    except e:
        done.failed.append(DirFailure(dir, e^))
        return False
    if not looked:
        return False
    var meta = looked.value()
    var found = meta.mode & 0o7777
    var is_dir = meta.kind == FileKind.DIRECTORY
    var wanted = Optional[Int]()
    if is_dir:
        if closing:
            if found & 0o077 != 0:
                wanted = Optional[Int](mode)
        elif found != mode:
            wanted = Optional[Int](mode)
    elif meta.kind == FileKind.REGULAR:
        if found & 0o077 != 0:
            wanted = Optional[Int](found & 0o700)
    if wanted:
        try:
            chmod(dir, wanted.value())
        except e:
            done.failed.append(DirFailure(dir, e^))
            return False
        done.set.append(ModeSet(dir, wanted.value()))
    return is_dir


def subdirs(dir: String, mut done: DirSet) -> List[String]:
    """The entries of `dir` as full paths, in name order (each looked at by the caller); one that cannot be listed is kept in
    `done` and has none."""
    var out = List[String]()
    try:
        for name in list_names(dir):
            out.append(join(dir, name))
    except e:
        done.failed.append(DirFailure(dir, e^))
        return List[String]()
    return out^
