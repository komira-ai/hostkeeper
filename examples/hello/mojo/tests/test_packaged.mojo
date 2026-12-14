# =============================================================================
# hello tests: the test build `hello-e2e` (port of what
# crates/hostkeeper-privileged/tests/bin/hello_e2e.rs does).
# =============================================================================
#
# Where the file `version` is for an executable, what is read from it (its
# text without the space around it), the refusals of a file that is missing
# or empty and of an executable that leads nowhere, the version found through
# a link to the executable, and the command lines `run_packaged` answers
# without serving.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import swap_link

from hello.packaged import packaged_version, read_version, run_packaged, version_file_of


def _dir(name: String) raises -> String:
    var dir = test_tmpdir() + "/packaged-" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _raised(file: String) -> String:
    try:
        _ = read_version(file)
    except e:
        return String(e)
    return "<no error>"


def _raised_exe(link: String) -> String:
    try:
        _ = packaged_version(link)
    except e:
        return String(e)
    return "<no error>"


def test_the_version_file_is_beside_the_executable() raises:
    assert_equal(version_file_of("/usr/lib/hello/hello"), "/usr/lib/hello/version")
    assert_equal(version_file_of("/a/b/c/hello-e2e"), "/a/b/c/version")
    assert_equal(version_file_of("/hello"), "/version")


def test_the_version_is_the_file_without_the_space_around_it() raises:
    var dir = _dir("read")
    _write(dir + "/plain", "1.0.0\n")
    _write(dir + "/spaced", "  1.2.0-fail-ready \n\n")
    _write(dir + "/bare", "1.1.0")
    assert_equal(read_version(dir + "/plain"), "1.0.0")
    assert_equal(read_version(dir + "/spaced"), "1.2.0-fail-ready")
    assert_equal(read_version(dir + "/bare"), "1.1.0")


def test_an_empty_or_blank_file_is_refused_by_name() raises:
    var dir = _dir("empty")
    _write(dir + "/empty", "")
    _write(dir + "/blank", " \n\t\n")
    assert_equal(_raised(dir + "/empty"), dir + "/empty is empty")
    assert_equal(_raised(dir + "/blank"), dir + "/blank is empty")


def test_a_missing_file_is_refused_by_name() raises:
    var dir = _dir("missing")
    var said = _raised(dir + "/version")
    assert_true(
        said.startswith("cannot read " + dir + "/version: "), said
    )


def test_the_version_is_found_through_a_link_to_the_executable() raises:
    var dir = _dir("link")
    makedirs(dir + "/usr/lib/hello", exist_ok=True)
    makedirs(dir + "/bin", exist_ok=True)
    _write(dir + "/usr/lib/hello/hello", "a program")
    _write(dir + "/usr/lib/hello/version", "1.1.0\n")
    # The link's own directory has a version of its own, which is not read.
    _write(dir + "/bin/version", "9.9.9\n")
    swap_link(dir + "/bin/hello", dir + "/usr/lib/hello/hello")
    assert_equal(packaged_version(dir + "/bin/hello"), "1.1.0")
    assert_equal(packaged_version(dir + "/usr/lib/hello/hello"), "1.1.0")


def test_an_executable_that_leads_nowhere_is_refused() raises:
    var dir = _dir("nowhere")
    assert_equal(
        _raised_exe(dir + "/hello"),
        "cannot find the executable: " + dir + "/hello leads nowhere",
    )
    swap_link(dir + "/dangling", dir + "/gone")
    assert_equal(
        _raised_exe(dir + "/dangling"),
        "cannot find the executable: " + dir + "/dangling leads nowhere",
    )


def test_serving_without_a_version_file_exits_1() raises:
    var dir = _dir("unpackaged")
    _write(dir + "/hello", "a program")
    assert_equal(run_packaged(["--port", "9310"], dir + "/hello"), 1)


def test_the_command_lines_that_serve_nothing_are_hellos() raises:
    var dir = _dir("cli")
    _write(dir + "/hello", "a program")
    assert_equal(run_packaged(["--version"], dir + "/hello"), 0)
    assert_equal(run_packaged(["--port", "0"], dir + "/hello"), 2)
    assert_equal(run_packaged(["--no-such-flag"], dir + "/hello"), 2)


def test_the_hook_is_hellos_and_needs_no_version_file() raises:
    # No file `version` is beside it: the hook runs, and refuses a line
    # without a step and one whose step it does not know (exit 2), as
    # hello's does.
    var dir = _dir("hook")
    _write(dir + "/hello", "a program")
    assert_equal(run_packaged(["update-hook"], dir + "/hello"), 2)
    assert_equal(run_packaged(["update-hook", "drain"], dir + "/hello"), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
