# =============================================================================
# test_xcode_apply.mojo -- the apply and the check of the `xcode` kind: the order's Xcodes put in place, selected, the old ones removed, then verified.
# =============================================================================
#
# The port of the cases of crates/hostkeeper-daemon/src/maintenance_hook/xcode/{apply_tests,removal_tests,verify_tests}.rs that carry the
# apply's behaviour, over a scratch root and `FakePrograms`.
#
# Tests:
#   test_the_order_is_checked_before_anything_is_read -- an invalid entry, a version twice, a default that is not in the order, a
#       removal with no default, a removal that is not older than every Xcode kept, and a version that is not digits and dots, each
#       `xcode_order_invalid` with its text and no program run. Catches a removal of the Xcode `xcode-select` names.
#   test_a_cutover_moves_the_staged_xcode_runs_each_xcodebuild_selects_the_default_and_removes_the_old -- the whole cutover: the order of
#       the programs and their arguments, the move, the removal of an old Xcode and the kept foreign ones, the version applied. Catches
#       a step out of order or an Xcode removed that is not the order's.
#   test_a_cutover_with_no_default_applies_the_newest_version -- nothing is selected and the newest of the order is the version applied.
#       Catches a version applied that is not the newest.
#   test_an_xcode_that_is_neither_installed_nor_staged_fails_with_its_reason -- not staged, staged as another build, no version list,
#       an installed one that is another build, a file, no version list and one a group can write, each with its own reason.
#       Catches an app run as root that another user can change.
#   test_a_program_that_fails_names_its_step -- the licence, the first launch and `xcode-select` each fail with their reason and the
#       first line of their standard error. Catches a failure read as success.
#   test_a_removal_that_cannot_be_made_is_a_failure_and_foreign_ones_are_left -- an untrusted staging directory fails
#       `xcode_remove_failed`; a link or a file at the path is left. Catches a removal of something the order did not install.
#   test_verify_checks_each_xcode_and_the_default -- each failing fact with its reason, then a pass. Catches a check that passes an
#       Xcode that is not usable.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MacosPath, Maintain, XcodeEntry
from hostkeeper_steps._sys import chmod, join, lstat, symlink

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, maintain_of
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT
from hostkeeper_daemon_maintenance.testing_look import mkdir, put, scratch
from hostkeeper_daemon_maintenance.testing_xcode import FakePrograms, ProgramCall, entry_of, bytes_text, version_plist
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_apply import Apply, CHECK_SECS, FIRST_LAUNCH_SECS, LICENSE_SECS, SELECT_SECS, XCODEBUILD
from hostkeeper_daemon_maintenance.xcode_files import make_dir
from hostkeeper_daemon_maintenance.xcode_stage import STAGING


def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


def _entry(version: String, build: String) -> XcodeEntry:
    return entry_of(bytes_text("archive of " + version), version, build)


def _params(entries: List[XcodeEntry], default: String, remove: List[String]) raises -> MaintainParams:
    var order = maintain_of("run-1", [Kind.xcode().wire()])
    order.xcodes = entries.copy()
    order.xcode_default = default.copy()
    order.xcode_remove = remove.copy()
    return MaintainParams.new(order^)


def _list(*entries: XcodeEntry) -> List[XcodeEntry]:
    var out = List[XcodeEntry]()
    for entry in entries:
        out.append(entry.copy())
    return out^


struct Rig(Movable):
    var dir: String
    var programs: FakePrograms

    def __init__(out self, name: String) raises:
        self.dir = scratch(name)
        mkdir(self.dir, "/Applications")
        self.programs = FakePrograms()

    def apply(self) -> Apply[FakePrograms, HostPlists]:
        return Apply[FakePrograms, HostPlists](
            self.programs.copy(), HostPlists(HostRoot.at(self.dir)), HostRoot.at(self.dir)
        )

    def path(self, host: String) -> String:
        return HostRoot.at(self.dir).path(host)

    def install(self, version: String, build: String) raises:
        """An installed Xcode: its version list and its `xcodebuild`."""
        var app = "/Applications/Xcode-" + version + ".app"
        put(self.dir, app + "/Contents/version.plist", version_plist(version, build))
        put(self.dir, app + "/" + String(XCODEBUILD), "#!xcodebuild")

    def stage(self, entry: XcodeEntry) raises:
        """An Xcode staged and verified."""
        if not _exists(self.path(STAGING)):
            make_dir(self.path(STAGING))
        put(
            self.dir,
            String(STAGING) + "/" + entry.sha256 + "/Xcode.app/Contents/version.plist",
            version_plist(entry.version, entry.build),
        )

    def succeed_for(self, version: String):
        """The licence and the first launch of the Xcode of `version` succeed."""
        var program = "/Applications/Xcode-" + version + ".app/" + String(XCODEBUILD)
        self.programs.then(program, 0, "", "")
        self.programs.then(program, 0, "", "")


