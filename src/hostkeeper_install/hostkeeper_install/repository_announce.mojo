# =============================================================================
# repository_announce.mojo -- when a daemon may announce a repository installer (packages-repositories.md section 4.1,
# packages.md section 5.4), decided once at its start.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/announce.rs. `apt` on a host of the `deb` family whose apt tools are
# present, whose installed `apt` is 2.2 or later (the first with `apt-get update --error-on=any`, without which an update
# that fails its signature check still exits 0), and which has at least one repository entry (every entry passed the checks
# of `repository_config`, or the daemon did not start). A host announces at most one native installer, the one of its own
# package database.
#
# The daemon announces it because its build registers the installer (`installer.registered`) and its order path runs it:
# `announced` adds the host's native installer only when `registered` holds it, so the coordinator never orders an entry the
# host would defer.
#
# Deviations from the Rust: `APT_TOOLS` is a function that answers the six tools; `native` and `capable` answer an
# `Optional[Installer]`; the status file is read whole (a line that is not UTF-8 ends the read as an unreadable file, as
# `BufRead::lines` does when it reaches the line).
# =============================================================================

from hostkeeper_release.installer import Installer

from hostkeeper_install._sys import is_file, join, read_file
from hostkeeper_install._text import is_utf8
from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.apt_version import compare
from hostkeeper_install.repository_config import Repositories

comptime APT_FLOOR = "2.2"
"""The oldest apt announced."""

comptime DPKG_STATUS = "var/lib/dpkg/status"
"""The dpkg database's status file, relative to the host's root."""


def APT_TOOLS() -> List[String]:
    """The tools `apt` needs, relative to the host's root."""
    var out = List[String]()
    out.append("usr/bin/apt-get")
    out.append("usr/bin/apt-cache")
    out.append("usr/bin/apt-mark")
    out.append("usr/bin/dpkg")
    out.append("usr/bin/dpkg-deb")
    out.append("usr/bin/dpkg-query")
    return out^


def installed_apt(path: String) -> Optional[String]:
    """The version of the installed package `apt` in the dpkg status file at `path`, read a line at a time; `None` when the
    file cannot be read or holds no installed `apt`."""
    var bytes: List[UInt8]
    try:
        bytes = read_file(path)
    except:
        return None
    var package = False
    var status = False
    var version = Optional[String]()
    var start = 0
    var end = len(bytes)
    while start < end:
        var stop = start
        while stop < end and bytes[stop] != UInt8(10):
            stop += 1
        var last = stop
        if stop < end and last > start and bytes[last - 1] == UInt8(13):
            last -= 1
        var raw = Span(bytes)[start:last]
        if not is_utf8(raw):
            return None
        var line = String(unsafe_from_utf8=raw)
        start = stop + 1
        if line.byte_length() == 0:
            if package and status:
                return version^
            package = False
            status = False
            version = None
            continue
        var cut = line.find(": ").or_else(-1)
        if cut < 0:
            continue
        var key = String(line[byte=:cut])
        var value = String(line[byte = cut + 2 :])
        if key == "Package":
            package = value == "apt"
        elif key == "Status":
            status = value == "install ok installed"
        elif key == "Version":
            version = Optional[String](value^)
    if package and status:
        return version^
    return None


def native(family: Optional[Family], root: String, repositories: Repositories) -> Optional[Installer]:
    """The native repository installer the host under `root` may run, if any."""
    if repositories.is_empty():
        return None
    return capable(family, root)


def capable(family: Optional[Family], root: String) -> Optional[Installer]:
    """The native repository installer the host under `root` could run were it given an entry: the one `native` names for a
    host that has one. The daemon decides it once at its start, and announces it once a set of repositories it was sent
    leaves it an entry."""
    if not family or family.value() != Family.DEB:
        return None
    for tool in APT_TOOLS():
        if not is_file(join(root, tool)):
            return None
    var found = installed_apt(join(root, DPKG_STATUS))
    if not found:
        return None
    var order = compare(found.value(), APT_FLOOR)
    if order and order.value() >= 0:
        return Optional[Installer](Installer.APT)
    return None


def announced(
    announcement: Announcement, native: Optional[Installer], registered: List[Installer]
) -> Announcement:
    """`announcement` with the native installer `native` added, when `registered` (the installers the build has the steps of)
    holds it."""
    var out = announcement.copy()
    if native:
        for installer in registered:
            if installer == native.value():
                out.installers.append(native.value())
                break
    return out^
