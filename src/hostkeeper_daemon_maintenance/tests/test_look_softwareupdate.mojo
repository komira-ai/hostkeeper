# =============================================================================
# test_look_softwareupdate.mojo -- what `softwareupdate` lists on a Mac, read for the collector `macos`, and which of it is due.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_softwareupdate_tests.rs (fourteen tests): `parse_softwareupdate_list` over the
# listings of `softwareupdate --list` and `--list-full-installers` of each macOS release the farm runs (26 and 27), each read whole
# and compared by equality, and which of them `macos_due` makes due. Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/softwareupdate/*.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: a due item is compared with `dues_eq` (the generated message has no `__eq__`: two items are equal when
# they encode to the same bytes); the listings are `Equatable` structs.
#
# Tests:
#   test_a_minor_update_with_a_restart_is_due_with_a_reboot  -- macOS 26 listing of a minor update with `Action: restart` and the
#       Command Line Tools: each read whole, the minor update due with a reboot. Catches a restart lost or the tools made due.
#   test_a_macos_27_minor_update_is_due  -- the same on a macOS 27 listing. Catches a parser tied to one release's lines.
#   test_a_minor_update_without_a_restart_is_due_with_no_reboot  -- no `Action` is no reboot. Catches a reboot assumed.
#   test_a_listing_with_no_update_has_nothing_due  -- no update on 26 and 27, and the empty text. Catches a heading counted as
#       unknown or an update invented.
#   test_a_listed_major_upgrade_is_due_after_the_minor_update  -- the major upgrade `--list` names is due after the minor update,
#       whatever the group allows. Catches a major upgrade left out of the report.
#   test_a_full_installer_of_a_higher_major_version_is_due  -- the installers of 26 and 27 read whole; the one of a higher major
#       version is due, named by its title; none of its own or lower. Catches a lower installer made due.
#   test_only_the_newest_major_upgrade_is_due  -- a newer installer wins over the listed upgrade; of equal versions the listed
#       update with its label wins. Catches two major upgrades due, or the wrong of two equal ones.
#   test_an_unknown_line_is_counted  -- a field it does not know, an unknown line after a label and a details line with no label:
#       four counted and the one good update kept. Catches an unknown line guessed at.
#   test_malformed_updates_are_counted  -- each malformed shape of an update counted, the update kept where the Rust keeps it.
#       Catches an update with no title or version kept, or a malformed one not counted.
#   test_malformed_installers_are_counted  -- an installer with no build, version or title counted and dropped; an unknown action
#       or deferral counted and kept. Catches an installer without a build made due.
#   test_an_installer_after_a_bare_label_counts_the_label  -- a label with no details before an installer line is counted.
#       Catches a label lost.
#   test_what_is_never_due  -- an update that is not macOS, a lower major version, a version with no major number, and a running
#       version with none. Catches Safari or an older macOS made due.
#   test_a_due_item_is_cut_to_its_bounds  -- label to 64 bytes, versions to 32. Catches a text over the wire's bound.
#   test_the_major_version_is_the_first_number  -- the number before the first `.`, none when it is no number. Catches a version
#       with a suffix read as none.
#   test_a_size_is_kept_only_in_whole_kib  -- whole KiB in bytes, any other size unknown and the line not counted, the largest that
#       fits and one more. Catches a size in another unit read as KiB, or one too large wrapped to a small number.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind

from hostkeeper_daemon_maintenance.collect_proto import new_due
from hostkeeper_daemon_maintenance.look_softwareupdate import (
    FullInstaller,
    ListedUpdate,
    SoftwareUpdateListing,
    kib_bytes,
    macos_due,
    major_of,
    parse_softwareupdate_list,
)
from hostkeeper_daemon_maintenance.report_bounds import MAX_DUE_LABEL, MAX_DUE_VERSION
from hostkeeper_daemon_maintenance.testing_look import dues_eq, repeat
from hostkeeper_daemon_maintenance.testing_mac import fixture_text
from hostkeeper_steps._sys import IoError

comptime _DIR = "softwareupdate/"


def _update(label: String, title: String, version: String, restart: Bool) -> ListedUpdate:
    return ListedUpdate(label, title, version, restart, Optional[UInt64]())


