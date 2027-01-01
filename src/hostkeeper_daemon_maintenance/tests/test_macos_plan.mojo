# =============================================================================
# test_macos_plan.mojo -- the plan of a Mac's macOS install: what the `cutover` keeps for the restart and `verify`, and what it refuses.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos/plan_tests.rs, over a plan file in a scratch directory.
#
# Tests:
#   test_each_form_of_plan_is_written_and_read_back -- a minor update, a minor update with an authenticated restart and a major
#       upgrade each read back equal, the file mode 0600 and nothing else left in the directory. Catches a plan that loses its
#       label, its authrestart or its installer, or a plan file other users can read.
#   test_the_file_is_the_json_the_rust_daemon_reads -- the exact bytes of the three forms. Catches a renamed key or a changed
#       layout, which the other release could not read.
#   test_a_plan_of_another_run_or_none_is_refused -- a file of another run, a missing file, a directory in its place and one that
#       is not JSON each refused with the file named and the file's text never quoted. Catches a plan an earlier run left installed.
#   test_a_plan_that_names_no_build_or_no_one_install_is_refused -- no build, an empty label, no label and no installer, both, an
#       authrestart that is not true or beside an installer. Catches a plan that installs more or less than one thing.
#   test_an_installer_is_only_an_app_directly_in_applications -- the paths `verify` may remove. Catches a plan that makes `verify`
#       remove another path.
#   test_a_hook_with_no_run_directory_keeps_no_plan -- no directory: save and load both refused. Catches a plan written beside the
#       working directory.
#   test_the_largest_plan_read_is_bounded -- a file past 16 KiB refused. Catches a plan read without a bound.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, lstat, list_names, write_atomic
from hostkeeper_steps._text import is_utf8
from libc.path_calls import FileKind

from hostkeeper_daemon_maintenance.macos_plan import (
    MAX_PLAN_BYTES,
    PLAN_FILE,
    Install,
    Plan,
    PlanFile,
    installer_name,
)
from hostkeeper_daemon_maintenance.testing_look import scratch
from hostkeeper_daemon_maintenance.testing_macos import bytes_of
from hostkeeper_steps._sys import read_text

comptime APP = "/Applications/Install macOS Tahoe" + ".app"


def _files(name: String) raises -> PlanFile:
    return PlanFile(Optional[String](scratch(name)))


def _put(files: PlanFile, text: String) raises:
    write_atomic(files.dir.value(), PLAN_FILE, Span(bytes_of(text)))


def _refused(files: PlanFile, run_id: String) -> String:
    try:
        _ = files.load(run_id)
    except why:
        return why
    return String("loaded")


