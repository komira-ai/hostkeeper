# =============================================================================
# test_macos_host_errors.mojo -- the steps of the `macos-pkg` installer when the host's files cannot be read: a host whose
# directory is swapped for a file between two steps (every later look at it fails with `ENOTDIR`, not with "not found"), a
# component file that vanishes, and a directory no one can write.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/host_errors.rs (under the same names).
#
# Deviations from the Rust: a table of cases is a loop over a list of names and the case of that number; the fake Mac's faults
# are data (`Fault.remove_file` of a path), not closures; a directory no one can write is tested when the test's user is not
# root, as the Rust tests it.
#
# Not ported: `stage_reports_io_error_for_an_artifact_or_staging_path_that_is_not_utf8` and
# `stage_reports_io_error_for_a_payload_that_cannot_be_walked`: a path of this port is a `String`, which holds only UTF-8, so
# neither a path that is not UTF-8 nor an entry name that is not UTF-8 exists to be refused.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, unlink

from hostkeeper_install._sys import join, mkdir_p, rmdir
from hostkeeper_install.fakes_apt_verbs import write_text
from hostkeeper_install.fakes_mac import Fault, FakePkg, IDENTIFIER, SERVICE
from hostkeeper_install.fakes_mac_rig import BOTH, Rig, home, installed, replaces, v1, v2
from hostkeeper_install.macos_activate import Replaced
from hostkeeper_install.macos_drift import Seen, observe
from hostkeeper_install.macos_order import Order
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import Tool


def _v2_bare() -> FakePkg:
    """A 2.0 that lists no file and runs no job, so a step that reads the host's files finds none of 2.0's to read."""
    var pkg = FakePkg.standard(SERVICE, IDENTIFIER, "2.0")
    var paths: List[String] = [pkg.path(SERVICE), pkg.path("VERSION"), "/Library/LaunchDaemons/svc.plist"]
    for path in paths:
        pkg = pkg.without(path)
    return pkg^


def _v1_with_groups() -> FakePkg:
    """A 1.0 with two empty directories one in the other, which 2.0 does not list."""
    return FakePkg.standard(SERVICE, IDENTIFIER, "1.0").dir("grp").dir("grp/inner")


def _permissions_deny(rig: Rig) -> Bool:
    """Whether a directory without write permission denies the test user: not when it is root."""
    return rig.euid != 0


def _lock_dir(rig: Rig, logical: String) raises:
    chmod(rig.real(logical), 0o555)


def _unlock_dir(rig: Rig, logical: String) raises:
    chmod(rig.real(logical), 0o755)


def _activate_failure(rig: Rig, order: Order, dir: String, from_: Optional[Replaced]) raises -> Failure:
    try:
        _ = rig.activate(order, dir, from_)
    except e:
        return e.copy()
    raise Error("taken: activate succeeded")


def _remove_failure(rig: Rig, order: Order, dirs: List[String]) raises -> Failure:
    try:
        rig.pkg().remove(order, dirs)
    except e:
        return e.copy()
    raise Error("taken: remove succeeded")


def _starts(failure: Failure, prefix: String) raises:
    assert_true(failure.reason() == Reason.IO_ERROR, String(failure))
    assert_true(failure.detail().startswith(prefix), String(failure))


# Proves a component file that vanishes before it is copied into the staging directory is `io_error` naming the file. Catches a
# component file that vanishes before it is copied into the staging directory being reported as a success.
def test_stage_reports_io_error_for_a_component_file_that_cannot_be_copied() raises:
    var rig = Rig("stage-copy")
    rig.mac.add(v1())
    var gone = join(rig.packages, "svc/.stage-0/expanded/PackageInfo")
    rig.mac.fault(Tool.LSBOM, List[String](), Fault.remove_file(gone))
    var tried = rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0")
    assert_true(Bool(tried.failure))
    _starts(tried.failure.value(), "PackageInfo")


