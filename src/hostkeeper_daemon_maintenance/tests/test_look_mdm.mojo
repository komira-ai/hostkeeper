# =============================================================================
# test_look_mdm.mojo -- the collector `mdm` of the maintenance look: the device-management settings of a Mac that must not be set,
# over a scratch directory standing for the host's files, filled with fixtures at their host paths.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_mdm_tests.rs (fourteen tests). Files read, staged by the BUCK `test_data` of
# this file: `fixtures/maintenance/mdm/**` (binary and XML property lists) from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the property lists are komira's `PlistValue`; the section is compared by encoding.
#
# Tests:
#   test_the_collector_is_named_mdm_and_is_built_over_the_host  -- the name. Catches a renamed collector.
#   test_a_mac_with_no_files_is_clean_with_its_facts_present  -- no file: the Mac's facts are there with no conflict. Catches a
#       clean Mac that has no facts.
#   test_each_key_set_on_reports_exactly_its_name  -- each of the fifteen names alone by the one key that sets it on. Catches a key
#       reported under another name.
#   test_an_xcode_with_an_app_store_receipt_reports_xcode_app_store  -- the sixteenth name. Catches a receipt not looked for.
#   test_a_mac_with_every_key_set_reports_all_sixteen_in_order  -- all sixteen, in the order of the design. Catches a changed order.
#   test_reported_is_what_a_mac_with_every_key_set_reports  -- `reported()` is that list, each once. Catches a name the runbook
#       lists and the collector never reports.
#   test_keys_set_off_and_unrelated_keys_report_none  -- false and 0 are off; keys that name nothing of software updates report
#       none. Catches an off key reported.
#   test_the_declarations_are_read_by_every_shape_they_take  -- a target build version, the second automatic key, a state with no
#       settings declaration. Catches an enforcement missed by its build form.
#   test_a_binary_property_list_is_read_like_an_xml_one  -- the fixtures of the restrictions and the enforcement are binary, the
#       others XML. Catches a binary list unread.
#   test_an_unreadable_property_list_is_an_error_in_each_source  -- garbage in each of the three sources is
#       `<path> is not a property list`. Catches an unreadable file reported as a clean Mac.
#   test_a_property_list_with_an_array_on_top_is_an_error  -- `<path> is not a dictionary`. Catches an array read as no keys.
#   test_an_xcode_without_a_receipt_adds_nothing  -- no receipt, and a receipt of another app. Catches any app's receipt counted.
#   test_a_per_user_managed_preferences_file_is_not_read  -- a user's subdirectory sets nothing. Catches a user file read as the
#       device's.
#   test_an_applications_that_is_not_a_directory_is_an_error  -- the reason of the listing. Catches an unlistable directory read as
#       no Xcode.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import MacUpdateFacts

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_mdm import (
    APP_STORE_XCODE,
    AUTOMATIC_ACTIONS,
    BETA,
    DDM_STATE,
    DEFERRALS,
    ENFORCED,
    MANAGED_PREFERENCES,
    MdmConflicts,
    mdm_at_host,
    reported,
)
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.report_bounds import MAX_MDM_CONFLICTS
from hostkeeper_daemon_maintenance.testing_look import mac_facts, scratch, section_eq
from hostkeeper_daemon_maintenance.testing_mac import fixture_bytes, put_bytes, section_of_mac

comptime RESTRICTIONS_PATH = "/Library/Managed Preferences/com.apple.applicationaccess.plist"
comptime SOFTWARE_UPDATE_PATH = "/Library/Managed Preferences/com.apple.SoftwareUpdate.plist"
comptime RECEIPT = "/Applications/Xcode.app/Contents/_MASReceipt/receipt"


struct _Case(Copyable, Movable):
    """A name, the host path of the file that sets it and the fixture holding that one key on."""

    var name: String
    var path: String
    var fixture: String

    def __init__(out self, name: String, path: String, fixture: String):
        self.name = name.copy()
        self.path = path.copy()
        self.fixture = fixture.copy()