def _installer(title: String, version: String, build: String) -> FullInstaller:
    return FullInstaller(title, version, build, Optional[UInt64]())


def _sized(var update: ListedUpdate, kib: UInt64) -> ListedUpdate:
    """`update` of a listing line whose `Size` is `kib` KiB."""
    update.size = Optional[UInt64](kib * 1024)
    return update^


def _sized_installer(var installer: FullInstaller, kib: UInt64) -> FullInstaller:
    installer.size = Optional[UInt64](kib * 1024)
    return installer^


def _updates(var list: List[ListedUpdate], unparsed: UInt32) -> SoftwareUpdateListing:
    return SoftwareUpdateListing(list^, List[FullInstaller](), unparsed)


def _installers(var list: List[FullInstaller]) -> SoftwareUpdateListing:
    return SoftwareUpdateListing(List[ListedUpdate](), list^, 0)


def _macos(from_: String, to: String, needs_reboot: Bool, label: String) -> DueItem:
    return new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), from_, to, needs_reboot, label, False)


def _due(*items: DueItem) -> List[DueItem]:
    var out = List[DueItem]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _text(name: String) raises IoError -> String:
    return fixture_text(String(_DIR) + name)


def _lines(*rows: String) -> String:
    """The rows, each ended by a line feed."""
    var out = String()
    for i in range(len(rows)):
        out += rows[i] + "\n"
    return out^


# Proves a macOS 26 listing of a minor update that says `Action: restart` is read with its label, title, version, restart and size,
# the Command Line Tools beside it with no restart, and no line unknown; the minor update is due with a reboot, from the running
# version, and the tools are not. Catches a restart lost, or the Command Line Tools made due as a macOS update.
def test_a_minor_update_with_a_restart_is_due_with_a_reboot() raises:
    var listing = parse_softwareupdate_list(_text("macos26_list_restart.txt"))
    var expected = List[ListedUpdate]()
    expected.append(
        _sized(
            _update(
                "Command Line Tools for Xcode 26.4-26.4", "Command Line Tools for Xcode 26.4", "26.4", False
            ),
            912_346,
        )
    )
    expected.append(_sized(_update("macOS Tahoe 26.6.1-25G110", "macOS Tahoe 26.6.1", "26.6.1", True), 3_215_472))
    assert_true(listing == _updates(expected^, 0))
    assert_true(dues_eq(macos_due("26.6", listing), _due(_macos("26.6", "26.6.1", True, "macOS Tahoe 26.6.1-25G110"))))


# Proves a macOS 27 listing of a minor update with a restart is read and made due the same way. Catches a parser that knows only
# one release's lines.
def test_a_macos_27_minor_update_is_due() raises:
    var listing = parse_softwareupdate_list(_text("macos27_list_restart.txt"))
    var expected = List[ListedUpdate]()
    expected.append(_sized(_update("macOS 27.2-26C45", "macOS 27.2", "27.2", True), 3_670_016))
    assert_true(listing == _updates(expected^, 0))
    assert_true(dues_eq(macos_due("27.1", listing), _due(_macos("27.1", "27.2", True, "macOS 27.2-26C45"))))


# Proves a minor update whose details name no `Action` is due with no reboot. Catches a reboot assumed for every update.
def test_a_minor_update_without_a_restart_is_due_with_no_reboot() raises:
    var listing = parse_softwareupdate_list(_text("macos26_list_no_restart.txt"))
    var expected = List[ListedUpdate]()
    expected.append(
        _sized(_update("macOS Tahoe 26.6.1 (a)-25G110a", "macOS Tahoe 26.6.1 (a)", "26.6.1 (a)", False), 98_304)
    )
    assert_true(listing == _updates(expected^, 0))
    assert_true(
        dues_eq(
            macos_due("26.6.1", listing),
            _due(_macos("26.6.1", "26.6.1 (a)", False, "macOS Tahoe 26.6.1 (a)-25G110a")),
        )
    )