# Proves the host that cannot be read is no host with nothing on it at each look `activate` takes: the parents of the payload
# paths, a payload file already on the host and each payload entry for the directories to record. Catches a host that cannot be
# read being treated as a host with nothing on it, at each look `activate` takes at the host.
def test_activate_reports_io_error_at_each_look_at_a_host_it_cannot_read() raises:
    var rig = Rig("act-host-parents")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.mac.fault_nth(Tool.PKGUTIL, ["--pkg-info-plist"], 0, 1, Fault.root_becomes_a_file())
    _starts(_activate_failure(rig, order, dir, None), "/Library: ")
    assert_equal(len(rig.mac.calls_of(Tool.INSTALLER)), 0)

    var owners = installed("act-host-owners")
    var next = owners.stage_v2()
    owners.rig.mac.fault_nth(Tool.PKGUTIL, ["--file-info-plist"], 0, 1, Fault.root_becomes_a_file())
    _starts(_activate_failure(owners.rig, next.order, next.dir, replaces(owners.dir1, owners.order1)), home("lib/x"))

    var created = installed("act-host-created")
    var again = created.stage_v2()
    created.rig.mac.fault_nth(Tool.PKGUTIL, ["--file-info-plist"], 2, 1, Fault.root_becomes_a_file())
    _starts(_activate_failure(created.rig, again.order, again.dir, replaces(created.dir1, created.order1)), "/Library: ")
    assert_equal(len(created.rig.mac.calls_of(Tool.INSTALLER)), 1)


# Proves an installed file that cannot be read is no file that matches its copy, in the proof after `installer` and in the check
# for drift before it. Catches an installed file that cannot be read being taken as one that matches its copy.
def test_activate_reports_io_error_when_an_installed_file_cannot_be_read() raises:
    var prove = installed("act-host-prove")
    var next = prove.stage_v2()
    prove.rig.mac.fault_nth(Tool.PKGUTIL, ["--pkg-info-plist"], 1, 1, Fault.root_becomes_a_file())
    _starts(_activate_failure(prove.rig, next.order, next.dir, replaces(prove.dir1, prove.order1)), home("VERSION"))
    assert_equal(len(prove.rig.mac.calls_of(Tool.INSTALLER)), 2)

    var drift = installed("act-host-drift")
    var again = drift.stage_v2()
    drift.rig.mac.fault_nth(Tool.PKGUTIL, ["--pkg-info-plist"], 0, 1, Fault.root_becomes_a_file())
    var err = _activate_failure(drift.rig, again.order, again.dir, replaces(drift.dir1, drift.order1))
    assert_true(err.reason() == Reason.IO_ERROR, String(err))
    assert_equal(len(drift.rig.mac.calls_of(Tool.INSTALLER)), 1)


# Proves a host that cannot be read after `installer` is no host where nothing of the previous version is left to delete.
# Catches the files to delete being taken as none when the host cannot be looked at.
def test_activate_reports_io_error_when_the_files_to_delete_cannot_be_looked_at() raises:
    var i = installed("act-host-delete")
    i.rig.mac.add(_v2_bare())
    var order2 = i.rig.order_run("2.0", List[String]())
    var dir2 = i.rig.stage(order2, "svc-2.0")
    i.rig.mac.fault_nth(Tool.PKGUTIL, ["--pkg-info-plist"], 1, 1, Fault.root_becomes_a_file())
    _starts(_activate_failure(i.rig, order2, dir2, replaces(i.dir1, i.order1)), home("VERSION"))
    assert_equal(len(i.rig.mac.calls_of(Tool.LAUNCHCTL)), 2, "only 1.0's enables ran")


# Proves a file of the previous version that cannot be deleted, and a recorded directory that cannot be, are reported. Catches
# either being reported as a success.
def test_activate_reports_io_error_when_a_directory_cannot_be_written() raises:
    var i = installed("act-denied-file")
    _lock_dir(i.rig, home("old"))
    var next = i.stage_v2()
    if _permissions_deny(i.rig):
        _starts(_activate_failure(i.rig, next.order, next.dir, replaces(i.dir1, i.order1)), home("old/legacy"))
    else:
        _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
        assert_false(i.rig.exists(home("old/legacy")))
    _unlock_dir(i.rig, home("old"))

    var rig = Rig("act-denied-dir")
    rig.mac.add(_v1_with_groups())
    var order1 = rig.order("1.0")
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    rig.mac.add(v2())
    var order2 = rig.order("2.0")
    var dir2 = rig.stage(order2, "svc-2.0")
    _lock_dir(rig, home("grp"))
    if _permissions_deny(rig):
        _starts(_activate_failure(rig, order2, dir2, replaces(dir1, order1)), home("grp/inner"))
    else:
        _ = rig.activate(order2, dir2, replaces(dir1, order1))
        assert_false(rig.exists(home("grp")))
    _unlock_dir(rig, home("grp"))


