# =============================================================================
# test_macos_activate.mojo -- `activate` of the `macos-pkg` installer against a fake Mac: a first install, an update, a
# rollback, a resume, a repair of drift, and the failures.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/activate.rs (under the same names); the activate tests of
# `host_errors.rs` are in `test_macos_host_errors.mojo`.
#
# Deviations from the Rust: a table of cases is a loop over a list of names and the case of that number; the fake Mac's `edit`
# of a package is `add` of the package changed.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._path import contains, insert_sorted
from hostkeeper_install._sys import join, mkdir_p, rmdir, symlink
from hostkeeper_install.fakes_apt_verbs import read_text, write_text
from hostkeeper_install.fakes_mac import (
    Fault,
    FakePkg,
    IDENTIFIER,
    Install,
    SERVICE,
    fingerprint,
    fp,
)
from hostkeeper_install.fakes_mac_rig import (
    BOTH,
    HOME,
    Installed,
    Rig,
    home,
    installed,
    replaces,
    v1,
    v2,
)
from hostkeeper_install.host import Ids
from hostkeeper_install.macos_activate import Activated, Replaced
from hostkeeper_install.macos_order import Order
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_signers import Fingerprint, Signers
from hostkeeper_install.outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.tools import Tool, ToolOutput


def _expected_dirs(extra: List[String]) -> List[String]:
    var out: List[String] = [String(HOME), "/Library", "/Library/Application Support", "/Library/LaunchDaemons"]
    for dir in extra:
        if not contains(out, dir):
            out.append(dir.copy())
    return out^


def _sorted(items: List[String]) -> List[String]:
    var out = List[String]()
    for item in items:
        insert_sorted(out, item)
    return out^


def _record_of(version: String, dirs: List[String]) -> PkgRecord:
    var record = PkgRecord.new(IDENTIFIER, version)
    for dir in dirs:
        record.add_dir(dir)
    return record^


def _failure(rig: Rig, order: Order, dir: String, from_: Optional[Replaced]) raises -> Failure:
    """The failure `activate` ends with; raises when it succeeds."""
    try:
        _ = rig.activate(order, dir, from_)
    except e:
        return e.copy()
    raise Error("taken: activate succeeded")


def _no_install_ran(rig: Rig) raises:
    assert_equal(len(rig.mac.calls_of(Tool.INSTALLER)), 0)
    assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)


def _set(rig: Rig, name: String, code: Int, text: String) raises:
    rig.mac.add(rig.mac.pkg_named(name).with_check(code, text))


# Proves activate of a first install runs the receipt read, `installer -allowUntrusted`, the receipt read again and the enables,
# in that order, with the pending record written first and the final one proved. Catches an install that runs without
# `-allowUntrusted`, without the proof of the receipt, without the pending record written first, or that leaves a `run` label not
# enabled.
def test_activate_of_a_first_install_installs_proves_enables_and_records() raises:
    var rig = Rig("act-first")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.mac.clear_calls()
    assert_true(rig.activate(order, dir, None) == Activated.none())
    var calls = rig.mac.calls()
    assert_equal(len(calls), 5)
    assert_true(calls[0].tool == Tool.PKGUTIL)
    assert_equal(calls[0].args[0], "--pkg-info-plist")
    assert_equal(calls[0].args[1], IDENTIFIER)
    assert_true(calls[1].tool == Tool.INSTALLER)
    assert_true(
        calls[1].args == ["-allowUntrusted", "-pkg", join(join(dir, "macos-pkg"), "artifact.pkg"), "-target", "/"]
    )
    assert_true(calls[2].tool == Tool.PKGUTIL)
    assert_equal(calls[2].args[0], "--pkg-info-plist")
    assert_true(calls[3].args == ["enable", "system/svc"])
    assert_true(calls[4].args == ["enable", "system/svc.worker"])
    assert_equal(rig.read_at(home("svc")), "program svc 1.0")
    assert_equal(rig.read_at(home("old/legacy")), "legacy")
    assert_equal(rig.mac.receipt(IDENTIFIER).value().version, "1.0")
    var dirs = _expected_dirs([home("old")])
    assert_true(rig.records.get(SERVICE).value() == _record_of("1.0", dirs))
    var saves = rig.records.saves()
    assert_equal(len(saves), 2)
    assert_true(saves[0].pending and saves[0].version == "1.0" and saves[0].created_dirs == _sorted(dirs))
    assert_false(saves[1].pending)
    assert_true(rig.mac.enabled("svc").value())
    assert_true(rig.mac.enabled("svc.worker").value())
    assert_true(Bool(rig.lock().try_hold()), "the lock is released")


