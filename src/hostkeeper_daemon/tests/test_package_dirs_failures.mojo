# =============================================================================
# test_package_dirs_failures.mojo -- the start's setting of package directory modes where it fails or reads a name: two directories
# that cannot be looked into in one alert, a service with no `current`, a mode of 0 and a path with no slash.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/tests/package_dirs.rs and src/package_dirs_tests.rs hold the alert of one failing directory, the
# failure of a listing and of a look; the Rust `{mode:04o}` of the log line and `Path::file_name` have no test of their own. These
# tests are written for the Mojo port (the coverage gate of the package), which writes the octal text and takes the last component
# by hand.
#
# Not ported: none (nothing here is a port of a Rust test). Not tested: a mode the kernel refuses to set; no directory a test
# owns refuses it, and a host directory that does is not one a unit test touches.
#
# Deviations from the Rust:
#   * The two directories that cannot be looked into are two version directories of mode 0600 (listed, not searched), as in the
#     test of test_package_dirs.mojo, and are made searchable again before the test ends so that its scratch directory goes.
# =============================================================================

from hostkeeper_install.version import SERVICE_MODE
from hostkeeper_steps._sys import chmod, join, lstat, mkdir_p, symlink, write_private
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.package_dirs import DirSet, _file_name, _octal4, is_current, set_dirs, set_package_dirs
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon_health.testing_scratch import Scratch


# Writes the file `path` with `text`, mode `mode`; its directory is made.
def _put(path: String, text: String, mode: Int) raises:
    mkdir_p(parent_path(path))
    write_private(path, text.as_bytes())
    chmod(path, mode)


# Proves the octal text of a mode has at least four digits, zero-padded, and a mode of 0 is `0000`; and the last component of a path
# is the text after its last slash, or the whole path when it has none. Catches a mode of 0 written as an empty text, and a name cut
# at the wrong place.
def test_a_mode_of_zero_has_four_digits_and_a_name_with_no_slash_is_whole() raises:
    assert_equal(_octal4(0), "0000")
    assert_equal(_octal4(0o711), "0711")
    assert_equal(_octal4(0o4755), "4755")
    assert_equal(_file_name("web"), "web")
    assert_equal(_file_name("/a/b/web"), "web")
    assert_equal(_file_name("/web"), "web")


# Proves a regular file whose owner has no bit set is closed to mode 0 and the setting says so: the file beside the services is in
# the set with mode 0. Catches a mode of 0 taken for "nothing to set".
def test_a_file_closed_to_mode_zero_is_a_set_of_mode_zero() raises:
    var scratch = Scratch.new("package_dirs_zero")
    var packages = scratch.join("packages")
    var seal = join(packages, "1.0.0.seal")
    _put(seal, "{}", 0o070)
    var done = set_dirs(packages, List[String]())
    assert_equal(len(done.failed), 0)
    var found = False
    for i in range(len(done.set)):
        if done.set[i].path == seal:
            found = True
            assert_equal(done.set[i].mode, 0)
    assert_true(found, "the file is in the set")
    assert_equal(lstat(seal).value().mode & 0o7777, 0)
    chmod(seal, 0o600)
    _ = scratch^


# Proves `current` of a service names the version directory only when it is a link to its name: a link to it is `current`, a link to
# another is not, and a service with no `current` link (the link cannot be read) has none. Catches an unreadable link taken for the
# version, or a link to another version taken for it.
def test_a_service_with_no_current_link_has_no_current_version() raises:
    var scratch = Scratch.new("package_dirs_current")
    var service = scratch.join("web")
    mkdir_p(join(service, "1.0.0"))
    mkdir_p(join(service, "2.0.0"))
    assert_false(is_current(service, join(service, "1.0.0")), "no link")
    symlink("1.0.0", join(service, "current"))
    assert_true(is_current(service, join(service, "1.0.0")))
    assert_false(is_current(service, join(service, "2.0.0")))
    _ = scratch^


# Proves two version directories that cannot be looked into are one alert that names both, in name order, each with the system's
# reason, joined by `; `, and the setting goes on (the service directory is set). Catches a failure after the first dropped, or the
# failures run together with no separator.
def test_two_directories_that_cannot_be_looked_into_are_one_alert_naming_both() raises:
    var rig = PlainRig.new("modes-two-alerts", NoHook())
    var first = join(rig.packages_dir, "db/1.0.0")
    var second = join(rig.packages_dir, "db/2.0.0")
    _put(join(first, "target.json"), "{}", 0o400)
    _put(join(second, "target.json"), "{}", 0o400)
    chmod(first, 0o600)
    chmod(second, 0o600)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()

    var done = set_package_dirs(daemon.ctx)

    chmod(first, 0o700)
    chmod(second, 0o700)
    var denied = "Permission denied (os error 13)"
    var said = lines(log)
    assert_true(len(said) >= 1, "the alert is said")
    assert_equal(
        said[len(said) - 1],
        alert_line(
            String(ALERT_START),
            "a package directory was not given the mode of the store's layout: "
            + first
            + ": "
            + denied
            + "; "
            + second
            + ": "
            + denied,
        ),
    )
    assert_equal(lstat(join(rig.packages_dir, "db")).value().mode & 0o7777, SERVICE_MODE)
    assert_equal(len(done.opened), 0)
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
