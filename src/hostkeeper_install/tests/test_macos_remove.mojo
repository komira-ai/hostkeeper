# =============================================================================
# test_macos_remove.mojo -- `remove` and `retire` of the `macos-pkg` installer against a fake Mac.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/remove.rs (all its tests, under the same names).
#
# Deviations from the Rust: a table of cases is a loop over a list of names and the case of that number.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, rename

from hostkeeper_install._path import contains
from hostkeeper_install._sys import join, lstat, mkdir_p, rmdir, symlink
from hostkeeper_install.fakes_apt_verbs import is_dir, read_text, write_text
from hostkeeper_install.fakes_mac import Content, Fault, IDENTIFIER, SERVICE
from hostkeeper_install.fakes_mac_rig import BOTH, HOME, Installed, Rig, home, installed, replaces, v1
from hostkeeper_install.host import Kind
from hostkeeper_install.macos_order import Order
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import OUTPUT_MAX, Tool


def _failure(rig: Rig, order: Order, dirs: List[String]) raises -> Failure:
    try:
        rig.pkg().remove(order, dirs)
    except e:
        return e.copy()
    raise Error("taken: remove succeeded")


# Proves remove deletes every file the receipt lists, changed or not, keeps what the receipt does not list and forgets the
# receipt. Catches a changed file the receipt lists being left, a file the receipt does not list being deleted, or the receipt not
# being forgotten.
def test_remove_deletes_every_file_the_receipt_lists_changed_or_not_and_forgets_the_receipt() raises:
    var i = installed("rm-all")
    i.rig.write(home("svc"), "changed since the install", 0o755)
    i.rig.write(home("data/user.db"), "user data", 0o600)
    i.rig.write(home("cache.bin"), "made by a script", 0o644)
    i.rig.mac.clear_calls()
    i.rig.pkg().remove(i.order1, [i.dir1])
    var gone: List[String] = ["svc", "VERSION", "old/legacy"]
    for name in gone:
        assert_false(i.rig.exists(home(name)), name)
    assert_false(i.rig.exists("/Library/LaunchDaemons/svc.plist"))
    assert_false(i.rig.exists("/Library/LaunchDaemons"))
    assert_false(i.rig.exists(home("old")), "a created directory left empty")
    assert_equal(i.rig.read_at(home("data/user.db")), "user data")
    assert_equal(i.rig.read_at(home("cache.bin")), "made by a script")
    assert_true(i.rig.exists("/Library/Application Support"), "its child holds files the receipt does not list")
    assert_equal(len(i.rig.mac.receipts()), 0)
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--forget"), 1)
    assert_equal(len(i.rig.mac.calls_of(Tool.INSTALLER)), 0)


# Proves remove of a clean install leaves the host as it was, never deleting a directory that was there, and a second remove
# finds nothing to do. Catches a directory that was on the host before the install being deleted, a created one left behind, or a
# second `remove` failing.
def test_remove_of_a_clean_install_leaves_the_host_as_it_was_and_never_a_directory_that_was_there() raises:
    var rig = Rig("rm-clean")
    rig.mkdir("/Library", 0o755)
    rig.mac.add(v1())
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.stage(order, "svc-1.0")
    _ = rig.activate(order, dir, None)
    rig.pkg().remove(order, [dir])
    var paths = rig.paths()
    assert_equal(len(paths), 1)
    assert_equal(paths[0], "/Library")
    assert_equal(len(rig.mac.receipts()), 0)
    # Run again, it finds nothing left to do.
    rig.mac.clear_calls()
    rig.pkg().remove(order, [dir])
    assert_equal(rig.mac.runs_of(Tool.PKGUTIL, "--forget"), 0)


# Proves remove leaves a file a receipt of another identifier also lists. Catches a file that another package's receipt also
# lists being deleted.
def test_remove_leaves_a_file_a_receipt_of_another_identifier_also_lists() raises:
    var i = installed("rm-shared")
    i.rig.mac.set_receipt("com.other.pkg", "3", ["Library/Application Support/svc/VERSION"])
    i.rig.pkg().remove(i.order1, [i.dir1])
    assert_equal(i.rig.read_at(home("VERSION")), "1.0")
    assert_false(i.rig.exists(home("svc")))
    assert_true(Bool(i.rig.mac.receipt("com.other.pkg")))


# Proves remove deletes nothing through a linked parent and not the link's target. Catches a file being deleted through a link that
# replaced its directory.
def test_remove_deletes_nothing_through_a_linked_parent_and_no_link_target() raises:
    var i = installed("rm-link")
    var outside = join(i.rig.root, "outside")
    mkdir_p(outside)
    write_text(join(outside, "legacy"), "not ours")
    i.rig.remove_file(home("old/legacy"))
    rmdir(i.rig.real(home("old")))
    symlink(outside, i.rig.real(home("old")))
    i.rig.pkg().remove(i.order1, [i.dir1])
    assert_equal(read_text(join(outside, "legacy")), "not ours")
    assert_true(Kind.of_kind(lstat(i.rig.real(home("old"))).value().kind) == Kind.LINK)
    assert_false(i.rig.exists(home("svc")))