def _cases() -> List[_Case]:
    """Each of the fifteen names set by a file, the host path of the file that sets it and the fixture holding that one key on."""
    var out = List[_Case]()
    out.append(_Case(ENFORCED, DDM_STATE, "ddm/enforcement-specific.plist"))
    out.append(_Case(DEFERRALS, DDM_STATE, "ddm/deferrals.plist"))
    out.append(_Case(AUTOMATIC_ACTIONS, DDM_STATE, "ddm/automatic-actions.plist"))
    out.append(_Case(BETA, DDM_STATE, "ddm/beta.plist"))
    var restrictions = [
        "forceDelayedSoftwareUpdates",
        "forceDelayedMajorSoftwareUpdates",
        "forceDelayedAppSoftwareUpdates",
        "enforcedSoftwareUpdateDelay",
        "enforcedSoftwareUpdateMajorOSDeferredInstallDelay",
        "enforcedSoftwareUpdateMinorOSDeferredInstallDelay",
        "enforcedSoftwareUpdateNonOSDeferredInstallDelay",
    ]
    for i in range(len(restrictions)):
        out.append(_Case(restrictions[i], RESTRICTIONS_PATH, "restrictions/" + restrictions[i] + ".plist"))
    var updates = [
        "CatalogURL",
        "AllowPreReleaseInstallation",
        "AutomaticallyInstallMacOSUpdates",
        "restrict-software-update-require-admin-to-install",
    ]
    for i in range(len(updates)):
        out.append(_Case(updates[i], SOFTWARE_UPDATE_PATH, "softwareupdate/" + updates[i] + ".plist"))
    return out^


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _mac(name: String, files: List[Tuple[String, String]]) raises -> String:
    """A Mac whose files are the fixtures `files` (host path, fixture) put in its scratch directory; a fixture of `""` is an empty
    file."""
    var dir = scratch(name)
    for i in range(len(files)):
        if files[i][1] == "":
            put_bytes(dir, files[i][0], List[UInt8]())
        else:
            put_bytes(dir, files[i][0], fixture_bytes("mdm/" + files[i][1]))
    return dir^


def _collect(dir: String) raises String -> Section:
    return MdmConflicts[HostPlists](HostPlists(HostRoot.at(dir)), HostRoot.at(dir)).collect(_look())


def _failure(dir: String) raises -> String:
    try:
        _ = _collect(dir)
    except e:
        return e.copy()
    raise Error("the collector succeeded, a failure was expected")


def _section(conflicts: List[String]) -> Section:
    return section_of_mac(Optional[MacUpdateFacts](mac_facts(mdm_conflicts=conflicts.copy())))


def _conflicts(dir: String) raises -> List[String]:
    return _collect(dir).mac.value().mdm_conflicts.copy()


def _all_files() -> List[Tuple[String, String]]:
    var files = List[Tuple[String, String]]()
    files.append((String(DDM_STATE), String("ddm/all.plist")))
    files.append((String(RESTRICTIONS_PATH), String("restrictions/all.plist")))
    files.append((String(SOFTWARE_UPDATE_PATH), String("softwareupdate/all.plist")))
    files.append((String(RECEIPT), String("")))
    return files^


def _one(path: String, fixture: String) -> List[Tuple[String, String]]:
    var files = List[Tuple[String, String]]()
    files.append((path.copy(), fixture.copy()))
    return files^


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


# Proves the collector's name, which a failed look's reason starts with, and that the one over the host's own files is built.
# Catches a renamed collector.
def test_the_collector_is_named_mdm_and_is_built_over_the_host() raises:
    assert_equal(mdm_at_host().name(), "mdm")


# Proves a Mac with none of the files is clean: the Mac's facts are there with no conflict. Catches a clean Mac that has no facts.
def test_a_mac_with_no_files_is_clean_with_its_facts_present() raises:
    var dir = _mac("look_mdm_clean", List[Tuple[String, String]]())
    assert_true(section_eq(_collect(dir), _section(List[String]())))