# Proves a listing with no update, on macOS 26 and on macOS 27, reads as nothing, no line unknown, and nothing is due; the empty text
# reads as nothing too. Catches a heading counted as an unknown line, or an update invented from nothing.
def test_a_listing_with_no_update_has_nothing_due() raises:
    var texts = [_text("macos26_list_none.txt"), _text("macos27_list_none.txt")]
    var running = [String("26.7"), String("27.2")]
    for i in range(2):
        var listing = parse_softwareupdate_list(texts[i])
        assert_true(listing == SoftwareUpdateListing(List[ListedUpdate](), List[FullInstaller](), 0))
        assert_equal(len(macos_due(running[i], listing)), 0)
    assert_true(
        parse_softwareupdate_list("") == SoftwareUpdateListing(List[ListedUpdate](), List[FullInstaller](), 0)
    )


# Proves a major upgrade `--list` names on macOS 26 is read, and is due after the minor update beside it, with a reboot: the daemon
# reports it whatever the group allows, which the coordinator judges. Catches a major upgrade the Mac is offered left out of its
# report, so a group that allows one never has it due.
def test_a_listed_major_upgrade_is_due_after_the_minor_update() raises:
    var listing = parse_softwareupdate_list(_text("macos26_list_major.txt"))
    var expected = List[ListedUpdate]()
    expected.append(_sized(_update("macOS Tahoe 26.7-25H62", "macOS Tahoe 26.7", "26.7", True), 4_718_592))
    expected.append(_sized(_update("macOS 27.1-26B70", "macOS 27.1", "27.1", True), 15_728_640))
    assert_true(listing == _updates(expected^, 0))
    assert_true(
        dues_eq(
            macos_due("26.6.1", listing),
            _due(
                _macos("26.6.1", "26.7", True, "macOS Tahoe 26.7-25H62"),
                _macos("26.6.1", "27.1", True, "macOS 27.1-26B70"),
            ),
        )
    )


# Proves the full installers of macOS 26 and 27 are read with title, version, build and size; on a Mac of macOS 26 the installer of
# 27 is a major upgrade, due and named by its title, and the installers of its own or a lower major version are never due. Catches
# an installer of the running or an older major version made due.
def test_a_full_installer_of_a_higher_major_version_is_due() raises:
    var on_26 = parse_softwareupdate_list(_text("macos26_full_installers.txt"))
    var expected_26 = List[FullInstaller]()
    expected_26.append(_sized_installer(_installer("macOS 27.1", "27.1", "26B70"), 16_252_928))
    expected_26.append(_sized_installer(_installer("macOS Tahoe", "26.7", "25H62"), 15_204_352))
    expected_26.append(_sized_installer(_installer("macOS Sequoia", "15.7.4", "24G517"), 14_680_064))
    assert_true(on_26 == _installers(expected_26^))
    assert_true(dues_eq(macos_due("26.6.1", on_26), _due(_macos("26.6.1", "27.1", True, "macOS 27.1"))))
    var on_27 = parse_softwareupdate_list(_text("macos27_full_installers.txt"))
    var expected_27 = List[FullInstaller]()
    expected_27.append(_sized_installer(_installer("macOS 27.2", "27.2", "26C45"), 16_515_072))
    expected_27.append(_sized_installer(_installer("macOS Tahoe", "26.7", "25H62"), 15_204_352))
    assert_true(on_27 == _installers(expected_27^))
    assert_equal(len(macos_due("27.1", on_27)), 0)


def _one(item: DueItem) -> List[DueItem]:
    var out = List[DueItem]()
    out.append(item.copy())
    return out^


# Proves that, of the major upgrades, only the newest is due: a full installer newer than the listed upgrade wins, and of equal
# versions the listed update (with its label) wins. Catches two major upgrades due, or the installer of an equal version taking
# the listed update's place.
def test_only_the_newest_major_upgrade_is_due() raises:
    var listing = parse_softwareupdate_list(_text("macos26_list_major.txt"))
    listing.installers = parse_softwareupdate_list(_text("macos26_full_installers.txt")).installers.copy()
    var due = macos_due("26.6.1", listing)
    assert_true(dues_eq(_one(due[1]), _due(_macos("26.6.1", "27.1", True, "macOS 27.1-26B70"))))
    listing.installers.append(_installer("macOS 28", "28.0", "27A100"))
    listing.installers.append(_installer("macOS 28 again", "28.0", "27A101"))
    due = macos_due("26.6.1", listing)
    assert_true(dues_eq(_one(due[1]), _due(_macos("26.6.1", "28.0", True, "macOS 28"))))


