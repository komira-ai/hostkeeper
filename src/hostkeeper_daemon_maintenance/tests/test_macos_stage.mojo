# =============================================================================
# test_macos_stage.mojo -- the stage of the `macos` kind over a fake Mac: what it lists, what it chooses to download, the space it
# demands, what it runs, and each way it defers.
# =============================================================================
#
# The port of the behaviour of crates/hostkeeper-daemon/src/maintenance_hook/macos/stage_tests.rs. The programs answer by program and
# exact argument list (`KeyedToolRunner`) and each run is kept with its deadline; what ran is asserted by equality of the whole list of
# calls, each deferral by equality of its reason and whole detail. The listings are the shapes of the maintenance look's fixtures,
# written in `testing_macos`.
#
# Deviations from the Rust: the Rust's stage tests count the reads of the free-space port and drive the hook end to end; here the
# free-space port is `FixedSpace` and the kind's steps are `test_macos_kind`'s. The empty environment of the host's programs is the
# package's `ProcessToolRunner.in_c_locale` (see the README).
#
# Tests:
#   test_the_path_wait_runs_nothing -- an order whose macOS path is `wait` succeeds and runs no program. Catches a stage that
#       downloads what device management installs.
#   test_the_minor_updates_of_the_running_major_are_downloaded_in_listing_order -- every macOS update of the running major, each by
#       `--download <label>`, nothing else and nothing of another title. Catches a download of a Command Line Tools update or of an
#       update of another major.
#   test_a_major_upgrade_is_staged_alone_when_the_order_allows_it -- the newest full installer of a higher major, fetched alone by its
#       version, both listings asked. Catches a minor update downloaded beside the upgrade, or an upgrade the order forbids.
#   test_no_major_upgrade_is_staged_when_the_order_does_not_allow_it -- `macos_major` false: the full installers are not even listed.
#       Catches an upgrade fetched by an order that did not allow it.
#   test_nothing_offered_defers_not_listed -- an empty listing defers `macos_update_not_listed`, with the major allowed or not.
#       Catches a stage that succeeds with nothing to install.
#   test_less_than_twice_the_download_defers_before_anything_is_downloaded -- the free space against twice the listed bytes, at, below
#       and unreadable. Catches a disk filled by a download that did not fit, or an off-by-one at the boundary.
#   test_a_size_the_listing_does_not_give_is_never_guessed -- a size in MiB, not KiB, defers `stage_listing_failed`. Catches a
#       download of unknown size passed as zero.
#   test_a_download_apple_no_longer_offers_defers_not_listed -- `Update not found` on either stream defers `macos_update_not_listed`,
#       whatever the exit code. Catches an install of something Apple withdrew.
#   test_a_download_that_fails_defers_and_names_its_step_and_exit_code -- exit code, signal, spawn failure and timeout. Catches a
#       failed download read as staged.
#   test_a_listing_that_fails_defers_stage_listing_failed -- `sw_vers` and each listing failing or naming no major. Catches a stage
#       that guesses the running version.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.mac_tools import LIST_DEADLINE_SECS, LOOK_DEADLINE_SECS, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.macos_stage import (
    DOWNLOAD_DEADLINE_SECS,
    Stage,
    newest_upgrade,
    stage_at_host,
)
from hostkeeper_daemon_maintenance.look_softwareupdate import FullInstaller
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_macos import (
    LIST_NONE,
    SW_VERS_26_6,
    answer_downloads,
    full_26,
    list_major,
    list_two,
    macos_params,
)
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput

comptime GIB: UInt64 = 1024 * 1024 * 1024


def _mac(list: String, full: String) raises -> KeyedToolRunner:
    var tool = KeyedToolRunner()
    tool.always(SW_VERS, List[String](), success(SW_VERS_26_6))
    tool.always(SOFTWAREUPDATE, args("--list"), success(list))
    tool.always(SOFTWAREUPDATE, args("--list-full-installers"), success(full))
    answer_downloads(tool)
    return tool^