# Proves each of the fifteen names that a file sets is reported alone by the one key that sets it on. Catches a key reported under
# another name.
def test_each_key_set_on_reports_exactly_its_name() raises:
    var cases = _cases()
    assert_equal(len(cases), MAX_MDM_CONFLICTS - 1)
    for i in range(len(cases)):
        var dir = _mac("look_mdm_each", _one(cases[i].path, cases[i].fixture))
        assert_true(section_eq(_collect(dir), _section(_names(cases[i].name))), cases[i].name)


# Proves the sixteenth name, the App Store's Xcode, is reported for an Xcode holding a receipt. Catches a receipt not looked for.
def test_an_xcode_with_an_app_store_receipt_reports_xcode_app_store() raises:
    var dir = _mac("look_mdm_receipt", _one(RECEIPT, ""))
    assert_true(section_eq(_collect(dir), _section(_names(APP_STORE_XCODE))))


# Proves a Mac with every key set reports all 16 names, in the order of the design. Catches a changed order of the names.
def test_a_mac_with_every_key_set_reports_all_sixteen_in_order() raises:
    var dir = _mac("look_mdm_all", _all_files())
    var expected = _names(
        ENFORCED,
        DEFERRALS,
        AUTOMATIC_ACTIONS,
        BETA,
        "forceDelayedSoftwareUpdates",
        "forceDelayedMajorSoftwareUpdates",
        "forceDelayedAppSoftwareUpdates",
        "enforcedSoftwareUpdateDelay",
        "enforcedSoftwareUpdateMajorOSDeferredInstallDelay",
        "enforcedSoftwareUpdateMinorOSDeferredInstallDelay",
        "enforcedSoftwareUpdateNonOSDeferredInstallDelay",
        "CatalogURL",
        "AllowPreReleaseInstallation",
        "AutomaticallyInstallMacOSUpdates",
        "restrict-software-update-require-admin-to-install",
        APP_STORE_XCODE,
    )
    assert_equal(len(expected), MAX_MDM_CONFLICTS)
    assert_true(section_eq(_collect(dir), _section(expected)))


# Proves `reported()` is every name the collector reports, in its order, each once: a Mac with every key set reports exactly that
# list, and each key set alone reports one name of it. Catches a name the runbook lists and the collector never reports.
def test_reported_is_what_a_mac_with_every_key_set_reports() raises:
    var dir = _mac("look_mdm_reported", _all_files())
    var names = reported()
    assert_true(section_eq(_collect(dir), _section(names)))
    assert_equal(len(names), MAX_MDM_CONFLICTS)
    for i in range(len(names)):
        for j in range(i):
            assert_true(names[i] != names[j], names[i])
    var cases = _cases()
    for i in range(len(cases)):
        assert_equal(cases[i].name, names[i])
    assert_equal(names[len(names) - 1], APP_STORE_XCODE)


# Proves keys set off (false, 0) and keys that name nothing of software updates report none. Catches an off key reported.
def test_keys_set_off_and_unrelated_keys_report_none() raises:
    var files = List[Tuple[String, String]]()
    files.append((String(DDM_STATE), String("ddm/off.plist")))
    files.append((String(RESTRICTIONS_PATH), String("restrictions/off.plist")))
    files.append((String(SOFTWARE_UPDATE_PATH), String("softwareupdate/off.plist")))
    assert_true(section_eq(_collect(_mac("look_mdm_off", files)), _section(List[String]())))
    var unrelated = _mac("look_mdm_unrelated", _one(RESTRICTIONS_PATH, "restrictions/unrelated.plist"))
    assert_true(section_eq(_collect(unrelated), _section(List[String]())))


# Proves a target build version enforces an update like a target OS version, and that the second automatic key and a state without
# the settings declaration are read. Catches an enforcement missed by its build form.
def test_the_declarations_are_read_by_every_shape_they_take() raises:
    var build = _mac("look_mdm_build", _one(DDM_STATE, "ddm/enforcement-build.plist"))
    assert_equal(_conflicts(build), _names(ENFORCED))
    var security = _mac("look_mdm_security", _one(DDM_STATE, "ddm/automatic-actions-security.plist"))
    assert_equal(_conflicts(security), _names(AUTOMATIC_ACTIONS))
    var bare = _mac("look_mdm_bare", _one(DDM_STATE, "ddm/bare.plist"))
    assert_equal(len(_conflicts(bare)), 0)
    var none = _mac("look_mdm_no_settings", _one(DDM_STATE, "ddm/no-settings.plist"))
    assert_equal(len(_conflicts(none)), 0)