# Proves a line the parser does not know is counted and never guessed at: a details line with a field it does not know still gives
# its update (and is counted once), a `* Label:` line followed by an unknown line, the unknown line, and the details line after it
# with no label are each counted, and nothing of them is read as an update. Catches an unknown line read as an update.
def test_an_unknown_line_is_counted() raises:
    var listing = parse_softwareupdate_list(_text("macos27_list_unknown_line.txt"))
    var expected = List[ListedUpdate]()
    expected.append(_sized(_update("macOS 27.2-26C45", "macOS 27.2", "27.2", True), 3_670_016))
    assert_true(listing == _updates(expected^, 4))
    assert_true(dues_eq(macos_due("27.1", listing), _due(_macos("27.1", "27.2", True, "macOS 27.2-26C45"))))


# Proves each malformed shape of an update is counted: two labels in a row (the first counted), a label at the end with no details,
# a label that is empty, details with no title or no version (counted, no update), and details with a field twice, an `Action` or a
# `Recommended` it does not know, or a piece that is no field (counted, the update kept, an unknown action no restart). Catches a
# malformed update dropped without a count, or one with no title kept.
def test_malformed_updates_are_counted() raises:
    var text = _lines(
        "* Label: first",
        "* Label: second",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Action: restart,",
        "* Label: ",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7,",
        "* Label: no-title",
        "\tTitle: , Version: 26.7,",
        "* Label: no-version",
        "\tTitle: macOS Tahoe 26.7,",
        "* Label: twice",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Version: 26.8,",
        "* Label: action",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Action: log out,",
        "* Label: shut-down",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Action: shut down,",
        "* Label: recommended",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Recommended: MAYBE,",
        "* Label: comma",
        "\tTitle: Tools, for Xcode, Version: 26.4,",
        "* Label: last",
    )
    var listing = parse_softwareupdate_list(text)
    var expected = List[ListedUpdate]()
    expected.append(_update("second", "macOS Tahoe 26.7", "26.7", True))
    expected.append(_update("twice", "macOS Tahoe 26.7", "26.7", False))
    expected.append(_update("action", "macOS Tahoe 26.7", "26.7", False))
    expected.append(_update("shut-down", "macOS Tahoe 26.7", "26.7", True))
    expected.append(_update("recommended", "macOS Tahoe 26.7", "26.7", False))
    expected.append(_update("comma", "Tools", "26.4", False))
    assert_true(listing == _updates(expected^, 9))


# Proves a full installer's line with no build, no version or no title is counted and gives no installer, and one with an `Action`
# or a `Deferred` it does not know is counted and kept. Catches an installer with no build offered as due.
def test_malformed_installers_are_counted() raises:
    var text = _lines(
        "* Title: macOS 27.1, Version: 27.1, Deferred: NO",
        "* Title: macOS 27.1, Build: 26B70",
        "* Title: , Version: 27.1, Build: 26B70",
        "* Title: macOS 27.1, Version: 27.1, Build: 26B70, Action: restart",
        "* Title: macOS 27.1, Version: 27.1, Build: 26B70, Deferred: LATER",
    )
    var expected = List[FullInstaller]()
    expected.append(_installer("macOS 27.1", "27.1", "26B70"))
    expected.append(_installer("macOS 27.1", "27.1", "26B70"))
    assert_true(
        parse_softwareupdate_list(text) == SoftwareUpdateListing(List[ListedUpdate](), expected^, 5)
    )


# Proves an installer's line after a label that had no details counts the label, and the installer is still read. Catches a bare
# label that vanishes when an installer line follows it.
def test_an_installer_after_a_bare_label_counts_the_label() raises:
    var text = _lines("* Label: bare", "* Title: macOS 27.1, Version: 27.1, Build: 26B70")
    var expected = List[FullInstaller]()
    expected.append(_installer("macOS 27.1", "27.1", "26B70"))
    assert_true(
        parse_softwareupdate_list(text) == SoftwareUpdateListing(List[ListedUpdate](), expected^, 1)
    )


