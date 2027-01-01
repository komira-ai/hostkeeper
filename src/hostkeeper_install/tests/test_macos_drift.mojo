# =============================================================================
# test_macos_drift.mojo -- the observer's drift check of the `macos-pkg` installer, with no tool run.
# =============================================================================
#
# The port of the observer's tests of crates/hostkeeper-install/tests/macos_pkg/drift.rs (under the same names): what is and is
# not drift, and which files are hashed again.
#
# Not ported: the repair of each drift by the next update (`repaired`, which runs `activate` over a hand-made drift) beyond the
# one case `test_activate_installs_over_a_file_no_receipt_lists_and_over_the_same_identifiers_hand_install` of
# `test_macos_activate.mojo`. The drift test of `host_errors.rs` is in
# `test_macos_host_errors.mojo`.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod

from hostkeeper_install._sys import mkdir_p, symlink, unlink
from hostkeeper_install.fakes_apt_verbs import write_text
from hostkeeper_install.fakes_mac import Content, IDENTIFIER, SERVICE
from hostkeeper_install.fakes_mac_rig import BOTH, Installed, Rig, home, installed, v1
from hostkeeper_install.macos_drift import Drift, Seen, observe
from hostkeeper_install.macos_record import PkgRecord


def _observe_now(i: Installed, mut seen: Seen) raises -> Optional[Drift]:
    return observe(i.rig.host(), IDENTIFIER, i.rig.records.get(SERVICE), Optional[String](i.dir1), seen)


def _drift(found: Optional[String], recorded: Optional[String], files: List[String]) -> Drift:
    return Drift(found.copy(), recorded.copy(), files.copy())


# Proves an unchanged installation is no drift and its files are not hashed again. Catches an intact installation reported as
# drift, or a file whose size, mode and time are unchanged being hashed at every heartbeat.
def test_an_unchanged_installation_is_no_drift_and_its_files_are_not_hashed_again() raises:
    var i = installed("drift-none")
    var seen = Seen()
    assert_false(Bool(_observe_now(i, seen)))
    assert_equal(len(seen.hashed), 5)
    assert_false(Bool(_observe_now(i, seen)))
    assert_equal(len(seen.hashed), 0)


# Proves a receipt at another version is drift. Catches a receipt at a version other than the record's going unreported.
def test_a_receipt_at_another_version_is_drift() raises:
    var i = installed("drift-version")
    i.rig.mac.set_receipt(IDENTIFIER, "0.9", ["Library/Application Support/svc/svc"])
    var seen = Seen()
    var drift = _observe_now(i, seen)
    assert_true(Bool(drift))
    assert_true(drift.value() == _drift(Optional[String]("0.9"), Optional[String]("1.0"), List[String]()))


# Proves a receipt where no record names the package is drift. Catches a package installed by hand before hostkeeper's first
# install going unreported.
def test_a_receipt_where_no_record_names_the_package_is_drift() raises:
    var i = installed("drift-no-record")
    var seen = Seen()
    var drift = observe(i.rig.host(), IDENTIFIER, None, None, seen)
    assert_true(drift.value() == _drift(Optional[String]("1.0"), None, List[String]()))


# Proves a record with no receipt is drift. Catches a receipt forgotten by hand going unreported.
def test_a_record_with_no_receipt_is_drift() raises:
    var i = installed("drift-no-receipt")
    i.rig.mac.forget(IDENTIFIER)
    var seen = Seen()
    assert_true(_observe_now(i, seen).value() == _drift(None, Optional[String]("1.0"), List[String]()))


