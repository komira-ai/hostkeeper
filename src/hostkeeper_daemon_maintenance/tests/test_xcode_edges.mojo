# =============================================================================
# test_xcode_edges.mojo -- the failures the `xcode` kind reports for a file it cannot read, and the texts of the values it prints.
# =============================================================================
#
# Tests:
#   test_the_values_the_kinds_print_say_what_they_hold -- the text of a signature report and its links, of the `macos` plan and of each
#       form of install. Catches a message that loses the build, the label or the app.
#   test_a_version_list_that_cannot_be_read_is_reported_at_each_step -- a `Contents/version.plist` that is a directory: the stage's
#       look at an installed Xcode, at a staged one, the apply's place and verify, and the check's version step each name the file.
#       Catches a list read as missing, which would stage or install over an Xcode that is there.
#   test_a_version_list_with_a_key_missing_is_said_in_the_version_step -- no version and no build in the list, each said in the check's
#       `version` step and refused `xcode_build_mismatch`. Catches an app accepted whose list names one of them only.
#   test_an_archive_that_is_gone_or_not_a_file_is_not_checked -- the check directory holds no archive, or a directory in its place:
#       `xcode_staging_failed` with no exit code. Catches an archive refused for the Mac's fault.
#   test_a_leftover_removal_and_a_missing_xcodebuild_are_handled -- a `removing-<version>` left in the staging directory is removed
#       first, and an installed Xcode with no `xcodebuild` is not taken. Catches a removal that fails on its own leftovers.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_steps._sys import IoError, chmod, geteuid, join, lstat

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, maintain_of
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.macos_plan import Install, Plan
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT
from hostkeeper_daemon_maintenance.testing_look import mkdir, put, scratch
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_xcode import FakePrograms, apple_report, bytes_text, chunks_of, entry_of, version_plist
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_apply import Apply, XCODEBUILD
from hostkeeper_daemon_maintenance.xcode_check import ArchiveCheck, CHECK_DIR
from hostkeeper_daemon_maintenance.probe_kind import bounded
from hostkeeper_daemon_maintenance.xcode_files import head_of, is_real_dir, is_trusted, make_dir, remove_path
from hostkeeper_daemon_maintenance.macos_plan import PlanFile
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.xcode_programs import ProcessPrograms
from hostkeeper_daemon_maintenance.xcode_signature import Link, Report
from hostkeeper_daemon_maintenance.xcode_stage import CODESIGN, PKGUTIL, STAGING, XIP, Stage
from hostkeeper_daemon_maintenance.xcode_stage import apps_in
from hostkeeper_daemon_maintenance.xcode_store import ChunkSink, FakeStore, GetError, StoreError

comptime GIB: UInt64 = 1024 * 1024 * 1024


def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


def _data() -> List[UInt8]:
    return bytes_text("an Xcode archive, a few bytes long, with a made-up body")


def _params(entry: XcodeEntry, default: String) raises -> MaintainParams:
    var order = maintain_of("run-1", [Kind.xcode().wire()])
    order.xcodes.append(entry.copy())
    order.xcode_default = default.copy()
    return MaintainParams.new(order^)


def _stage(dir: String, store: FakeStore, programs: FakePrograms) -> Stage[FakeStore, FakePrograms, FixedSpace, HostPlists]:
    return Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
        store.copy(), programs.copy(), FixedSpace(100 * GIB), HostPlists(HostRoot.at(dir)), HostRoot.at(dir)
    )


def _apply(dir: String, programs: FakePrograms) -> Apply[FakePrograms, HostPlists]:
    return Apply[FakePrograms, HostPlists](programs.copy(), HostPlists(HostRoot.at(dir)), HostRoot.at(dir))


