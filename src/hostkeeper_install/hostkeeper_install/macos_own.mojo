# =============================================================================
# macos_own.mojo -- hostkeeper's own `.pkg` (packages-native.md section 10.4): the service `hostkeeper` with the identifier of
# the daemon's launchd label (`identifier`). The installer holds it to no rule a package does not keep; this module names it
# (`is_own`) and lists the entries that `cargo xtask release macos-pkg` lays out: the paths of `files`, the log directory, and
# the directories above them, each of the kind and the mode it lists.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/own.rs.
#
# Deviations from the Rust: `list` answers a `Tree` of `macos_tree` (the Rust `BTreeMap<String, (Kind, u32)>`), with the
# owner and group of each entry `0`; `dirs` answers a sorted `List[String]`; `files` answers two lists (the paths and their modes).
# =============================================================================

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.plist import DAEMON_LOG_DIR, INSTALLED_BINARY

from hostkeeper_install._path import insert_sorted
from hostkeeper_install.host import Kind, Meta
from hostkeeper_install.macos_payload import plist_path
from hostkeeper_install.macos_tree import Tree

comptime SERVICE = "hostkeeper"
"""The service whose package is hostkeeper's own."""
comptime POSTINSTALL = "postinstall"
"""The script of the package, in the component's `Scripts` and in its `PackageInfo`, which loads the daemon's job."""
comptime DIR_MODE: Int = 0o755
"""The mode of each directory of the list: what macOS gives the directories above them."""
comptime GH_PATH = "/usr/local/lib/hostkeeper/gh"
"""Where the package installs the pinned `gh`."""
comptime TRUSTED_ROOT_PATH = "/usr/local/lib/hostkeeper/trusted_root.json"
"""Where the package installs the Sigstore trusted root."""
comptime NEWSYSLOG_PATH = "/private/etc/newsyslog.d/hostkeeper.conf"
"""Where the package installs the newsyslog entries of the daemon's output files."""


def identifier() -> String:
    """The package's identifier: the daemon's launchd label."""
    return Label.daemon().as_str()


def is_own(service: String, package: String) -> Bool:
    """Whether a package of `service` with the identifier `package` is hostkeeper's own."""
    return service == SERVICE and package == identifier()


def file_paths() -> List[String]:
    """The paths of the files of the list: the daemon binary, the daemon's plist, the newsyslog entries, `gh` and the trusted
    root."""
    var out = List[String]()
    out.append(String(INSTALLED_BINARY))
    out.append(plist_path(Label.daemon()))
    out.append(String(NEWSYSLOG_PATH))
    out.append(String(GH_PATH))
    out.append(String(TRUSTED_ROOT_PATH))
    return out^


def file_modes() -> List[Int]:
    """The modes of `file_paths`, in the same order."""
    return [0o755, 0o644, 0o644, 0o755, 0o644]


def log_dir() -> String:
    """The log directory of the daemon's output files, as the payload lists it (under `/private`)."""
    return "/private" + String(DAEMON_LOG_DIR)


def _above(path: String, mut dirs: List[String]):
    var parent = path.copy()
    while True:
        var cut = parent.rfind("/").or_else(-1)
        if cut <= 0:
            return
        var above = String(parent[byte=:cut])
        insert_sorted(dirs, above)
        parent = above^


def dirs() -> List[String]:
    """The directories of `list`: the log directory and every directory above a file or it, sorted."""
    var out = List[String]()
    for path in file_paths():
        _above(path, out)
    _above(log_dir(), out)
    insert_sorted(out, log_dir())
    return out^


def list() -> Tree:
    """Every entry of the package's payload by logical path with its kind and mode: the files, the log directory, and each
    directory above them, all of mode `DIR_MODE`."""
    var tree = Tree()
    for dir in dirs():
        tree.insert(dir, Meta(Kind.DIR, DIR_MODE, UInt32(0), UInt32(0)))
    var paths = file_paths()
    var modes = file_modes()
    for i in range(len(paths)):
        tree.insert(paths[i], Meta(Kind.FILE, modes[i], UInt32(0), UInt32(0)))
    return tree^
