# =============================================================================
# test_tree_enable.mojo -- the enablement of a repository package's `run` units
# (packages-repositories.md section 5), run directly over scratch trees.
# =============================================================================
#
# The port of the last ten tests of crates/hostkeeper-install/tests/tree.rs (from
# `wanted_maps_each_link_to_its_unit_file` to `apply_reports_a_link_it_cannot_write`, under their
# names); the first four are in test_tree_unit.mojo. The Rust `BTreeMap<String, String>` that
# `wanted` answers is a `Dict[String, String]` (the link's path to the unit file it points at),
# and the `BTreeSet<String>` of recorded and owned links a `List[String]` sorted by bytes. `root`
# is a `String`. An error is an `IoError`. Tests that need a directory no one can write or read
# stop, with the reason printed, when they run as root.
#
# New in the Mojo port: `missing` (which the Rust crate exercises only through the installer), and
# `unlinked` of a tree whose unit file is not UTF-8.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    readlink,
    symlink,
    unlink,
    write_private,
)
from hostkeeper_steps.fakes import scratch

from libc.path_calls import FileKind

from hostkeeper_install.repository_enable import SYSTEMD_DIR, apply, missing, remove_link, unlinked, wanted

comptime LINK = "/etc/systemd/system/multi-user.target.wants/mdm.service"
comptime UNIT = "/usr/lib/systemd/system/mdm.service"
comptime MDM_UNIT = "[Unit]\nDescription=mdm\n[Service]\nExecStart=/usr/bin/mdm\n[Install]\nWantedBy=multi-user.target\nRequiredBy=graphical.target\n"