# Proves the text of a signature report and its links, of the plan and of each install form. Catches a message that loses the build,
# the label or the app.
def test_the_values_the_kinds_print_say_what_they_hold() raises:
    assert_equal(String(Link("Apple Root CA", "AB")), 'Link { name: "Apple Root CA", sha256: "AB" }')
    var report = Report()
    assert_equal(String(report), "Report { status: None, chain: [] }")
    report.status = Optional[String]("signed Apple Software")
    report.chain.append(Link("A", "1"))
    report.chain.append(Link("B", "2"))
    assert_equal(
        String(report),
        'Report { status: Some("signed Apple Software"), chain: [Link { name: "A", sha256: "1" }, Link { name: "B", sha256: "2" }] }',
    )
    assert_true(report != Report())
    assert_equal(
        String(Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", True))),
        'Plan { build: "25H62", install: Update { label: "macOS Tahoe 26.7-25H62", authrestart: True } }',
    )
    assert_equal(String(Install.upgrade("/Applications/Install macOS Tahoe" + ".app")), 'Upgrade { app: "/Applications/Install macOS Tahoe' + ".app" + '" }')


def _dir_list(dir: String, host: String) raises:
    """A `version.plist` that is a directory at `host`."""
    mkdir(dir, host + "/Contents/version.plist")


# Proves a version list that is a directory is reported by name at each step that reads one. Catches a list read as missing, which
# would stage or install over an Xcode that is there.
def test_a_version_list_that_cannot_be_read_is_reported_at_each_step() raises:
    var entry = entry_of(_data(), "16.4", "16F6")
    var dir = scratch("xcode_edges_unreadable")
    mkdir(dir, "/Applications")
    _dir_list(dir, "/Applications/Xcode-16.4.app")
    var store = FakeStore()
    var programs = FakePrograms()
    var order = List[XcodeEntry]()
    order.append(entry.copy())
    var seen = Optional[KindError]()
    try:
        _stage(dir, store, programs).run(order)
    except e:
        seen = Optional[KindError](e^)
    assert_equal(seen.value().reason, "xcode_installed_unreadable")
    var params = _params(entry, "")
    var placed = Optional[KindError]()
    try:
        _ = _apply(dir, programs).cutover(params)
    except e:
        placed = Optional[KindError](e^)
    assert_equal(placed.value().reason, "xcode_installed_unreadable")
    var verified = Optional[KindError]()
    try:
        _apply(dir, programs).verify(params)
    except e:
        verified = Optional[KindError](e^)
    assert_equal(verified.value().reason, "xcode_build_mismatch")
    var staged = scratch("xcode_edges_staged")
    mkdir(staged, "/Applications")
    make_dir(HostRoot.at(staged).path(STAGING))
    _dir_list(staged, String(STAGING) + "/" + entry.sha256 + "/Xcode.app")
    var cutover = Optional[KindError]()
    try:
        _ = _apply(staged, programs).cutover(params)
    except e:
        cutover = Optional[KindError](e^)
    assert_equal(cutover.value().reason, "xcode_not_staged")
    var again = Optional[KindError]()
    try:
        _stage(staged, store, programs).run(order)
    except e:
        again = Optional[KindError](e^)
    assert_equal(again.value().reason, "xcode_build_mismatch")
    var check = scratch("xcode_edges_check")
    mkdir(check, "/Applications")
    var data = _data()
    var checking = FakeStore()
    checking.then_body(chunks_of(data, 16))
    var progs = FakePrograms()
    var archive_check = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](_stage(check, checking, progs))
    archive_check.prepare(order)
    progs.then(String("/usr/bin/sw_vers"), 0, "", "")
    progs.then(String("/usr/bin/uname"), 0, "", "")
    progs.then(String(PKGUTIL), 0, apple_report(), "")
    progs.then_making(String(XIP), "", words("Xcode.app/Contents/version.plist/x"), words("x"))
    var steps = archive_check.steps(order)
    assert_equal(len(steps), 7)
    assert_equal(steps[5].name, "version")
    assert_true("Contents/version.plist" in steps[5].output)
    assert_false(Bool(steps[6].exit_code))
    assert_true(steps[6].output.startswith("xcode_staging_failed: "))


# Proves a list with no version, or with no build, is said in the `version` step and refused `xcode_build_mismatch`. Catches an app
# accepted whose list names one of them only.
def test_a_version_list_with_a_key_missing_is_said_in_the_version_step() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var order = List[XcodeEntry]()
    order.append(entry.copy())
    var outputs = words("version.plist has no CFBundleShortVersionString", "version.plist has no ProductBuildVersion")
    var lists = words(
        "<plist version=\"1.0\"><dict><key>ProductBuildVersion</key><string>16F6</string></dict></plist>",
        "<plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>16.4</string></dict></plist>",
    )
    for i in range(2):
        var dir = scratch("xcode_edges_keys" + String(i))
        mkdir(dir, "/Applications")
        var store = FakeStore()
        store.then_body(chunks_of(data, 16))
        var programs = FakePrograms()
        var check = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](_stage(dir, store, programs))
        check.prepare(order)
        programs.then(String("/usr/bin/sw_vers"), 0, "", "")
        programs.then(String("/usr/bin/uname"), 0, "", "")
        programs.then(String(PKGUTIL), 0, apple_report(), "")
        programs.then_making(String(XIP), "", words("Xcode.app/Contents/version.plist"), words(lists[i]))
        var steps = check.steps(order)
        assert_equal(steps[5].name, "version")
        assert_equal(steps[5].output, outputs[i])
        assert_true(steps[6].output.startswith("xcode_build_mismatch: the app is Xcode "))