# Proves only the directories that were not on the host are recorded as created. Catches a directory that was on the host before
# the first install being recorded as created, and so deleted by `remove`.
def test_activate_records_only_the_directories_that_were_not_on_the_host() raises:
    var rig = Rig("act-created")
    rig.mkdir("/Library", 0o755)
    rig.mkdir("/Library/Application Support", 0o755)
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    _ = rig.activate(order, dir, None)
    var dirs: List[String] = ["/Library/LaunchDaemons", String(HOME), home("old")]
    assert_true(rig.records.get(SERVICE).value().created_dirs == _sorted(dirs))


# Proves an update deletes the files the old Bom listed and the new one does not, and no other, and disables a dropped label.
# Catches an update that leaves a file only the old `Bom` lists, deletes a file no `Bom` lists (the service's data), or does not
# disable a dropped label.
def test_an_update_deletes_the_files_the_old_bom_listed_and_the_new_one_does_not_and_no_other() raises:
    var i = installed("act-update")
    i.rig.write(home("data/user.db"), "user data", 0o600)
    i.rig.write(home("cache.bin"), "made by a script", 0o644)
    var next = i.stage_v2()
    i.rig.mac.clear_calls()
    assert_true(i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1)) == Activated.none())
    assert_equal(i.rig.read_at(home("svc")), "program svc 2.0")
    assert_equal(i.rig.read_at(home("lib/x")), "lib v2")
    assert_false(i.rig.exists(home("old/legacy")), "a file of 1.0 that 2.0 does not list")
    assert_false(i.rig.exists(home("old")), "the directory it left empty")
    assert_false(i.rig.exists("/Library/LaunchDaemons/svc.worker.plist"))
    assert_equal(i.rig.read_at(home("data/user.db")), "user data")
    assert_equal(i.rig.read_at(home("cache.bin")), "made by a script")
    assert_equal(i.rig.mac.receipt(IDENTIFIER).value().version, "2.0")
    assert_true(i.rig.records.get(SERVICE).value() == _record_of("2.0", _expected_dirs([home("lib")])))
    assert_true(i.rig.mac.calls_of(Tool.LAUNCHCTL) == [["enable", "system/svc"], ["disable", "system/svc.worker"]])
    assert_true(i.rig.mac.enabled("svc").value())
    assert_false(i.rig.mac.enabled("svc.worker").value())
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--file-info-plist"), 3)
    assert_equal(len(i.rig.mac.calls_of(Tool.INSTALLER)), 1)


# Proves a recorded directory that still holds a file installer did not put there is kept and stays recorded. Catches a recorded
# directory being deleted, or dropped from the record, while it still holds a file `installer` did not put there.
def test_an_update_keeps_a_recorded_directory_that_still_holds_a_file_it_did_not_install() raises:
    var i = installed("act-update-keeps-dir")
    i.rig.write(home("old/user.txt"), "mine", 0o644)
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    assert_false(i.rig.exists(home("old/legacy")))
    assert_equal(i.rig.read_at(home("old/user.txt")), "mine")
    assert_true(contains(i.rig.records.get(SERVICE).value().created_dirs, home("old")))


# Proves an update deletes nothing through a directory that became a link. Catches an update deleting a file of the old version
# through a link that now stands where its directory was.
def test_an_update_deletes_nothing_through_a_directory_that_became_a_link() raises:
    var i = installed("act-update-link")
    var outside = join(i.rig.root, "outside")
    mkdir_p(outside)
    write_text(join(outside, "legacy"), "not ours")
    i.rig.remove_file(home("old/legacy"))
    rmdir(i.rig.real(home("old")))
    symlink(outside, i.rig.real(home("old")))
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    assert_equal(read_text(join(outside, "legacy")), "not ours")


# Proves a second activate of the same version changes nothing: not the files, the record, the receipt or the report. Catches a
# second `activate` of the same version changing the files, the record, the receipt or the report.
def test_activate_twice_is_the_same_as_once() raises:
    var i = installed("act-twice")
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    var files = i.rig.snapshot()
    var record = i.rig.records.get(SERVICE).value().copy()
    var receipts = i.rig.mac.receipts()
    assert_true(i.rig.activate(next.order, next.dir, None) == Activated.none())
    assert_equal(i.rig.snapshot(), files)
    assert_true(i.rig.records.get(SERVICE).value() == record)
    assert_equal(len(i.rig.mac.receipts()), len(receipts))
    assert_true(i.rig.mac.receipts()[0] == receipts[0])
    assert_false(i.rig.mac.enabled("svc.worker").value())


