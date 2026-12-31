# =============================================================================
# layout.mojo -- the state directories the daemon owns.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/layout.rs. On Linux `hostkeeper.tmpfiles.conf` makes the directories at boot; a Mac
# has no tmpfiles, so the daemon makes the ones it is missing at each start, with the modes that file gives them. The state
# directory (and its lock) is made by `state_lock`. The daemon's run directory, `RUN_SUBDIR` in the platform's run directory
# (`/run/hostkeeper`), is made or set mode 0700 at each start. The config directory is the installer's, and a missing config
# is an error of its own.
#
# Named like the Rust module: `hostkeeper_steps.layout` is another package's.
#
# Deviations from the Rust:
#   * The missing parents are made by a recursion of this module at mode 0755 exactly as `DirBuilder::recursive(true).mode(0o755)`
#     does (`create_dir_all`), where `hostkeeper_steps._sys.mkdir_p` would leave the mode to the umask.
#   * Paths are `String`s; the parent of a path is cut at its last `/` as `Path::parent` does (`unwrap_or` the path itself for
#     the root).
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_install.version import PACKAGES_MODE
from hostkeeper_steps._sys import IoError, chmod, join, lstat

from hostkeeper_daemon._sys import mkdir_mode
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError

comptime HOOKS_DIR = "hooks"
"""The name of the directory of the update hooks' records, beside the state directory (`/var/lib/updater/hooks`)."""

comptime RUN_SUBDIR = "hostkeeper"
"""The daemon's directory in the platform's run directory."""


def ensure_state_dirs(settings: Settings) raises StartError:
    """Makes the packages directory (mode `PACKAGES_MODE`, 0711) and the hooks directory (0700) when they are missing, and the parents they need (0755). A directory that exists is left as it is here, its mode and contents included. Something at either path that is not a directory, a link included, stops the start. Then the daemon's run directory is made, or set, mode 0700; something there that is not a directory stops the start too."""
    try:
        ensure_dir(settings.packages_dir, PACKAGES_MODE)
    except e:
        raise StartError.io(settings.packages_dir, e)
    var hooks = _join_path(_parent(settings.state_dir), HOOKS_DIR)
    try:
        ensure_dir(hooks, 0o700)
    except e:
        raise StartError.io(hooks, e)
    var run = join(settings.run_dir, RUN_SUBDIR)
    try:
        make_private(run)
    except e:
        raise StartError.io(run, e)


def ensure_dir(dir: String, mode: Int) raises IoError:
    """Makes `dir` with `mode` (its missing parents 0755) when it is missing; one that exists is left as it is. Something there that is not a directory (a file or a link) is an `AlreadyExists` error."""
    _make_all(_parent(dir), 0o755)
    var made = mkdir_mode(dir, mode)
    var is_dir = False
    try:
        var found = lstat(dir)
        is_dir = Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        is_dir = False
    if not is_dir:
        raise IoError.own(IoError.ALREADY_EXISTS, dir + " is not a directory (a file or a link)")
    if made:
        chmod(dir, mode)


def _make_all(dir: String, mode: Int) raises IoError:
    """`DirBuilder::recursive(true).mode(mode).create(dir)`: `dir` and its missing parents; what is already there is fine."""
    if dir == "":
        return
    var parent = _parent(dir)
    if parent != dir:
        _make_all(parent, mode)
    _ = mkdir_mode(dir, mode)


def _parent(path: String) -> String:
    """`Path::parent` with `unwrap_or(path)`: the path without its last part; the path itself for the root; empty for a bare name."""
    var end = path.byte_length()
    while end > 1 and path.as_bytes()[end - 1] == UInt8(ord("/")):
        end -= 1
    if end <= 1:
        return path.copy()
    var cut = String(path[byte=:end]).rfind("/").or_else(-1)
    if cut < 0:
        return String()
    if cut == 0:
        return String("/")
    var head = String(path[byte=:cut])
    var keep = head.byte_length()
    while keep > 1 and head.as_bytes()[keep - 1] == UInt8(ord("/")):
        keep -= 1
    return String(head[byte=:keep])


def _join_path(dir: String, name: String) -> String:
    """`Path::join`: a bare `name` for an empty `dir`."""
    if dir == "":
        return name.copy()
    return join(dir, name)