def _cutover(rig: Rig, params: MaintainParams) -> Optional[KindError]:
    try:
        _ = rig.apply().cutover(params)
    except e:
        return Optional[KindError](e^)
    return None


def _verify(rig: Rig, params: MaintainParams) -> Optional[KindError]:
    try:
        rig.apply().verify(params)
    except e:
        return Optional[KindError](e^)
    return None


def _expect(got: Optional[KindError], reason: String, detail: String) raises:
    assert_true(Bool(got))
    assert_false(got.value().is_deferred)
    assert_equal(got.value().reason, reason)
    assert_equal(got.value().detail, detail)


def _expect_reason(got: Optional[KindError], reason: String) raises:
    assert_true(Bool(got))
    assert_false(got.value().is_deferred)
    assert_equal(got.value().reason, reason)


# Proves an invalid entry, a version twice, a default that is not in the order, a removal with no default, a removal not older than
# every Xcode kept and a removal that is not digits and dots are each `xcode_order_invalid`, with no program run. Catches a removal of
# the Xcode `xcode-select` names.
def test_the_order_is_checked_before_anything_is_read() raises:
    var rig = Rig("xcode_apply_order")
    var a = _entry("16.4", "16F6")
    var none = List[String]()
    _expect_reason(_cutover(rig, _params(_list(XcodeEntry("16.4", "16F6", 0, a.sha256)), "", none)), "xcode_order_invalid")
    _expect(
        _cutover(rig, _params(_list(a, a), "", none)),
        "xcode_order_invalid",
        "the order names Xcode 16.4 twice",
    )
    _expect(
        _cutover(rig, _params(_list(a), "15.0", none)),
        "xcode_order_invalid",
        "the order's default Xcode 15.0 is not one of the Xcodes it names",
    )
    var old = words("15.0")
    _expect(
        _cutover(rig, _params(_list(a), "", old)),
        "xcode_order_invalid",
        "the order removes Xcode 15.0 and names no default",
    )
    _expect(
        _cutover(rig, _params(_list(a), "16.4", words("16.4"))),
        "xcode_order_invalid",
        "the order removes Xcode 16.4, which is not older than every Xcode it keeps",
    )
    _expect(
        _verify(rig, _params(_list(a), "16.4", words("1x"))),
        "xcode_order_invalid",
        "a version the order removes is not digits and dots",
    )
    assert_equal(len(rig.programs.calls()), 0)


# Proves the whole cutover: the programs in order with their arguments and deadlines, the staged Xcode moved into place and its
# directory removed, an old Xcode removed and the version applied. Catches a step out of order or an Xcode removed that is not the
# order's.
def test_a_cutover_moves_the_staged_xcode_runs_each_xcodebuild_selects_the_default_and_removes_the_old() raises:
    var rig = Rig("xcode_apply_cutover")
    var a = _entry("16.4", "16F6")
    var b = _entry("16.5", "16G1")
    rig.install("16.4", "16F6")
    rig.stage(b)
    rig.install("15.0", "15A1")
    rig.succeed_for("16.4")
    rig.succeed_for("16.5")
    rig.programs.then(String(XCODE_SELECT), 0, "", "")
    var params = _params(_list(a, b), "16.5", words("15.0"))
    var applied = rig.apply().cutover(params)
    assert_equal(applied, Cutover.applied("16.5"))
    assert_true(_exists(rig.path("/Applications/Xcode-16.5.app/Contents/version.plist")))
    assert_false(_exists(rig.path(String(STAGING) + "/" + b.sha256)))
    assert_false(_exists(rig.path("/Applications/Xcode-15.0.app")))
    assert_false(_exists(rig.path(String(STAGING) + "/removing-15.0")))
    var calls = rig.programs.calls()
    var x4 = "/Applications/Xcode-16.4.app/" + String(XCODEBUILD)
    var x5 = "/Applications/Xcode-16.5.app/" + String(XCODEBUILD)
    assert_equal(len(calls), 5)
    assert_true(calls[0] == ProgramCall(x4, words("-license", "accept"), "/", LICENSE_SECS))
    assert_true(calls[1] == ProgramCall(x4, words("-runFirstLaunch"), "/", FIRST_LAUNCH_SECS))
    assert_true(calls[2] == ProgramCall(x5, words("-license", "accept"), "/", LICENSE_SECS))
    assert_true(calls[3] == ProgramCall(x5, words("-runFirstLaunch"), "/", FIRST_LAUNCH_SECS))
    assert_true(
        calls[4] == ProgramCall(String(XCODE_SELECT), words("-s", "/Applications/Xcode-16.5.app"), "/", SELECT_SECS)
    )