# Proves a pending record is no drift and a resumed activate finishes the deletions. Catches a pending record being reported as
# drift, or a resumed `activate` leaving the files of the previous version.
def test_an_activate_cut_short_after_installer_resumes_and_finishes_the_deletions() raises:
    var i = installed("act-resume")
    var next = i.stage_v2()
    var pending = _record_of("2.0", _expected_dirs([home("old"), home("lib")]))
    pending.pending = True
    i.rig.records.set(SERVICE, pending)
    i.rig.mac.install_by_hand("svc-2.0")
    assert_true(i.rig.exists(home("old/legacy")), "1.0's file is still there")
    assert_true(i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1)) == Activated.none())
    assert_false(i.rig.exists(home("old")))
    assert_true(i.rig.records.get(SERVICE).value() == _record_of("2.0", _expected_dirs([home("lib")])))


# Proves a rollback installs the kept package without a fetch or a signature check, deleting what only the newer version made and
# keeping the data. Catches a rollback that checks the signature again, expands the package again, or leaves the newer version's
# files or directories.
def test_a_rollback_installs_the_kept_package_without_a_fetch_or_a_signature_check() raises:
    var i = installed("act-rollback")
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    i.rig.write(home("data/user.db"), "user data", 0o600)
    var before = i.rig.records.saves()[1].copy()
    # The signer is taken out of the file, and the Mac would no longer accept either package.
    var other = List[Fingerprint]()
    other.append(fingerprint(fp("7e")))
    i.rig.signers = Signers.new(other^)
    _set(i.rig, "svc-1.0", 1, "Status: no signature\n")
    _set(i.rig, "svc-2.0", 1, "Status: no signature\n")
    i.rig.mac.clear_calls()
    assert_true(i.rig.activate(i.order1, i.dir1, replaces(next.dir, next.order)) == Activated.none())
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--check-signature"), 0)
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--expand-full"), 0)
    assert_equal(len(i.rig.mac.calls_of(Tool.LSBOM)), 0)
    assert_true(
        i.rig.mac.calls_of(Tool.INSTALLER)
        == [["-allowUntrusted", "-pkg", join(join(i.dir1, "macos-pkg"), "artifact.pkg"), "-target", "/"]]
    )
    for verb in i.rig.mac.verbs_of(Tool.PKGUTIL):
        assert_true(verb == "--pkg-info-plist" or verb == "--file-info-plist")
    assert_equal(i.rig.read_at(home("svc")), "program svc 1.0")
    assert_equal(i.rig.read_at(home("old/legacy")), "legacy")
    assert_false(i.rig.exists(home("lib/x")), "a file only 2.0 listed")
    assert_false(i.rig.exists(home("lib")), "a directory only 2.0 created")
    assert_equal(i.rig.read_at(home("data/user.db")), "user data")
    assert_equal(i.rig.mac.receipt(IDENTIFIER).value().version, "1.0")
    assert_true(i.rig.records.get(SERVICE).value() == _record_of("1.0", before.created_dirs))
    assert_true(i.rig.mac.enabled("svc.worker").value())


# Proves an activate over a file another receipt lists is refused as package_conflict before anything installs. Catches an
# activate over a file another package's receipt lists installing anything.
def test_activate_refuses_a_payload_file_a_receipt_of_another_identifier_lists() raises:
    var rig = Rig("act-conflict")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.write(home("svc"), "theirs", 0o755)
    rig.mac.set_receipt("com.other.pkg", "7", ["Library/Application Support/svc/svc"])
    var files = rig.snapshot()
    rig.mac.clear_calls()
    var err = _failure(rig, order, dir, None)
    assert_true(err.reason() == Reason.PACKAGE_CONFLICT)
    assert_equal(err.detail(), home("svc") + " is a file of the package com.other.pkg")
    _no_install_ran(rig)
    assert_equal(rig.mac.runs_of(Tool.PKGUTIL, "--pkg-info-plist"), 1)
    assert_equal(rig.snapshot(), files)
    assert_equal(len(rig.mac.receipts()), 1)
    assert_equal(rig.records.count(), 0)