# Proves remove deletes a link of the payload itself. Catches a link the receipt lists being left behind.
def test_remove_deletes_a_link_of_the_payload_itself() raises:
    var rig = Rig("rm-own-link")
    rig.mac.add(v1().put(home("current"), Content.link("svc"), 0o755))
    var order = rig.order_run("1.0", BOTH())
    var dir = rig.manual_dir("1.0", "svc-1.0")
    _ = rig.activate(order, dir, None)
    assert_true(rig.exists(home("current")))
    rig.pkg().remove(order, [dir])
    assert_equal(rig.snapshot(), "")


# Proves remove deletes the files of both kept versions and of a hand install without a record. Catches a file only the previous
# `Bom` lists, or a file of a hand-installed receipt with no record, being left.
def test_remove_deletes_the_files_of_both_kept_versions_and_of_a_hand_install_without_a_record() raises:
    var i = installed("rm-both")
    var next = i.stage_v2()
    _ = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    i.rig.write(home("old/legacy"), "back again", 0o644)
    i.rig.pkg().remove(next.order, [next.dir, i.dir1])
    assert_false(i.rig.exists(home("old/legacy")), "a file only the previous Bom lists")
    assert_true(i.rig.exists(home("old")), "a directory hostkeeper did not create")

    var rig = Rig("rm-hand")
    var hand = v1().file("legacy-09", "x", 0o644)
    hand.name = "svc-0.9"
    rig.mac.add(hand^)
    rig.mac.install_by_hand("svc-0.9")
    rig.pkg().remove(rig.order("0.9"), List[String]())
    assert_false(rig.exists(home("legacy-09")))
    assert_false(rig.exists(home("svc")))
    assert_equal(len(rig.mac.receipts()), 0)


# Proves remove after a hand forget still deletes what a kept Bom lists and runs no forget. Catches a missing receipt stopping the
# deletion of the kept `Bom`'s files, or `--forget` being run for no receipt.
def test_remove_after_a_hand_forget_still_deletes_what_a_kept_bom_lists() raises:
    var i = installed("rm-forgotten")
    i.rig.mac.forget(IDENTIFIER)
    i.rig.mac.clear_calls()
    i.rig.pkg().remove(i.order1, [i.dir1])
    assert_equal(i.rig.snapshot(), "")
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--forget"), 0)


# Proves a failing pkgutil, a listing that may be cut, or an unreadable record or kept tree is io_error. Catches such a failure
# being taken as nothing to remove.
def test_remove_reports_io_error_when_a_listing_a_tool_or_the_records_fail() raises:
    var verbs: List[String] = ["--pkg-info-plist", "--only-files", "--only-files", "--file-info-plist", "--forget"]
    var faults = List[Fault]()
    faults.append(Fault.spawn())
    faults.append(Fault.output(1, "", "boom"))
    faults.append(Fault.output(0, String("x") * OUTPUT_MAX, ""))
    faults.append(Fault.output(1, "", "boom"))
    faults.append(Fault.output(1, "", "boom"))
    for n in range(len(verbs)):
        var i = installed("rm-io")
        i.rig.mac.fault(Tool.PKGUTIL, [verbs[n]], faults[n])
        var err = _failure(i.rig, i.order1, [i.dir1])
        assert_true(err.reason() == Reason.IO_ERROR, verbs[n])
    var i = installed("rm-io-records")
    i.rig.records.fail_load(True)
    assert_true(_failure(i.rig, i.order1, [i.dir1]).reason() == Reason.IO_ERROR)
    var empty = join(i.rig.packages, "empty")
    mkdir_p(empty)
    assert_true(_failure(i.rig, i.order1, [empty]).reason() == Reason.IO_ERROR, "no kept tree")


# Proves retire deletes a version directory (a sealed one included) and its seal, runs no tool and leaves another version. Catches
# a retired version leaving its directory or seal, touching another version, or running `installer` or `pkgutil`.
def test_retire_deletes_a_version_directory_and_its_seal_and_runs_no_tool() raises:
    var i = installed("retire")
    var next = i.stage_v2()
    var seal = next.dir + ".seal"
    write_text(seal, "seal")
    chmod(join(next.dir, "tree"), 0o555)
    chmod(join(join(next.dir, "tree"), "Library"), 0o555)
    i.rig.mac.clear_calls()
    i.rig.pkg().retire(next.dir)
    assert_false(Bool(lstat(next.dir)))
    assert_false(Bool(lstat(seal)))
    assert_true(is_dir(i.dir1), "another version is untouched")
    i.rig.pkg().retire(next.dir)
    assert_equal(len(i.rig.mac.calls()), 0)


# Proves remove touches nothing below a service directory that became a link. Catches a recorded directory below a link that
# replaced its parent being deleted, or the link's target being emptied.
def test_remove_touches_nothing_below_a_service_directory_that_became_a_link() raises:
    var i = installed("rm-home-link")
    var outside = join(i.rig.root, "outside")
    rename(i.rig.real(HOME), outside)
    symlink(outside, i.rig.real(HOME))
    i.rig.pkg().remove(i.order1, [i.dir1])
    assert_equal(read_text(join(outside, "svc")), "program svc 1.0")
    assert_equal(read_text(join(outside, "old/legacy")), "legacy")
    assert_true(Kind.of_kind(lstat(i.rig.real(HOME)).value().kind) == Kind.LINK)
    assert_false(i.rig.exists("/Library/LaunchDaemons"), "its own plists and directory were removed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