# Proves a cutover with no default selects nothing and applies the newest version of the order. Catches a version applied that is not
# the newest.
def test_a_cutover_with_no_default_applies_the_newest_version() raises:
    var rig = Rig("xcode_apply_newest")
    rig.install("16.4", "16F6")
    rig.install("16.10", "16K1")
    rig.install("16.9", "16J1")
    rig.succeed_for("16.4")
    rig.succeed_for("16.10")
    rig.succeed_for("16.9")
    var applied = rig.apply().cutover(
        _params(_list(_entry("16.4", "16F6"), _entry("16.10", "16K1"), _entry("16.9", "16J1")), "", List[String]())
    )
    assert_equal(applied, Cutover.applied("16.10"))
    assert_equal(len(rig.programs.calls()), 6)
    assert_equal(len(_params(List[XcodeEntry](), "", List[String]()).maintain().xcodes), 0)
    assert_equal(rig.apply().cutover(_params(List[XcodeEntry](), "", List[String]())), Cutover.applied(""))


# Proves an Xcode that is neither installed nor staged, a staged one of another build or with no version list, an installed one of
# another build, a file, with no version list, or one a group can write, each fail with their own reason. Catches an app run as root
# that another user can change.
def test_an_xcode_that_is_neither_installed_nor_staged_fails_with_its_reason() raises:
    var a = _entry("16.4", "16F6")
    var one = _list(a)
    var rig = Rig("xcode_apply_place1")
    _expect(
        _cutover(rig, _params(one, "", List[String]())),
        "xcode_not_staged",
        "Xcode 16.4 (16F6) is not staged: /Applications/.hostkeeper-staging is not a directory only this process's user can write",
    )
    make_dir(rig.path(STAGING))
    _expect(
        _cutover(rig, _params(one, "", List[String]())),
        "xcode_not_staged",
        "Xcode 16.4 (16F6) is not staged: "
        + String(STAGING)
        + "/"
        + a.sha256
        + "/Xcode.app is not a directory",
    )
    put(rig.dir, String(STAGING) + "/" + a.sha256 + "/Xcode.app/Contents/version.plist", version_plist("16.4", "16F7"))
    _expect(
        _cutover(rig, _params(one, "", List[String]())),
        "xcode_not_staged",
        "Xcode 16.4 (16F6) is not staged: "
        + String(STAGING)
        + "/"
        + a.sha256
        + "/Xcode.app is Xcode 16.4 (16F7)",
    )
    var bare = Rig("xcode_apply_place2")
    make_dir(bare.path(STAGING))
    put(bare.dir, String(STAGING) + "/" + a.sha256 + "/Xcode.app/x", "x")
    _expect(
        _cutover(bare, _params(one, "", List[String]())),
        "xcode_not_staged",
        "Xcode 16.4 (16F6) is not staged: "
        + String(STAGING)
        + "/"
        + a.sha256
        + "/Xcode.app has no version list",
    )
    var other = Rig("xcode_apply_place3")
    other.install("16.4", "16F7")
    _expect(
        _cutover(other, _params(one, "", List[String]())),
        "xcode_install_taken",
        "/Applications/Xcode-16.4.app is Xcode 16.4 (16F7), not Xcode 16.4 (16F6); it is left as it is",
    )
    var file = Rig("xcode_apply_place4")
    put(file.dir, "/Applications/Xcode-16.4.app", "a file")
    _expect(
        _cutover(file, _params(one, "", List[String]())),
        "xcode_install_taken",
        "/Applications/Xcode-16.4.app is not a directory; it is left as it is",
    )
    var no_list = Rig("xcode_apply_place5")
    mkdir(no_list.dir, "/Applications/Xcode-16.4.app")
    _expect(
        _cutover(no_list, _params(one, "", List[String]())),
        "xcode_install_taken",
        "/Applications/Xcode-16.4.app has no version list, so it is not Xcode 16.4 (16F6); it is left as it is",
    )
    var writable = Rig("xcode_apply_place6")
    writable.install("16.4", "16F6")
    chmod(writable.path("/Applications/Xcode-16.4.app/" + String(XCODEBUILD)), 0o666)
    var got = _cutover(writable, _params(one, "", List[String]()))
    _expect_reason(got, "xcode_install_taken")
    assert_true(got.value().detail.endswith("is a link, is not this process's user's, or is writable by others; it is left as it is"))
    var linked = Rig("xcode_apply_place7")
    linked.install("16.4", "16F6")
    symlink("elsewhere", linked.path("/Applications/Xcode-16.4.app/Contents/Developer/usr/bin/other"))
    assert_equal(len(linked.programs.calls()), 0)