# Proves a check directory with no archive, or a directory where the archive is, ends the steps with `xcode_staging_failed` and no
# exit code. Catches an archive refused for the Mac's fault.
def test_an_archive_that_is_gone_or_not_a_file_is_not_checked() raises:
    var entry = entry_of(_data(), "16.4", "16F6")
    var order = List[XcodeEntry]()
    order.append(entry.copy())
    var gone = scratch("xcode_edges_gone")
    mkdir(gone, "/Applications")
    make_dir(HostRoot.at(gone).path(CHECK_DIR))
    var programs = FakePrograms()
    programs.then(String("/usr/bin/sw_vers"), 0, "", "")
    programs.then(String("/usr/bin/uname"), 0, "", "")
    var check = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](_stage(gone, FakeStore(), programs))
    var steps = check.steps(order)
    assert_false(Bool(steps[len(steps) - 1].exit_code))
    assert_true(steps[len(steps) - 1].output.startswith("xcode_staging_failed: cannot read "))
    var dir = scratch("xcode_edges_dir")
    mkdir(dir, "/Applications")
    make_dir(HostRoot.at(dir).path(CHECK_DIR))
    mkdir(dir, String(CHECK_DIR) + "/Xcode.xip")
    var progs = FakePrograms()
    progs.then(String("/usr/bin/sw_vers"), 0, "", "")
    progs.then(String("/usr/bin/uname"), 0, "", "")
    var other = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](_stage(dir, FakeStore(), progs))
    var listed = other.steps(order)
    # The step output is cut to the probe's bound, which a long temporary directory reaches: the whole text is asserted, cut the same way.
    var archive = HostRoot.at(dir).path(CHECK_DIR) + "/Xcode.xip"
    assert_equal(listed[len(listed) - 1].output, bounded("xcode_staging_failed: " + archive + " is not a file")[0])
    assert_false(_exists(HostRoot.at(dir).path(CHECK_DIR)))


# Proves a `removing-<version>` left in the staging directory is removed first and an installed Xcode with no `xcodebuild` is not
# taken. Catches a removal that fails on its own leftovers.
def test_a_leftover_removal_and_a_missing_xcodebuild_are_handled() raises:
    var entry = entry_of(_data(), "16.4", "16F6")
    var dir = scratch("xcode_edges_leftover")
    mkdir(dir, "/Applications")
    var programs = FakePrograms()
    var app = "/Applications/Xcode-16.4.app"
    put(dir, app + "/Contents/version.plist", version_plist("16.4", "16F6"))
    var order = maintain_of("run-1", [Kind.xcode().wire()])
    order.xcodes.append(entry.copy())
    order.xcode_default = "16.4"
    order.xcode_remove = words("15.0")
    var params = MaintainParams.new(order^)
    var taken = Optional[KindError]()
    try:
        _ = _apply(dir, programs).cutover(params)
    except e:
        taken = Optional[KindError](e^)
    assert_equal(taken.value().reason, "xcode_install_taken")
    assert_true("no such file or directory" in taken.value().detail)
    put(dir, app + "/" + String(XCODEBUILD), "#!xcodebuild")
    make_dir(HostRoot.at(dir).path(STAGING))
    put(dir, "/Applications/Xcode-15.0.app/Contents/version.plist", version_plist("15.0", "15A1"))
    put(dir, String(STAGING) + "/removing-15.0/leftover", "x")
    var x4 = app + "/" + String(XCODEBUILD)
    programs.then(x4, 0, "", "")
    programs.then(x4, 0, "", "")
    programs.then(String(XCODE_SELECT), 0, "", "")
    _ = _apply(dir, programs).cutover(params)
    assert_false(_exists(HostRoot.at(dir).path("/Applications/Xcode-15.0.app")))
    assert_false(_exists(HostRoot.at(dir).path(String(STAGING) + "/removing-15.0")))
    var host = ProcessPrograms()
    var echoed = host.run("/bin/echo", words("a", "b"), dir, 30)
    assert_equal(echoed.stdout_text(), "a b\n")