def _run(tool: KeyedToolRunner, free: UInt64, path: Int, major: Bool) raises -> Optional[KindError]:
    var stage = Stage[KeyedToolRunner, FixedSpace](tool.copy(), FixedSpace(free))
    var params = macos_params("run-1", path, major)
    try:
        stage.run(params)
    except e:
        return Optional[KindError](e^)
    return None


def _deferred(reason: String, detail: String) -> Optional[KindError]:
    return Optional[KindError](KindError.deferred(reason, detail))


def _call(program: String, deadline: UInt64, *words: String) -> ToolCall:
    var list = List[String]()
    for word in words:
        list.append(String(word))
    return ToolCall(program, list^, deadline)


def _same(got: Optional[KindError], expected: Optional[KindError]) raises:
    assert_equal(Bool(got), Bool(expected))
    if got:
        assert_equal(got.value(), expected.value())


# Proves an order whose macOS path is `wait` succeeds and runs no program. Catches a stage that downloads what device management
# installs.
def test_the_path_wait_runs_nothing() raises:
    var tool = _mac(list_major(), full_26())
    _same(_run(tool, 0, 2, True), None)
    assert_equal(len(tool.calls()), 0)


# Proves every macOS update of the running major is downloaded by its label in the listing's order, and nothing of another title or
# major. Catches a download of a Command Line Tools update or of an update of another major.
def test_the_minor_updates_of_the_running_major_are_downloaded_in_listing_order() raises:
    var tool = _mac(list_two(), LIST_NONE)
    _same(_run(tool, 100 * GIB, 1, False), None)
    var expected = List[ToolCall]()
    expected.append(_call(SW_VERS, LOOK_DEADLINE_SECS))
    expected.append(_call(SOFTWAREUPDATE, LIST_DEADLINE_SECS, "--list"))
    expected.append(_call(SOFTWAREUPDATE, DOWNLOAD_DEADLINE_SECS, "--download", "macOS Tahoe 26.6.1-25G110"))
    expected.append(_call(SOFTWAREUPDATE, DOWNLOAD_DEADLINE_SECS, "--download", "macOS Tahoe 26.7-25H62"))
    assert_true(tool.calls() == expected)


# Proves the newest full installer of a higher major is the only download when the order allows an upgrade, fetched by its version.
# Catches a minor update downloaded beside the upgrade, or the wrong installer.
def test_a_major_upgrade_is_staged_alone_when_the_order_allows_it() raises:
    var tool = _mac(list_major(), full_26())
    _same(_run(tool, 100 * GIB, 1, True), None)
    var expected = List[ToolCall]()
    expected.append(_call(SW_VERS, LOOK_DEADLINE_SECS))
    expected.append(_call(SOFTWAREUPDATE, LIST_DEADLINE_SECS, "--list"))
    expected.append(_call(SOFTWAREUPDATE, LIST_DEADLINE_SECS, "--list-full-installers"))
    expected.append(
        _call(
            SOFTWAREUPDATE, DOWNLOAD_DEADLINE_SECS, "--fetch-full-installer", "--full-installer-version", "27.1"
        )
    )
    assert_true(tool.calls() == expected)


# Proves an order that does not allow a major upgrade never lists the full installers and downloads the minor update. Catches an
# upgrade fetched by an order that did not allow it.
def test_no_major_upgrade_is_staged_when_the_order_does_not_allow_it() raises:
    var tool = _mac(list_major(), full_26())
    _same(_run(tool, 100 * GIB, 1, False), None)
    assert_equal(len(tool.calls_of(SOFTWAREUPDATE)), 2)
    assert_true(
        tool.calls_of(SOFTWAREUPDATE)[1] == _call(SOFTWAREUPDATE, DOWNLOAD_DEADLINE_SECS, "--download", "macOS Tahoe 26.7-25H62")
    )