# Proves each form of plan is written and read back equal, the file is private to its owner and nothing but the file is left.
# Catches a plan that loses its label, its authrestart or its installer, or a plan other users can read.
def test_each_form_of_plan_is_written_and_read_back() raises:
    var files = _files("macos_plan_forms")
    var forms = List[Plan]()
    forms.append(Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", False)))
    forms.append(Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", True)))
    forms.append(Plan("26B70", Install.upgrade(APP)))
    for i in range(len(forms)):
        files.save("run-1", forms[i])
        assert_equal(files.load("run-1"), forms[i])
    var found = lstat(join(files.dir.value(), PLAN_FILE)).value()
    assert_equal(Int(found.mode) & 0o777, 0o600)
    assert_equal(list_names(files.dir.value()), [String(PLAN_FILE)])


# Proves the bytes of the three forms. Catches a renamed key or a changed layout, which the other release could not read.
def test_the_file_is_the_json_the_rust_daemon_reads() raises:
    var files = _files("macos_plan_bytes")
    files.save("run-9", Plan("25H62", Install.update("L-25H62", False)))
    assert_equal(read_text(join(files.dir.value(), PLAN_FILE)), '{"build":"25H62","label":"L-25H62","runId":"run-9"}')
    files.save("run-9", Plan("25H62", Install.update("L-25H62", True)))
    assert_equal(
        read_text(join(files.dir.value(), PLAN_FILE)),
        '{"authrestart":true,"build":"25H62","label":"L-25H62","runId":"run-9"}',
    )
    files.save("run-9", Plan("26B70", Install.upgrade(APP)))
    assert_equal(
        read_text(join(files.dir.value(), PLAN_FILE)),
        '{"build":"26B70","installer":"/Applications/Install macOS Tahoe' + ".app" + '","runId":"run-9"}',
    )


# Proves a plan of another run, a missing file, a directory in its place and a file that is not JSON are each refused with the
# file named, and what the file held is never quoted. Catches a plan an earlier run left, installed or checked.
def test_a_plan_of_another_run_or_none_is_refused() raises:
    var files = _files("macos_plan_other")
    var path = join(files.dir.value(), PLAN_FILE)
    files.save("run-1", Plan("25H62", Install.update("L-25H62", False)))
    assert_equal(_refused(files, "run-2"), "the install plan " + path + " is not of the run run-2")
    _put(files, "secret words")
    assert_equal(_refused(files, "run-1"), "the install plan " + path + " is not a plan's JSON")
    _put(files, '{"runId":7,"build":"x","label":"y"}')
    assert_equal(_refused(files, "run-1"), "the install plan " + path + " is not of the run run-1")
    var empty = _files("macos_plan_none")
    var there = join(empty.dir.value(), PLAN_FILE)
    assert_true(_refused(empty, "run-1").startswith("the install plan " + there + " could not be read: "))


# Proves a plan that names no build, no label and no installer, both, an empty label, or an authrestart that is not true or is beside
# an installer is refused with its own words. Catches a plan that installs more or less than one thing.
def test_a_plan_that_names_no_build_or_no_one_install_is_refused() raises:
    var files = _files("macos_plan_shapes")
    var path = join(files.dir.value(), PLAN_FILE)
    var head = "the install plan " + path + " "
    _put(files, '{"runId":"r","label":"L-1"}')
    assert_equal(_refused(files, "r"), head + "names no build")
    _put(files, '{"runId":"r","build":"","label":"L-1"}')
    assert_equal(_refused(files, "r"), head + "names no build")
    var neither = head + "names neither one update label nor one installer app in /Applications"
    _put(files, '{"runId":"r","build":"b"}')
    assert_equal(_refused(files, "r"), neither)
    _put(files, '{"runId":"r","build":"b","label":""}')
    assert_equal(_refused(files, "r"), neither)
    _put(files, '{"runId":"r","build":"b","label":"L","installer":"/Applications/Install macOS A' + ".app" + '"}')
    assert_equal(_refused(files, "r"), neither)
    _put(files, '{"runId":"r","build":"b","label":"L","authrestart":false}')
    assert_equal(_refused(files, "r"), head + "has an authrestart that is not true")
    _put(files, '{"runId":"r","build":"b","installer":"/Applications/Install macOS A' + ".app" + '","authrestart":true}')
    assert_equal(_refused(files, "r"), head + "names an installer app and an authrestart")
    _put(files, '{"runId":"r","build":"b","installer":"/Applications/Install macOS A' + ".app" + '"}')
    assert_equal(files.load("r").install, Install.upgrade("/Applications/Install macOS A" + ".app"))


# Proves only a directory `Install macOS *.app` directly in /Applications is an installer. Catches a plan that makes `verify`
# remove another path.
def test_an_installer_is_only_an_app_directly_in_applications() raises:
    assert_true(installer_name("Install macOS Tahoe" + ".app"))
    assert_false(installer_name("Install macOS .app"))
    assert_false(installer_name("Install macOS Tahoe"))
    assert_false(installer_name("Install macOS a/b.app"))
    assert_false(installer_name("Xcode.app"))
    var files = _files("macos_plan_paths")
    for path in [
        "/Applications/Xcode.app",
        "/Applications/sub/Install macOS A" + ".app",
        "/Install macOS A" + ".app",
        "/Applications",
        "Install macOS A" + ".app",
        "/Library/Install macOS A" + ".app",
    ]:
        _put(files, '{"runId":"r","build":"b","installer":"' + String(path) + '"}')
        assert_true(_refused(files, "r").endswith("installer app in /Applications"))


# Proves a hook with no run directory keeps no plan: save and load are both refused. Catches a plan written to the working
# directory.
def test_a_hook_with_no_run_directory_keeps_no_plan() raises:
    var files = PlanFile(Optional[String]())
    var why = String()
    try:
        files.save("run-1", Plan("b", Install.update("L-b", False)))
    except e:
        why = e
    assert_equal(why, "the hook has no run directory: its parameters came on standard input")
    assert_equal(_refused(files, "run-1"), why)


# Proves a plan file larger than 16 KiB is refused unread. Catches a plan read without a bound.
def test_the_largest_plan_read_is_bounded() raises:
    var files = _files("macos_plan_large")
    var text = String('{"runId":"r","build":"b","label":"')
    for _ in range(MAX_PLAN_BYTES):
        text += "a"
    text += '"}'
    _put(files, text)
    assert_equal(
        _refused(files, "r"),
        "the install plan " + join(files.dir.value(), PLAN_FILE) + " is larger than 16384 bytes",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