# Proves an activate installs over a file no receipt lists, and over the same identifier's hand install, reporting the drift of
# the latter. Catches a file no receipt lists, or a file of the same identifier's receipt, being refused as `package_conflict`,
# or a hand install being installed over without a drift report.
def test_activate_installs_over_a_file_no_receipt_lists_and_over_the_same_identifiers_hand_install() raises:
    var rig = Rig("act-over")
    rig.write(home("VERSION"), "unknown origin", 0o644)
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    assert_true(rig.activate(order, dir, None) == Activated.none())
    assert_equal(rig.read_at(home("VERSION")), "1.0")

    # The same identifier installed by hand at another version, with a file 1.0 does not list.
    var hand = Rig("act-over-hand")
    hand.mac.add(FakePkg.standard(SERVICE, IDENTIFIER, "0.9").file("legacy-09", "x", 0o644))
    hand.mac.install_by_hand("svc-0.9")
    hand.mac.add(v1())
    var hand_dir = hand.stage(order, "svc-1.0")
    var done = hand.activate(order, hand_dir, None)
    assert_true(done == Activated(True, Optional[String]("0.9")))
    assert_false(hand.exists(home("legacy-09")))
    assert_equal(hand.read_at(home("VERSION")), "1.0")
    assert_true(len(hand.records.get(SERVICE).value().created_dirs) > 0, "old/ is new")
    assert_false(contains(hand.records.get(SERVICE).value().created_dirs, String(HOME)), "svc/ was there")


def _break(n: Int, rig: Rig) raises:
    if n == 0:
        rig.mkdir("/Library", 0o777)
    elif n == 1:
        rig.mkdir("/Library", 0o775)
    elif n == 2:
        mkdir_p(join(rig.root, "elsewhere"))
        symlink(join(rig.root, "elsewhere"), rig.real("/Library"))
    else:
        rig.mkdir("/Library", 0o755)
        rig.write("/Library/LaunchDaemons", "x", 0o644)


# Proves an unsafe parent directory is unsafe_directory of class environment and nothing installs. Catches an install into a
# parent directory that another account owns or can write, or that is a link or no directory, going ahead.
def test_activate_refuses_an_unsafe_parent_directory_and_installs_nothing() raises:
    for n in range(4):
        var rig = Rig("act-unsafe")
        rig.mac.add(v1())
        var order = rig.order_run("1.0", BOTH())
        var dir = rig.stage(order, "svc-1.0")
        _break(n, rig)
        var files = rig.snapshot()
        rig.mac.clear_calls()
        var err = _failure(rig, order, dir, None)
        assert_true(err.reason() == Reason.UNSAFE_DIRECTORY, String(n) + ": " + String(err))
        assert_true(err.reason().class_of() == Class.ENVIRONMENT)
        _no_install_ran(rig)
        assert_equal(rig.snapshot(), files)
        assert_equal(rig.records.count(), 0)
        assert_equal(len(rig.mac.receipts()), 0)

    # A parent that another account owns: the host sees the scratch user as not root.
    var rig = Rig("act-unsafe-owner")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.mkdir("/Library", 0o755)
    var stranger = rig.host_with(Ids(rig.euid + 1, rig.ids.wheel, rig.ids.admin))
    var failed = False
    try:
        _ = rig.pkg_on(stranger^).activate(order, dir, None)
    except e:
        failed = True
        assert_true(e.reason() == Reason.UNSAFE_DIRECTORY)
    assert_true(failed)
    _no_install_ran(rig)
    assert_equal(len(rig.mac.receipts()), 0)


# Proves a parent directory only the admin group can also write is accepted. Catches a parent directory that the group `admin`
# may write being refused as `unsafe_directory`.
def test_activate_accepts_a_parent_directory_only_the_admin_group_can_also_write() raises:
    var rig = Rig("act-admin")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.mkdir("/Library", 0o775)
    var admin = rig.host_with(Ids(rig.euid, rig.egid + 1, rig.egid))
    _ = rig.pkg_on(admin^).activate(order, dir, None)


# Proves a busy installer, in either case of its text, defers the order and changes nothing. Catches a busy installer being
# reported as `installer_error` (a failed order) instead of a deferred one.
def test_a_busy_installer_defers_the_order_and_changes_nothing() raises:
    var stdouts: List[String] = ["", "The Installer Is Busy\n"]
    var stderrs: List[String] = ["installer: Another install is already in progress.\n", ""]
    for n in range(2):
        var rig = Rig("act-busy")
        rig.mac.add(v1().with_install(Install.fails(1, stdouts[n], stderrs[n])))
        var order = rig.order_run("1.0", BOTH())
        var dir = rig.stage(order, "svc-1.0")
        var err = _failure(rig, order, dir, None)
        assert_true(err.reason() == Reason.PACKAGE_MANAGER_BUSY)
        assert_true(err.reason().outcome() == Outcome.DEFERRED)
        assert_true(err.reason().class_of() == Class.ENVIRONMENT)
        assert_equal(rig.snapshot(), "")
        assert_equal(len(rig.mac.receipts()), 0)
        assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)