# Proves a failing installer lock, a host that cannot be read and a directory no one can write each end `remove` as `io_error`.
# Catches any of them ending `remove` as a success.
def test_remove_reports_io_error_at_each_failure_of_the_host() raises:
    var locked = installed("rm-host-lock")
    locked.rig.lock_path = join(locked.rig.root, "missing/dir/lock")
    assert_true(_remove_failure(locked.rig, locked.order1, [locked.dir1]).reason() == Reason.IO_ERROR)

    var meta = installed("rm-host-meta")
    meta.rig.mac.fault_nth(Tool.PKGUTIL, ["--only-files"], 0, 1, Fault.root_becomes_a_file())
    _starts(_remove_failure(meta.rig, meta.order1, [meta.dir1]), home("VERSION"))

    var delete = installed("rm-host-delete")
    delete.rig.mac.fault_nth(Tool.PKGUTIL, ["--file-info-plist"], 0, 1, Fault.root_becomes_a_file())
    _starts(_remove_failure(delete.rig, delete.order1, [delete.dir1]), home("VERSION"))

    var dirs = installed("rm-host-dirs")
    var shared = v1().receipt_files()
    dirs.rig.mac.set_receipt("com.other.pkg", "1", shared)
    dirs.rig.mac.fault_nth(Tool.PKGUTIL, ["--file-info-plist"], len(shared) - 1, 1, Fault.root_becomes_a_file())
    _starts(_remove_failure(dirs.rig, dirs.order1, [dirs.dir1]), "/Library/LaunchDaemons: ")

    var rig = Rig("rm-denied-dir")
    rig.mac.add(_v1_with_groups())
    var order = rig.order("1.0")
    var dir = rig.stage(order, "svc-1.0")
    _ = rig.activate(order, dir, None)
    _lock_dir(rig, home("grp"))
    if _permissions_deny(rig):
        _starts(_remove_failure(rig, order, [dir]), home("grp/inner"))
    else:
        rig.pkg().remove(order, [dir])
    _unlock_dir(rig, home("grp"))


# Proves a version directory that cannot be looked at is `io_error`. Catches a version directory that cannot be looked at being
# retired without a word.
def test_retire_reports_io_error_for_a_directory_below_a_file() raises:
    var rig = Rig("retire-io")
    var file = join(rig.packages, "not-a-directory")
    write_text(file, "x")
    var failed = False
    try:
        rig.pkg().retire(join(file, "1.0"))
    except e:
        failed = True
        assert_true(e.reason() == Reason.IO_ERROR, String(e))
    assert_true(failed)


# Proves the observer reports an error for a payload file it cannot look at. Catches an observer that takes a payload it cannot
# look at for one that is there.
def test_the_observer_reports_an_error_for_a_payload_file_it_cannot_look_at() raises:
    var i = installed("drift-host-io")
    unlink(i.rig.real(home("old/legacy")))
    rmdir(i.rig.real(home("old")))
    i.rig.write(home("old"), "a file where a directory was", 0o644)
    var record = i.rig.records.get(SERVICE)
    var seen = Seen()
    var failed = False
    try:
        _ = observe(i.rig.host(), IDENTIFIER, record, Optional[String](i.dir1), seen)
    except e:
        failed = True
    assert_true(failed)


# Proves a listed file that became a directory is left, with what is in it. Catches a listed file that became a directory being
# deleted as a file, or its contents.
def test_remove_leaves_a_directory_where_a_listed_file_was() raises:
    var i = installed("rm-became-dir")
    unlink(i.rig.real(home("svc")))
    mkdir_p(i.rig.real(home("svc")))
    i.rig.write(home("svc/inside"), "mine", 0o644)
    i.rig.pkg().remove(i.order1, [i.dir1])
    assert_equal(i.rig.read_at(home("svc/inside")), "mine")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