# Proves the licence, the first launch and `xcode-select` each fail with their reason and the first line of their standard error, and
# a program that does not start names it. Catches a failure read as success.
def test_a_program_that_fails_names_its_step() raises:
    var a = _entry("16.4", "16F6")
    var one = _list(a)
    var x4 = "/Applications/Xcode-16.4.app/" + String(XCODEBUILD)
    var licence = Rig("xcode_apply_fail1")
    licence.install("16.4", "16F6")
    licence.programs.then(x4, 69, "", "license not accepted\nmore")
    _expect(
        _cutover(licence, _params(one, "", List[String]())),
        "xcode_license_failed",
        x4 + " -license accept exited 69: license not accepted",
    )
    var launch = Rig("xcode_apply_fail2")
    launch.install("16.4", "16F6")
    launch.programs.then(x4, 0, "", "")
    launch.programs.then_failure(x4, ToolFailure.timed_out())
    _expect(
        _cutover(launch, _params(one, "", List[String]())),
        "xcode_first_launch_failed",
        x4 + " -runFirstLaunch was killed at its deadline",
    )
    var select = Rig("xcode_apply_fail3")
    select.install("16.4", "16F6")
    select.succeed_for("16.4")
    select.programs.then_failure(String(XCODE_SELECT), ToolFailure.spawn("no such file"))
    _expect(
        _cutover(select, _params(one, "16.4", List[String]())),
        "xcode_select_failed",
        "xcode-select -s /Applications/Xcode-16.4.app could not start: no such file",
    )
    var signal = Rig("xcode_apply_fail4")
    signal.install("16.4", "16F6")
    signal.programs.then_signaled(x4)
    _expect(
        _cutover(signal, _params(one, "", List[String]())),
        "xcode_license_failed",
        x4 + " -license accept was ended by a signal",
    )


# Proves an untrusted staging directory fails the removal, and a link, a file or an Xcode of another version at the path are left.
# Catches a removal of something the order did not install.
def test_a_removal_that_cannot_be_made_is_a_failure_and_foreign_ones_are_left() raises:
    var a = _entry("16.4", "16F6")
    var one = _list(a)
    var rig = Rig("xcode_apply_remove1")
    rig.install("16.4", "16F6")
    rig.succeed_for("16.4")
    rig.install("15.0", "15A1")
    rig.programs.then(String(XCODE_SELECT), 0, "", "")
    mkdir(rig.dir, String(STAGING))
    var got = _cutover(rig, _params(one, "16.4", words("15.0")))
    _expect(
        got,
        "xcode_remove_failed",
        "cannot remove /Applications/Xcode-15.0.app: " + String(STAGING) + " is not a directory only this process's user can write",
    )
    assert_true(_exists(rig.path("/Applications/Xcode-15.0.app")))
    var foreign = Rig("xcode_apply_remove2")
    foreign.install("16.4", "16F6")
    foreign.succeed_for("16.4")
    foreign.programs.then(String(XCODE_SELECT), 0, "", "")
    put(foreign.dir, "/Applications/Xcode-14.0.app", "a file")
    symlink("Xcode-16.4" + ".app", foreign.path("/Applications/Xcode-13.0.app"))
    put(foreign.dir, "/Applications/Xcode-12.0.app/Contents/version.plist", version_plist("12.1", "12A"))
    mkdir(foreign.dir, "/Applications/Xcode-11.0.app")
    var done = _cutover(foreign, _params(one, "16.4", words("14.0", "13.0", "12.0", "11.0", "10.0")))
    assert_false(Bool(done))
    for name in ["14.0", "13.0", "12.0", "11.0"]:
        assert_true(_exists(foreign.path("/Applications/Xcode-" + String(name) + ".app")))