# Proves binary property lists, as a Mac writes the files of Managed Preferences, are read the same as XML ones: the fixtures of the
# restrictions and the enforcement are binary. Catches a binary list unread.
def test_a_binary_property_list_is_read_like_an_xml_one() raises:
    var binary = fixture_bytes("mdm/restrictions/all.plist")
    assert_equal(String(unsafe_from_utf8=Span(binary)[0:8]), "bplist00")
    var enforcement = fixture_bytes("mdm/ddm/enforcement-specific.plist")
    assert_equal(String(unsafe_from_utf8=Span(enforcement)[0:8]), "bplist00")
    var xml = fixture_bytes("mdm/ddm/deferrals.plist")
    assert_equal(String(unsafe_from_utf8=Span(xml)[0:5]), "<?xml")
    var files = List[Tuple[String, String]]()
    files.append((String(DDM_STATE), String("ddm/deferrals.plist")))
    files.append((String(RESTRICTIONS_PATH), String("restrictions/enforcedSoftwareUpdateDelay.plist")))
    var dir = _mac("look_mdm_binary", files)
    assert_equal(_conflicts(dir), _names(DEFERRALS, "enforcedSoftwareUpdateDelay"))


# Proves a file that is there and is not a property list is reported unreadable, in each of the three sources, and never as a clean
# Mac. Catches an unreadable file read as a Mac with nothing set.
def test_an_unreadable_property_list_is_an_error_in_each_source() raises:
    var paths = [String(DDM_STATE), String(RESTRICTIONS_PATH), String(SOFTWARE_UPDATE_PATH)]
    for i in range(len(paths)):
        var dir = _mac("look_mdm_garbage", _one(paths[i], "garbage.bin"))
        assert_equal(_failure(dir), paths[i] + " is not a property list")


# Proves a property list whose top is an array is reported as not a dictionary. Catches an array read as a dictionary of no keys.
def test_a_property_list_with_an_array_on_top_is_an_error() raises:
    var dir = _mac("look_mdm_array", _one(SOFTWARE_UPDATE_PATH, "softwareupdate/array.plist"))
    assert_equal(_failure(dir), String(SOFTWARE_UPDATE_PATH) + " is not a dictionary")


# Proves an Xcode without a receipt, and an app other than an Xcode with one, add nothing. Catches any app's receipt counted.
def test_an_xcode_without_a_receipt_adds_nothing() raises:
    var files = List[Tuple[String, String]]()
    files.append((String("/Applications/Xcode.app/Contents/Info.plist"), String("")))
    files.append((String("/Applications/Other.app/Contents/_MASReceipt/receipt"), String("")))
    var dir = _mac("look_mdm_no_receipt", files)
    assert_true(section_eq(_collect(dir), _section(List[String]())))


# Proves only the device's files at the top of Managed Preferences are read: a user's subdirectory holding a software-update file
# with a catalog sets nothing. Catches a user's file read as the device's.
def test_a_per_user_managed_preferences_file_is_not_read() raises:
    var dir = _mac(
        "look_mdm_user",
        _one(String(MANAGED_PREFERENCES) + "/someone/com.apple.SoftwareUpdate.plist", "softwareupdate/CatalogURL.plist"),
    )
    assert_true(section_eq(_collect(dir), _section(List[String]())))


# Proves an Applications that cannot be listed fails the collector with the reason of the listing. Catches an unlistable directory
# read as no Xcode.
def test_an_applications_that_is_not_a_directory_is_an_error() raises:
    var dir = _mac("look_mdm_applications_file", _one("/Applications", ""))
    var error = _failure(dir)
    assert_true(error.startswith("/Applications could not be read: "), error)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