def _failing(n: Int) -> Install:
    if n == 0:
        return Install.fails(1, "", "installer: Package name is svc\ninstaller: The install failed.\n\n")
    if n == 1:
        return Install.keeps_old_receipt()
    return Install.other_bytes(home("svc"), "tampered")


# Proves a failed installer on an update, followed by the core's rollback, ends as before. Catches a failed `installer`
# (non-zero exit, no version in the receipt, a file that is not the sealed one) leaving the host changed after the core's
# rollback to the previous version.
def test_an_installer_error_on_an_update_is_followed_by_a_rollback_that_ends_as_before() raises:
    for n in range(3):
        var i = installed("act-update-fails")
        i.rig.write(home("data/user.db"), "user data", 0o600)
        i.rig.mac.add(v2().with_install(_failing(n)))
        var order2 = i.rig.order("2.0")
        var dir2 = i.rig.stage(order2, "svc-2.0")
        var files = i.rig.snapshot()
        var receipts = i.rig.mac.receipts()
        var record = i.rig.records.get(SERVICE).value().copy()
        var err = _failure(i.rig, order2, dir2, replaces(i.dir1, i.order1))
        assert_true(err.reason() == Reason.INSTALLER_ERROR, String(n) + ": " + String(err))
        assert_true(err.reason().class_of() == Class.RELEASE)
        assert_true(i.rig.records.get(SERVICE).value().pending, "the record says an install was cut short")
        if n == 0:
            assert_equal(err.detail(), "installer exited Some(1): installer: The install failed.")
        assert_true(i.rig.activate(i.order1, i.dir1, replaces(dir2, order2)) == Activated.none())
        assert_equal(i.rig.snapshot(), files)
        assert_true(i.rig.mac.receipts()[0] == receipts[0])
        assert_true(i.rig.records.get(SERVICE).value() == record)
        assert_true(i.rig.mac.enabled("svc.worker").value())


# Proves a failed first install followed by the core's removal leaves no file, directory or receipt. Catches a failed first
# install leaving files, directories or a receipt after the core's removal.
def test_an_installer_error_on_a_first_install_is_followed_by_a_removal_that_ends_as_before() raises:
    for n in range(3):
        var rig = Rig("act-first-fails")
        rig.mac.add(v1().with_install(_failing(n)))
        var order = rig.order_run("1.0", BOTH())
        var dir = rig.stage(order, "svc-1.0")
        var err = _failure(rig, order, dir, None)
        assert_true(err.reason() == Reason.INSTALLER_ERROR, String(n))
        rig.pkg().remove(order, [dir])
        assert_equal(rig.snapshot(), "")
        assert_equal(len(rig.mac.receipts()), 0)


# Proves a tool that cannot run or fails during activate is reported with its reason. Catches an `installer` that cannot run or
# times out being taken for a success, a failing `launchctl` ignored, or a receipt read that fails reported as a missing receipt.
def test_a_tool_that_cannot_run_or_fails_during_activate_is_reported_with_its_reason() raises:
    var tools: List[Tool] = [Tool.INSTALLER, Tool.INSTALLER, Tool.LAUNCHCTL, Tool.LAUNCHCTL, Tool.PKGUTIL, Tool.PKGUTIL, Tool.PKGUTIL]
    var verbs: List[String] = ["-allowUntrusted", "-allowUntrusted", "enable", "enable", "--pkg-info-plist", "--pkg-info-plist", "--pkg-info-plist"]
    var faults = List[Fault]()
    faults.append(Fault.spawn())
    faults.append(Fault.timed_out())
    faults.append(Fault.output(1, "", "no such service"))
    faults.append(Fault.spawn())
    faults.append(Fault.spawn())
    faults.append(Fault.output(2, "", "boom"))
    faults.append(Fault.output(0, "junk", ""))
    var expected: List[Reason] = [
        Reason.INSTALLER_ERROR,
        Reason.INSTALLER_ERROR,
        Reason.INSTALLER_ERROR,
        Reason.IO_ERROR,
        Reason.IO_ERROR,
        Reason.IO_ERROR,
        Reason.IO_ERROR,
    ]
    for n in range(len(tools)):
        var rig = Rig("act-tool-fails")
        rig.mac.add(v1())
        var order = rig.order_run("1.0", BOTH())
        var dir = rig.stage(order, "svc-1.0")
        rig.mac.fault(tools[n], [verbs[n]], faults[n])
        var err = _failure(rig, order, dir, None)
        assert_true(err.reason() == expected[n], verbs[n] + ": " + String(err))
    # The receipt read after `installer` fails to run.
    var rig = Rig("act-tool-fails-prove")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    rig.mac.fault_nth(Tool.PKGUTIL, ["--pkg-info-plist"], 1, 1, Fault.spawn())
    assert_true(_failure(rig, order, dir, None).reason() == Reason.IO_ERROR)


