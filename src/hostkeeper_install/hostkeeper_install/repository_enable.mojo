# =============================================================================
# repository_enable.mojo -- the enablement of a repository package's `run` units (packages-repositories.md section 5).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/enable.rs. Each `activate` writes the `WantedBy=` and `RequiredBy=`
# links of every unit whose unit file is in the package's tree and not yet enabled, records them, and takes away the
# recorded links of a unit the version no longer runs, so those units start at host boot. `remove` takes every recorded
# link away. A link already there that hostkeeper did not write (the package's own scripts, an operator) is left as it is
# and never recorded, so it is never removed. A run unit the tree gives no link for (`unlinked`) is started by hostkeeper
# itself.
#
# Deviations from the Rust: the `BTreeMap<String, String>` of `wanted` is a `Dict[String, String]` (it is walked in the
# byte order of its keys), and a `BTreeSet<String>` a `List[String]` sorted by bytes, each text once; a path is a `String`;
# an `io::Error` is an `IoError`.
# =============================================================================

from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError

from hostkeeper_install._path import contains, file_name, insert_sorted, same_path
from hostkeeper_install._sys import join, lstat, mkdir_p, read_file, readlink, symlink, unlink
from hostkeeper_install._text import utf8_lossy
from hostkeeper_install.repository_tree import UNIT_DIRS, install_links, unit_file

comptime SYSTEMD_DIR = "etc/systemd/system"
"""The service manager's directory of enablement links, relative to the host's root."""


def wanted(tree: String, run: List[String]) raises IoError -> Dict[String, String]:
    """The links the `run` units of `tree` ask for: each link's absolute path on the host, and the unit file it points at,
    absolute, where the package installs it. A unit with no unit file in the tree, or no link to ask for, adds none."""
    var out = Dict[String, String]()
    for unit in run:
        var rel = unit_file(tree, unit)
        if not rel:
            continue
        var text = utf8_lossy(Span(read_file(join(tree, rel.value()))))
        for link in install_links(unit, text):
            out["/" + SYSTEMD_DIR + "/" + link] = "/" + rel.value()
    return out^


def unlinked(tree: String, run: List[String]) -> List[String]:
    """The `run` units, in order, for which `tree` gives no enablement link: hostkeeper starts them itself. A unit with no
    unit file in the tree, or whose unit file has no `[Install]` target that is a unit's name, is one. A tree that cannot be
    read gives no link either."""
    var out = List[String]()
    for unit in run:
        var rel = unit_file(tree, unit)
        if not rel:
            out.append(unit)
            continue
        try:
            var text = utf8_lossy(Span(read_file(join(tree, rel.value()))))
            if len(install_links(unit, text)) == 0:
                out.append(unit)
        except:
            out.append(unit)
    return out^


def _real(root: String, path: String) -> String:
    """`path`, an absolute path of the host, under `root`."""
    return join(root, String(path.lstrip("/")))


def _wanted_links(wanted: Dict[String, String]) -> List[String]:
    """The links of `wanted`, sorted by bytes."""
    var out = List[String]()
    for entry in wanted.items():
        insert_sorted(out, entry.key)
    return out^


def missing(root: String, wanted: Dict[String, String]) -> List[String]:
    """The links of `wanted` not on the host yet: the ones an `apply` would write. A link that is there, whatever it is or
    points at, is not missing; a path that cannot be looked at is."""
    var out = List[String]()
    for link in _wanted_links(wanted):
        var found: Optional[FileStat]
        try:
            found = lstat(_real(root, link))
        except:
            insert_sorted(out, link)
            continue
        if not found:
            insert_sorted(out, link)
    return out^


def _points_at(real: String, target: String) -> Bool:
    """Whether the link at `real` points at `target`."""
    try:
        return same_path(readlink(real), target)
    except:
        return False


def apply(
    root: String, wanted: Dict[String, String], recorded: List[String]
) raises IoError -> List[String]:
    """Writes the links of `wanted` that are missing, takes away the links of `recorded` that are not wanted any more, and
    answers the links hostkeeper owns now: each wanted link it wrote now or had recorded and still finds."""
    for gone in recorded:
        if gone not in wanted:
            remove_link(root, gone)
    var owned = List[String]()
    for link in _wanted_links(wanted):
        var target = wanted.get(link, String())
        var path = _real(root, link)
        if lstat(path):
            if contains(recorded, link) and _points_at(path, target):
                insert_sorted(owned, link)
        else:
            var cut = path.rfind("/").or_else(-1)
            if cut > 0:
                mkdir_p(String(path[byte=:cut]), 0o755)
            symlink(target, path)
            insert_sorted(owned, link)
    return owned^


def _is_unit_target(target: String, unit: String) -> Bool:
    """Whether `target`, a link's target, is the unit file `unit` where a package installs it: what hostkeeper writes, so a
    link pointing anywhere else is not its own."""
    for dir in UNIT_DIRS():
        if same_path(target, "/" + dir + "/" + unit):
            return True
    return False


def remove_link(root: String, link: String) raises IoError:
    """Takes away the recorded link `link` while it is still the link hostkeeper writes, to the unit file it is named for;
    anything else at its path (a file, a link an operator pointed elsewhere) is not hostkeeper's and stays."""
    var path = _real(root, link)
    var unit = String()
    var name = file_name(link)
    if name:
        unit = name.value()
    var found = lstat(path)
    if not found:
        return
    if found.value().kind == FileKind.SYMLINK:
        var target = String()
        try:
            target = readlink(path)
        except:
            return
        if _is_unit_target(target, unit):
            unlink(path)