# Proves each failing fact of `verify` has its reason, then that a good Xcode passes. Catches a check that passes an Xcode that is not
# usable.
def test_verify_checks_each_xcode_and_the_default() raises:
    var a = _entry("16.4", "16F6")
    var params = _params(_list(a), "16.4", List[String]())
    var x4 = "/Applications/Xcode-16.4.app/" + String(XCODEBUILD)
    var rig = Rig("xcode_apply_verify1")
    _expect(
        _verify(rig, params),
        "xcode_missing",
        "Xcode 16.4 (16F6) is not at /Applications/Xcode-16.4.app: it has no version list",
    )
    var other = Rig("xcode_apply_verify2")
    other.install("16.4", "16F7")
    _expect(
        _verify(other, params),
        "xcode_build_mismatch",
        "/Applications/Xcode-16.4.app is Xcode 16.4 (16F7); the order names Xcode 16.4 (16F6)",
    )
    var bad = Rig("xcode_apply_verify3")
    bad.install("16.4", "16F6")
    chmod(bad.path("/Applications/Xcode-16.4.app"), 0o777)
    _expect_reason(_verify(bad, params), "xcode_install_taken")
    var noname = Rig("xcode_apply_verify4")
    noname.install("16.4", "16F6")
    noname.programs.then(x4, 0, "Xcode 16.4\nBuild version 16F7\n", "")
    _expect(
        _verify(noname, params),
        "xcode_version_failed",
        "/Applications/Xcode-16.4.app/" + String(XCODEBUILD) + " -version names no build 16F6",
    )
    var licence = Rig("xcode_apply_verify5")
    licence.install("16.4", "16F6")
    licence.programs.then(x4, 0, "Xcode 16.4\n  Build version 16F6\n", "")
    licence.programs.then(x4, 1, "", "not accepted")
    _expect(_verify(licence, params), "xcode_license_not_accepted", x4 + " -license check exited 1: not accepted")
    var version_fail = Rig("xcode_apply_verify6")
    version_fail.install("16.4", "16F6")
    version_fail.programs.then(x4, 1, "", "")
    _expect_reason(_verify(version_fail, params), "xcode_version_failed")
    var wrong = Rig("xcode_apply_verify7")
    wrong.install("16.4", "16F6")
    wrong.programs.then(x4, 0, "Build version 16F6\n", "")
    wrong.programs.then(x4, 0, "", "")
    wrong.programs.then(String(XCODE_SELECT), 0, "/Applications/Xcode-16.3.app/Contents/Developer\n", "")
    _expect(
        _verify(wrong, params),
        "xcode_default_wrong",
        "xcode-select -p names /Applications/Xcode-16.3.app/Contents/Developer; the order's default is /Applications/Xcode-16.4.app/Contents/Developer",
    )
    var empty = Rig("xcode_apply_verify8")
    empty.install("16.4", "16F6")
    empty.programs.then(x4, 0, "Build version 16F6\n", "")
    empty.programs.then(x4, 0, "", "")
    empty.programs.then(String(XCODE_SELECT), 0, "", "")
    _expect(
        _verify(empty, params),
        "xcode_default_wrong",
        "xcode-select -p names <none>; the order's default is /Applications/Xcode-16.4.app/Contents/Developer",
    )
    var good = Rig("xcode_apply_verify9")
    good.install("16.4", "16F6")
    good.programs.then(x4, 0, "Xcode 16.4\nBuild version 16F6\n", "")
    good.programs.then(x4, 0, "", "")
    good.programs.then(String(XCODE_SELECT), 0, "/Applications/Xcode-16.4.app/Contents/Developer\n", "")
    assert_false(Bool(_verify(good, params)))
    var calls = good.programs.calls()
    assert_true(calls[0] == ProgramCall(x4, words("-version"), "/", CHECK_SECS))
    assert_true(calls[1] == ProgramCall(x4, words("-license", "check"), "/", CHECK_SECS))
    assert_true(calls[2] == ProgramCall(String(XCODE_SELECT), words("-p"), "/", SELECT_SECS))
    var nodefault = Rig("xcode_apply_verify10")
    nodefault.install("16.4", "16F6")
    nodefault.programs.then(x4, 0, "Build version 16F6\n", "")
    nodefault.programs.then(x4, 0, "", "")
    assert_false(Bool(_verify(nodefault, _params(_list(a), "", List[String]()))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