# Proves a deleted payload file and a file with other bytes are drift, and stay drift until repaired, hashing only what changed.
# Catches a missing or changed payload file going unreported, a file seen to differ being forgotten while it is unchanged, or a
# restored file still reported.
def test_a_deleted_payload_file_and_a_file_with_other_bytes_are_drift_and_stay_drift_until_repaired() raises:
    var i = installed("drift-files")
    var seen = Seen()
    assert_false(Bool(_observe_now(i, seen)))
    i.rig.remove_file(home("VERSION"))
    i.rig.write(home("svc"), "tampered program, longer", 0o755)
    var first = _observe_now(i, seen)
    var drift = first.take()
    assert_true(drift.found.value() == "1.0" and drift.recorded.value() == "1.0")
    assert_true(drift.files == [home("VERSION"), home("svc")])
    assert_true(seen.hashed == [home("svc")], "the deleted file needs no hash, the others are unchanged")
    var again = _observe_now(i, seen)
    assert_equal(len(again.take().files), 2)
    assert_equal(len(seen.hashed), 0)
    i.rig.write(home("VERSION"), "1.0", 0o644)
    i.rig.write(home("svc"), "program svc 1.0", 0o755)
    assert_false(Bool(_observe_now(i, seen)))
    assert_equal(len(seen.hashed), 2)


# Proves a file whose mode changed is hashed again and found intact. Catches a changed mode not triggering a new hash, or a file
# with the same bytes under a new mode reported as drift.
def test_a_file_whose_mode_changed_is_hashed_again_and_found_intact() raises:
    var i = installed("drift-mode")
    var seen = Seen()
    _ = _observe_now(i, seen)
    chmod(i.rig.real(home("svc")), 0o700)
    assert_false(Bool(_observe_now(i, seen)))
    assert_true(seen.hashed == [home("svc")])


# Proves a pending record is not drift and a record without its directory checks the receipt only. Catches an `activate` still
# running being reported as drift, or a recorded version whose directory is gone hiding a receipt at another version.
def test_a_pending_record_is_not_drift_and_a_record_without_its_directory_checks_the_receipt_only() raises:
    var i = installed("drift-pending")
    var pending = i.rig.records.get(SERVICE).value().copy()
    pending.pending = True
    i.rig.mac.set_receipt(IDENTIFIER, "0.9", List[String]())
    var seen = Seen()
    assert_false(Bool(observe(i.rig.host(), IDENTIFIER, Optional[PkgRecord](pending^), Optional[String](i.dir1), seen)))
    var drift = observe(i.rig.host(), IDENTIFIER, i.rig.records.get(SERVICE), None, seen)
    assert_true(drift.value() == _drift(Optional[String]("0.9"), Optional[String]("1.0"), List[String]()))


# Proves a receipt file that is corrupt or cannot be read is an error, not drift. Catches a receipt file that is corrupt or cannot
# be read being taken for "no receipt".
def test_an_unreadable_or_corrupt_receipt_file_is_an_error_not_drift() raises:
    var i = installed("drift-receipt-io")
    var path = i.rig.real("/var/db/receipts/dev.svc.server.plist")
    write_text(path, "not a plist")
    var failed = False
    try:
        var fresh = Seen()
        _ = _observe_now(i, fresh)
    except e:
        failed = True
        assert_true(String(e).startswith("the receipt of dev.svc.server "), String(e))
    assert_true(failed)
    unlink(path)
    mkdir_p(path)
    failed = False
    try:
        var fresh = Seen()
        _ = _observe_now(i, fresh)
    except e:
        failed = True
    assert_true(failed)


# Proves a link of the payload moved to another target is drift. Catches a link of the payload moved to another target going
# unreported.
def test_a_link_of_the_payload_is_checked_by_its_target() raises:
    var rig = Rig("drift-link")
    rig.mac.add(v1().put(home("current"), Content.link("svc"), 0o755))
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.manual_dir("1.0", "svc-1.0")
    _ = rig.activate(order, dir, None)
    var seen = Seen()
    assert_false(Bool(observe(rig.host(), IDENTIFIER, rig.records.get(SERVICE), Optional[String](dir), seen)))
    rig.remove_file(home("current"))
    symlink("elsewhere", rig.real(home("current")))
    var drift = observe(rig.host(), IDENTIFIER, rig.records.get(SERVICE), Optional[String](dir), seen)
    assert_true(drift.value().files == [home("current")])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