struct RefusingSink(ChunkSink, Movable):
    def __init__(out self):
        pass

    def put(mut self, chunk: List[UInt8]) raises IoError:
        raise IoError.own(IoError.OTHER, "the disk is full")


# Proves a sink that refuses a chunk ends the read as a sink failure naming why, a fake with no answer left says so, and a plan that
# cannot be written names its file. Catches a refused chunk read as stored.
def test_a_sink_that_refuses_a_chunk_and_a_fake_with_no_answer_are_reported() raises:
    var store = FakeStore()
    var chunks = List[List[UInt8]]()
    chunks.append(bytes_text("abc"))
    store.then_body(chunks^)
    var sink = RefusingSink()
    var failure = Optional[StoreError]()
    try:
        _ = store.get_from("/v1/xcode/x", 0, 10, 30, sink)
    except e:
        failure = Optional[StoreError](e^)
    assert_equal(failure.value(), StoreError.of_get(GetError.sink("the disk is full")))
    var programs = FakePrograms()
    var spawn = Optional[ToolFailure]()
    try:
        _ = programs.run("/usr/bin/nothing", List[String](), "/", 1)
    except e:
        spawn = Optional[ToolFailure](e^)
    assert_equal(spawn.value().kind, ToolFailure.SPAWN)
    var written = Optional[String]()
    try:
        PlanFile(Optional[String]("/no/such/dir/for/a/plan")).save(
            "run-1", Plan("25H62", Install.update("macOS 26.7-25H62", False))
        )
    except why:
        written = Optional[String](String(why))
    assert_true(Bool(written))
    assert_true("could not be written" in written.value())


# Proves a file below a directory nobody can read is reported, not taken for missing. Catches a Mac whose volume cannot be read
# treated as one with nothing on it.
def test_a_file_below_a_directory_nobody_can_read_is_reported_not_taken_for_missing() raises:
    if geteuid() == 0:
        print("skipped: root reads a directory whose mode is 0, so none can be unreadable")
        return
    var dir = scratch("xcode_edges_locked")
    mkdir(dir, "/Applications/inside")
    var locked = HostRoot.at(dir).path("/Applications")
    chmod(locked, 0o000)
    var below = join(locked, "inside/Xcode-16.4.app")
    assert_false(is_real_dir(below))
    assert_false(is_trusted(below))
    var removed = Optional[KindError]()
    try:
        remove_path(below)
    except e:
        removed = Optional[KindError](e^)
    var head = Optional[KindError]()
    try:
        _ = head_of(below, 4)
    except e:
        head = Optional[KindError](e^)
    var apps = Optional[KindError]()
    try:
        _ = apps_in(below)
    except e:
        apps = Optional[KindError](e^)
    var entry = entry_of(_data(), "16.4", "16F6")
    var placed = Optional[KindError]()
    var params = _params(entry, "")
    try:
        _ = _apply(dir, FakePrograms()).cutover(params)
    except e:
        placed = Optional[KindError](e^)
    chmod(locked, 0o755)
    assert_equal(removed.value().reason, "xcode_staging_failed")
    assert_equal(head.value().reason, "xcode_staging_failed")
    assert_equal(apps.value().reason, "xcode_staging_failed")
    assert_equal(placed.value().reason, "xcode_installed_unreadable")
    var staging = scratch("xcode_edges_staging_unlisted")
    mkdir(staging, "/Applications")
    make_dir(HostRoot.at(staging).path(STAGING))
    chmod(HostRoot.at(staging).path(STAGING), 0o300)
    var order = List[XcodeEntry]()
    order.append(entry.copy())
    var listing = Optional[KindError]()
    try:
        _stage(staging, FakeStore(), FakePrograms()).run(order)
    except e:
        listing = Optional[KindError](e^)
    # The stage removes the directory it could not list (it is empty); one that is left is made readable for the next run.
    if _exists(HostRoot.at(staging).path(STAGING)):
        chmod(HostRoot.at(staging).path(STAGING), 0o700)
    assert_equal(listing.value().reason, "xcode_staging_failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