# Proves the newest of equal-major installers wins and an installer of the running or an older major or another title is passed
# over. Catches an upgrade to the running major.
def test_the_newest_installer_of_a_higher_major_is_chosen() raises:
    var installers = List[FullInstaller]()
    installers.append(FullInstaller("macOS Tahoe", "26.7", "25H62", Optional[UInt64](1)))
    installers.append(FullInstaller("macOS Next", "27.0", "26A1", Optional[UInt64](1)))
    installers.append(FullInstaller("macOS Next", "28.1", "27B1", Optional[UInt64](1)))
    installers.append(FullInstaller("macOS Next", "28.2", "27C1", Optional[UInt64](1)))
    installers.append(FullInstaller("macOS Next", "28.2", "27C2", Optional[UInt64](1)))
    installers.append(FullInstaller("Other", "30.0", "x", Optional[UInt64](1)))
    installers.append(FullInstaller("macOS Next", "oops", "x", Optional[UInt64](1)))
    var newest = newest_upgrade(26, installers)
    assert_equal(newest.value(), 3)
    assert_true(not newest_upgrade(28, installers))


# Proves an empty listing defers `macos_update_not_listed`, the detail naming the major and, when an upgrade was allowed, that no
# later major was offered. Catches a stage that succeeds with nothing to install.
def test_nothing_offered_defers_not_listed() raises:
    var tool = _mac(LIST_NONE, LIST_NONE)
    _same(
        _run(tool, 100 * GIB, 1, False),
        _deferred("macos_update_not_listed", "softwareupdate offers no update of macOS 26"),
    )
    _same(
        _run(tool, 100 * GIB, 1, True),
        _deferred(
            "macos_update_not_listed",
            "softwareupdate offers no update of macOS 26 and no full installer of a later major version",
        ),
    )


# Proves the stage defers `free_space_short` when the volume has less than twice the bytes listed, passes at exactly twice, and
# defers `free_space_unreadable` when it cannot read it; nothing is downloaded in either deferral. Catches a disk filled by a
# download that did not fit, or an off-by-one at the boundary.
def test_less_than_twice_the_download_defers_before_anything_is_downloaded() raises:
    var bytes: UInt64 = 4718592 * 1024
    var tool = _mac(list_major(), full_26())
    _same(
        _run(tool, 2 * bytes - 1, 1, False),
        _deferred(
            "free_space_short",
            "/System/Volumes/Data has " + String(2 * bytes - 1) + " bytes free, less than twice the " + String(bytes) + " bytes to download",
        ),
    )
    for call in tool.calls():
        assert_true(len(call.args) == 0 or call.args[0] != "--download")
    _same(_run(tool, 2 * bytes, 1, False), None)
    var unreadable = Stage[KeyedToolRunner, FixedSpace](
        tool.copy(), FixedSpace(0, Optional[String]("statvfs of /System/Volumes/Data failed: no"))
    )
    var seen = Optional[KindError]()
    var params = macos_params("run-1", 1, False)
    try:
        unreadable.run(params)
    except e:
        seen = Optional[KindError](e^)
    _same(seen, _deferred("free_space_unreadable", "statvfs of /System/Volumes/Data failed: no"))


# Proves an update whose size the listing gives in MiB, not KiB, defers `stage_listing_failed` naming the label, for both a minor
# update and a full installer. Catches a download of unknown size taken as zero bytes.
def test_a_size_the_listing_does_not_give_is_never_guessed() raises:
    var minor = String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following new or updated software:\n",
        "* Label: macOS Tahoe 26.7-25H62\n",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 4608MiB, Recommended: YES, Action: restart, \n",
    )
    _same(
        _run(_mac(minor, LIST_NONE), 100 * GIB, 1, False),
        _deferred(
            "stage_listing_failed", "softwareupdate --list gave no size in KiB for macOS Tahoe 26.7-25H62"
        ),
    )
    var installer = String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following full installers:\n",
        "* Title: macOS 27.1, Version: 27.1, Size: 15GiB, Build: 26B70, Deferred: NO\n",
    )
    _same(
        _run(_mac(LIST_NONE, installer), 100 * GIB, 1, True),
        _deferred(
            "stage_listing_failed", "softwareupdate --list-full-installers gave no size in KiB for macOS 27.1"
        ),
    )