def _parent(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    var out = String()
    var bytes = path.as_bytes()
    for i in range(at):
        out += chr(Int(bytes[i]))
    return out^


def _scratch(name: String) raises -> String:
    return scratch(test_tmpdir(), "tree_enable_" + name)


def _tree(name: String) raises -> String:
    var root = join(_scratch(name), "tree")
    mkdir_p(root)
    return root^


def _file(root: String, rel: String, text: String, mode: Int) raises:
    var path = join(root, rel)
    mkdir_p(_parent(path))
    var bytes = List[UInt8]()
    bytes.extend(text.as_bytes())
    write_private(path, Span(bytes))
    chmod(path, mode)


def _real(root: String, link: String) -> String:
    """`link`, an absolute path of the host, under `root`."""
    return join(root, String(link.removeprefix("/")))


def _there(path: String) raises -> Bool:
    return Bool(lstat(path))


def _want(link: String, target: String) -> Dict[String, String]:
    var out = Dict[String, String]()
    out[link] = target
    return out^


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _is_root(why: String) -> Bool:
    if geteuid() == 0:
        print("skipped: " + why + ", and root is not held back by a mode")
        return True
    return False


# Proves `wanted` gives, for each run unit, the absolute link path under the service manager's
# directory and the absolute path of the unit file where the package installs it (in either
# unit directory).
# Catches a link to a path of the staging tree instead of the host's, and a unit of the
# second directory that is missed.
def test_wanted_maps_each_link_to_its_unit_file() raises:
    assert_equal(SYSTEMD_DIR, "etc/systemd/system")
    var root = _tree("wanted")
    _file(root, "usr/lib/systemd/system/mdm.service", MDM_UNIT, 0o644)
    _file(root, "lib/systemd/system/mdm.timer", "[Install]\nWantedBy=timers.target\n", 0o644)
    _file(root, "usr/lib/systemd/system/mdm-quiet.service", "[Service]\n", 0o644)
    var found = wanted(root, _list("mdm.service", "mdm.timer", "mdm-quiet.service"))
    assert_equal(len(found), 3)
    assert_equal(
        found["/etc/systemd/system/multi-user.target.wants/mdm.service"], "/usr/lib/systemd/system/mdm.service"
    )
    assert_equal(
        found["/etc/systemd/system/graphical.target.requires/mdm.service"], "/usr/lib/systemd/system/mdm.service"
    )
    assert_equal(found["/etc/systemd/system/timers.target.wants/mdm.timer"], "/lib/systemd/system/mdm.timer")


# Proves `wanted` never refuses a run unit: one the package does not hold, or asking for a
# target that is not a unit name, adds no link; a unit file that cannot be read is an I/O error.
# Catches a bad unit that stops the install, and an unreadable one that is skipped silently.
def test_wanted_adds_nothing_for_a_missing_or_bad_unit_and_reports_an_unreadable_one() raises:
    var root = _tree("wanted_bad")
    _file(root, "usr/lib/systemd/system/mdm.service", "[Install]\nWantedBy=nodot\n", 0o644)
    assert_equal(len(wanted(root, _list("absent.service", "mdm.service"))), 0)
    if _is_root("no file is unreadable to root"):
        return
    _file(root, "usr/lib/systemd/system/locked.service", "x", 0o000)
    var kind = -1
    try:
        _ = wanted(root, _list("locked.service"))
    except e:
        kind = e.kind
    assert_equal(kind, IoError.PERMISSION_DENIED)


# Proves `unlinked` lists, in the run list's order, the units with no unit file in the tree, no
# `[Install]` section, or only targets that are not unit names, and leaves out a unit with a
# link in either unit directory; a unit file that cannot be read is listed too (a superuser
# reads it, so that unit is left out of the run list when the tests run as root).
# Catches a unit with no link that hostkeeper then never starts.
def test_unlinked_lists_the_run_units_the_tree_gives_no_link() raises:
    var root = _tree("unlinked")
    _file(root, "usr/lib/systemd/system/a.service", "[Install]\nWantedBy=multi-user.target\n", 0o644)
    _file(root, "lib/systemd/system/b.service", "[Install]\nWantedBy=timers.target\n", 0o644)
    _file(root, "usr/lib/systemd/system/bare.service", "[Service]\n", 0o644)
    _file(root, "usr/lib/systemd/system/bad.service", "[Install]\nWantedBy=nodot\n", 0o644)
    mkdir_p(join(root, "usr/lib/systemd/system/dir.service"))
    var run = _list("bare.service", "a.service", "ghost.service", "b.service", "bad.service", "dir.service")
    var want = _list("bare.service", "ghost.service", "bad.service", "dir.service")
    if geteuid() != 0:
        _file(root, "usr/lib/systemd/system/locked.service", "[Install]\nWantedBy=multi-user.target\n", 0o000)
        run.append("locked.service")
        want.append("locked.service")
    else:
        print("skipped: the unit file no one can read, which root reads")
    var got = unlinked(root, run)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    assert_equal(len(unlinked(root, List[String]())), 0)


# Proves a unit file that is not UTF-8 is read lossily: its `[Install]` section still counts.
# Catches a unit that is refused for one odd byte in a comment.
def test_wanted_reads_a_unit_that_is_not_utf8() raises:
    var root = _tree("wanted_binary")
    var bytes = List[UInt8]()
    bytes.extend("# ".as_bytes())
    bytes.append(0xFF)
    bytes.extend("\n[Install]\nWantedBy=multi-user.target\n".as_bytes())
    var path = join(root, "usr/lib/systemd/system/mdm.service")
    mkdir_p(_parent(path))
    write_private(path, Span(bytes))
    var found = wanted(root, _list("mdm.service"))
    assert_equal(len(found), 1)
    assert_true("/etc/systemd/system/multi-user.target.wants/mdm.service" in found)
    assert_equal(len(unlinked(root, _list("mdm.service"))), 0)


# Proves `apply` writes a missing link (making the directories, mode 0755) to the unit file,
# answers it as owned, and keeps a link it recorded and still finds.
# Catches a link that is written to the wrong target, a directory made private, and an owned
# link that is forgotten on the second run.
def test_apply_creates_a_missing_link_and_keeps_a_recorded_one() raises:
    var root = _scratch("apply_create")
    var want = _want(LINK, UNIT)
    var owned = apply(root, want, List[String]())
    assert_equal(len(owned), 1)
    assert_equal(owned[0], LINK)
    var path = _real(root, LINK)
    assert_equal(readlink(path), UNIT)
    assert_equal(lstat(_parent(path)).value().mode & 0o777, 0o755)
    var again = apply(root, want, _list(LINK))
    assert_equal(len(again), 1)
    assert_equal(again[0], LINK)
    assert_equal(readlink(path), UNIT)


# Proves a link already there that hostkeeper did not record (an operator's, the package's own
# scripts', a file) is left as it is and is not claimed, and a recorded link that now points
# elsewhere is not claimed either.
# Catches a link of the operator's that is removed later because hostkeeper claimed it.
def test_apply_leaves_a_foreign_link_unclaimed() raises:
    var root = _scratch("apply_foreign")
    var path = _real(root, LINK)
    mkdir_p(_parent(path))
    symlink("/somewhere/else", path)
    var want = _want(LINK, UNIT)
    assert_equal(len(apply(root, want, List[String]())), 0)
    assert_equal(readlink(path), "/somewhere/else")
    # Recorded, but it points elsewhere now: not ours.
    assert_equal(len(apply(root, want, _list(LINK))), 0)
    assert_equal(readlink(path), "/somewhere/else")
    # The same for a regular file.
    var bytes = List[UInt8]()
    bytes.extend("x".as_bytes())
    unlink(path)
    write_private(path, Span(bytes))
    assert_equal(len(apply(root, want, _list(LINK))), 0)
    assert_equal(read_text(path), "x")


# Proves a recorded link that is no longer wanted is taken away, one that is now a regular file
# or is missing is left without error, and the other wanted links are still written.
# Catches a stale link left enabling a unit the version no longer runs, and a file removed
# because a link was recorded at its path.
def test_apply_removes_a_recorded_link_no_longer_wanted() raises:
    var root = _scratch("apply_remove")
    var old = "/etc/systemd/system/multi-user.target.wants/old.service"
    var file = "/etc/systemd/system/multi-user.target.wants/file.service"
    var gone = "/etc/systemd/system/multi-user.target.wants/gone.service"
    mkdir_p(_parent(_real(root, old)))
    symlink("/usr/lib/systemd/system/old.service", _real(root, old))
    var bytes = List[UInt8]()
    bytes.extend("x".as_bytes())
    write_private(_real(root, file), Span(bytes))
    var owned = apply(root, _want(LINK, UNIT), _list(old, file, gone))
    assert_equal(len(owned), 1)
    assert_equal(owned[0], LINK)
    assert_false(_there(_real(root, old)), "the old link is gone")
    assert_true(lstat(_real(root, file)).value().kind == FileKind.REGULAR, "a file is not ours to remove")
    assert_true(_there(_real(root, LINK)))


# Proves a path that cannot be looked at (a file where a directory should be) is an error, for
# both a wanted link and a recorded one.
# Catches a failed look that is read as "not there" and then written over.
def test_apply_and_remove_link_report_a_path_that_cannot_be_read() raises:
    var root = _scratch("apply_error")
    mkdir_p(join(root, "etc"))
    var bytes = List[UInt8]()
    bytes.extend("x".as_bytes())
    write_private(join(root, "etc/systemd"), Span(bytes))
    var failures = 0
    try:
        _ = apply(root, _want(LINK, UNIT), List[String]())
    except:
        failures += 1
    try:
        _ = apply(root, Dict[String, String](), _list(LINK))
    except:
        failures += 1
    try:
        remove_link(root, LINK)
    except:
        failures += 1
    assert_equal(failures, 3)


# Proves `remove_link` removes a link to the unit file it is named for, in either unit
# directory, and leaves a regular file, a directory, a missing path, a link an operator pointed
# elsewhere and a link to another unit alone without error.
# Catches a remove that deletes a link at a recorded path that is no longer hostkeeper's.
def test_remove_link_takes_away_a_link_and_nothing_else() raises:
    var root = _scratch("remove_link")
    var dir = _real(root, "/etc/systemd/system")
    mkdir_p(dir)
    symlink("/usr/lib/systemd/system/a.service", join(dir, "a.service"))
    symlink("/lib/systemd/system/f.service", join(dir, "f.service"))
    var bytes = List[UInt8]()
    bytes.extend("x".as_bytes())
    write_private(join(dir, "b.service"), Span(bytes))
    mkdir(join(dir, "c.service"))
    symlink("/etc/elsewhere/e.service", join(dir, "e.service"))
    symlink("/usr/lib/systemd/system/other.service", join(dir, "g.service"))
    for name in _list("a.service", "f.service"):
        remove_link(root, "/etc/systemd/system/" + name)
        assert_false(_there(join(dir, name)), name)
    for name in _list("b.service", "c.service", "d.service", "e.service", "g.service"):
        remove_link(root, "/etc/systemd/system/" + name)
    assert_true(lstat(join(dir, "b.service")).value().kind == FileKind.REGULAR)
    assert_true(lstat(join(dir, "c.service")).value().kind == FileKind.DIRECTORY)
    assert_true(lstat(join(dir, "e.service")).value().kind == FileKind.SYMLINK, "a link pointed elsewhere stays")
    assert_true(lstat(join(dir, "g.service")).value().kind == FileKind.SYMLINK, "a link to another unit stays")


# Proves `apply` reports a link that cannot be written (a directory it cannot write into, or
# one it cannot make) as an error, so the step fails instead of recording a link it did not
# make.
# Catches an owned link that was never written.
def test_apply_reports_a_link_it_cannot_write() raises:
    if _is_root("no directory is read-only to root"):
        return
    var root = _scratch("apply_readonly")
    var units = _real(root, "/etc/systemd/system/multi-user.target.wants")
    mkdir_p(units)
    chmod(units, 0o555)
    var want = _want(LINK, UNIT)
    var no_link = String()
    try:
        _ = apply(root, want, List[String]())
    except e:
        no_link = String(e)
    chmod(units, 0o755)
    var other = _scratch("apply_readonly_parent")
    var etc = join(other, "etc")
    mkdir(etc)
    chmod(etc, 0o555)
    var no_directory = String()
    try:
        _ = apply(other, want, List[String]())
    except e:
        no_directory = String(e)
    chmod(etc, 0o755)
    assert_equal(no_link, String(IoError.os(13)))
    assert_equal(no_directory, String(IoError.os(13)))
    assert_false(_there(_real(root, LINK)))


# New in the Mojo port. Proves `missing` lists the links of `wanted` that are not on the host
# yet, whatever is at a path that is there (a link, a file, a link to nowhere). Catches a link
# of a dangling target that is taken for absent, which `apply` would then not write over.
def test_missing_lists_the_links_the_host_lacks() raises:
    var root = _scratch("missing")
    var wants = Dict[String, String]()
    wants["/etc/systemd/system/a.target.wants/a.service"] = "/usr/lib/systemd/system/a.service"
    wants["/etc/systemd/system/b.target.wants/b.service"] = "/usr/lib/systemd/system/b.service"
    wants["/etc/systemd/system/c.target.wants/c.service"] = "/usr/lib/systemd/system/c.service"
    mkdir_p(_real(root, "/etc/systemd/system/a.target.wants"))
    symlink("/nowhere", _real(root, "/etc/systemd/system/a.target.wants/a.service"))
    mkdir_p(_real(root, "/etc/systemd/system/b.target.wants"))
    var bytes = List[UInt8]()
    bytes.extend("x".as_bytes())
    write_private(_real(root, "/etc/systemd/system/b.target.wants/b.service"), Span(bytes))
    var absent = missing(root, wants)
    assert_equal(len(absent), 1)
    assert_equal(absent[0], "/etc/systemd/system/c.target.wants/c.service")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