# Proves what is never due: an update that is not macOS, a macOS of a lower major version, and a macOS whose version has no major
# number; and nothing is due when the running version has none. Catches Safari, or an older macOS, made due.
def test_what_is_never_due() raises:
    var updates = List[ListedUpdate]()
    updates.append(_update("Safari", "Safari 27.2", "27.2", False))
    updates.append(_update("old", "macOS Sequoia 15.7.4", "15.7.4", True))
    updates.append(_update("odd", "macOS Tahoe", "next", True))
    updates.append(_update("Tahoe", "macOS Tahoe 26.7", "26.7", True))
    var installers = List[FullInstaller]()
    installers.append(_installer("Safari", "28.0", "1"))
    installers.append(_installer("macOS odd", "x.1", "1"))
    var with_installers = SoftwareUpdateListing(updates.copy(), installers^, 0)
    assert_true(dues_eq(macos_due("26.6", with_installers), _due(_macos("26.6", "26.7", True, "Tahoe"))))
    var listing = SoftwareUpdateListing(updates^, List[FullInstaller](), 0)
    assert_equal(len(macos_due("", listing)), 0)
    assert_equal(len(macos_due("unknown", listing)), 0)


# Proves a due item's texts are cut to the wire's bounds: the label to 64 bytes, the versions to 32. Catches a text over the wire's
# bound, which the report check would refuse whole.
def test_a_due_item_is_cut_to_its_bounds() raises:
    var label = repeat("L", MAX_DUE_LABEL + 10)
    var version = "26." + repeat("9", MAX_DUE_VERSION)
    var updates = List[ListedUpdate]()
    updates.append(_update(label, "macOS Tahoe", version, True))
    var due = macos_due("26.1", _updates(updates^, 0))
    var expected = _macos("26.1", String(version[byte=0:MAX_DUE_VERSION]), True, String(label[byte=0:MAX_DUE_LABEL]))
    assert_true(dues_eq(due, _due(expected)))


# Proves the major version is the number before the first `.`, and none when that is no number. Catches a version with a suffix, or
# a bare major version, read as none.
def test_the_major_version_is_the_first_number() raises:
    assert_equal(major_of("26.2").value(), 26)
    assert_equal(major_of("27").value(), 27)
    assert_equal(major_of("26.6.1 (a)").value(), 26)
    assert_true(not major_of("x.1"))
    assert_true(not major_of(""))


# Proves a `Size` is kept in bytes only when it is a whole number of KiB, on an update and on a full installer, and that any other
# size is kept unknown without counting the line: another unit, a fraction, no digits, a sign, and more bytes than `u64` holds.
# Catches a size in another unit read as KiB, or one too large wrapped to a small number, which would let the stage's free-space
# check pass on a guess.
def test_a_size_is_kept_only_in_whole_kib() raises:
    var text = _lines(
        "* Label: kib",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 12KiB,",
        "* Label: mib",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 12MiB,",
        "* Title: macOS 27.1, Version: 27.1, Size: 3KiB, Build: 26B70",
        "* Title: macOS 27.1, Version: 27.1, Size: 1.5KiB, Build: 26B70",
    )
    var updates = List[ListedUpdate]()
    updates.append(_sized(_update("kib", "macOS Tahoe 26.7", "26.7", False), 12))
    updates.append(_update("mib", "macOS Tahoe 26.7", "26.7", False))
    var installers = List[FullInstaller]()
    installers.append(_sized_installer(_installer("macOS 27.1", "27.1", "26B70"), 3))
    installers.append(_installer("macOS 27.1", "27.1", "26B70"))
    assert_true(parse_softwareupdate_list(text) == SoftwareUpdateListing(updates^, installers^, 0))
    assert_equal(kib_bytes("0KiB").value(), 0)
    assert_equal(kib_bytes("4718592KiB").value(), 4_831_838_208)
    var largest = UInt64.max // 1024
    assert_equal(kib_bytes(String(largest) + "KiB").value(), largest * 1024)
    var odd = [
        String("KiB"),
        String("12"),
        String("12 KiB"),
        String("+12KiB"),
        String("-12KiB"),
        String("12kib"),
        String(largest + 1) + "KiB",
        String("99999999999999999999999KiB"),
    ]
    for i in range(len(odd)):
        assert_true(not kib_bytes(odd[i]), odd[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