# Proves `Update not found` on either stream defers `macos_update_not_listed` whatever the exit code. Catches an install of
# something Apple withdrew.
def test_a_download_apple_no_longer_offers_defers_not_listed() raises:
    var detail = String(
        'softwareupdate --download macOS Tahoe 26.7-25H62 answered "Update not found": Apple no longer offers it'
    )
    for on_stdout in [True, False]:
        for code in [0, 1]:
            var tool = _mac(list_major(), full_26())
            var answer = ToolOutput.exit(code, "Update not found\n")
            if on_stdout:
                answer = exited(code, "Update not found\n", "")
            tool.always(SOFTWAREUPDATE, args("--download", "macOS Tahoe 26.7-25H62"), answer^)
            _same(_run(tool, 100 * GIB, 1, False), _deferred("macos_update_not_listed", detail))


# Proves a download that exits non-zero, is ended by a signal, does not start or does not finish defers `stage_download_failed`
# naming the step and the exit code and the first line of the standard error. Catches a failed download read as staged.
def test_a_download_that_fails_defers_and_names_its_step_and_exit_code() raises:
    var step = "softwareupdate --download macOS Tahoe 26.7-25H62"
    var download = args("--download", "macOS Tahoe 26.7-25H62")
    var tool = _mac(list_major(), full_26())
    tool.always(SOFTWAREUPDATE, download, exited(2, "", "no space left\nsecond line\n"))
    _same(_run(tool, 100 * GIB, 1, False), _deferred("stage_download_failed", step + " failed with exit code 2: no space left"))
    tool.always(SOFTWAREUPDATE, download, ToolOutput.signaled())
    _same(_run(tool, 100 * GIB, 1, False), _deferred("stage_download_failed", step + " was ended by a signal"))
    tool.always_failure(SOFTWAREUPDATE, download, ToolFailure.spawn("denied"))
    _same(_run(tool, 100 * GIB, 1, False), _deferred("stage_download_failed", step + " could not be run: denied"))
    tool.always_failure(SOFTWAREUPDATE, download, ToolFailure.timed_out())
    _same(_run(tool, 100 * GIB, 1, False), _deferred("stage_download_failed", step + " did not finish within its deadline"))


# Proves `sw_vers` failing or naming no major, and each listing failing, defers `stage_listing_failed` with the step named, and
# nothing is downloaded. Catches a stage that guesses the running version.
def test_a_listing_that_fails_defers_stage_listing_failed() raises:
    var tool = _mac(list_major(), full_26())
    tool.always(SW_VERS, List[String](), success("ProductVersion:\tx.y\nBuildVersion:\t1\n"))
    _same(
        _run(tool, 100 * GIB, 1, False),
        _deferred("stage_listing_failed", 'sw_vers named the version "x.y", which has no major number'),
    )
    tool.always(SW_VERS, List[String](), exited(1, "", "boom\n"))
    _same(_run(tool, 100 * GIB, 1, False), _deferred("stage_listing_failed", "sw_vers failed with exit code 1: boom"))
    tool.always(SW_VERS, List[String](), success(SW_VERS_26_6))
    tool.always(SOFTWAREUPDATE, args("--list"), exited(1, "", "offline\n"))
    _same(
        _run(tool, 100 * GIB, 1, False),
        _deferred("stage_listing_failed", "softwareupdate --list failed with exit code 1: offline"),
    )
    tool.always(SOFTWAREUPDATE, args("--list"), success(list_major()))
    tool.always_failure(SOFTWAREUPDATE, args("--list-full-installers"), ToolFailure.timed_out())
    _same(
        _run(tool, 100 * GIB, 1, True),
        _deferred(
            "stage_listing_failed", "softwareupdate --list-full-installers did not finish within its deadline"
        ),
    )
    for call in tool.calls():
        assert_true(len(call.args) == 0 or call.args[0] != "--download")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