# Proves a file-info that fails or prints no property list is io_error. Catches a `--file-info-plist` that fails or prints no
# property list being read as "no receipt lists the file".
def test_a_file_info_that_fails_or_is_unreadable_during_activate_is_io_error() raises:
    var codes: List[Int] = [1, 0]
    var outs: List[String] = ["", "junk"]
    var errs: List[String] = ["boom", ""]
    for n in range(2):
        var i = installed("act-file-info")
        var next = i.stage_v2()
        i.rig.mac.fault(Tool.PKGUTIL, ["--file-info-plist"], Fault.output(codes[n], outs[n], errs[n]))
        var err = _failure(i.rig, next.order, next.dir, replaces(i.dir1, i.order1))
        assert_true(err.reason() == Reason.IO_ERROR)
        assert_equal(len(i.rig.mac.calls_of(Tool.INSTALLER)), 1)


# Proves a version directory without a tree, a record store that fails to load or to save, or a lock that cannot be taken is
# io_error before anything installs. Catches such a failure going on to install.
def test_activate_reports_io_error_for_a_missing_tree_a_failing_record_store_or_lock() raises:
    var rig = Rig("act-io")
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    var empty = join(rig.packages, "empty")
    mkdir_p(empty)
    assert_true(_failure(rig, order, empty, None).reason() == Reason.IO_ERROR, "no staged tree")
    assert_true(_failure(rig, order, dir, replaces(empty, order)).reason() == Reason.IO_ERROR, "no kept tree")
    rig.records.fail_load(True)
    assert_true(_failure(rig, order, dir, None).reason() == Reason.IO_ERROR, "record load")
    rig.records.fail_load(False)
    rig.records.fail_save_nth(0)
    assert_true(_failure(rig, order, dir, None).reason() == Reason.IO_ERROR, "pending save")
    assert_equal(len(rig.mac.calls_of(Tool.INSTALLER)), 0)
    rig.records.fail_save_nth(1)
    assert_true(_failure(rig, order, dir, None).reason() == Reason.IO_ERROR, "done save")

    var locked = Rig("act-io-lock")
    locked.mac.add(v1())
    var locked_dir = locked.stage(order, "svc-1.0")
    locked.lock_path = join(locked.root, "missing/dir/lock")
    assert_true(_failure(locked, order, locked_dir, None).reason() == Reason.IO_ERROR, "lock")


# Proves a rollback with no `from` after a cut-short update deletes what the failed version installed. Catches a rollback after
# an `activate` that failed once its `installer` ran (`current` still names the previous version, so the core gives no `from`)
# leaving the files only the failed version installed, which then no receipt and no kept `Bom` would list.
def test_a_rollback_with_no_from_after_a_cut_short_update_deletes_what_the_failed_version_installed() raises:
    var i = installed("act-cut-short")
    i.rig.mac.add(v2().with_install(Install.other_bytes(home("svc"), "tampered")))
    var order2 = i.rig.order("2.0")
    var dir2 = i.rig.stage(order2, "svc-2.0")
    var files = i.rig.snapshot()
    var record = i.rig.records.get(SERVICE).value().copy()
    assert_true(
        _failure(i.rig, order2, dir2, replaces(i.dir1, i.order1)).reason() == Reason.INSTALLER_ERROR
    )
    assert_true(contains(i.rig.paths(), home("lib/x")), "the failed version's installer ran")
    assert_true(i.rig.activate(i.order1, i.dir1, None) == Activated.none())
    assert_equal(i.rig.snapshot(), files)
    assert_true(i.rig.records.get(SERVICE).value() == record)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
