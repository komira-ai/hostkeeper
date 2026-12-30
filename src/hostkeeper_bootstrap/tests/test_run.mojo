# =============================================================================
# test_run.mojo -- the steps of a run: what is checked before anything is written or run, what is written only when absent, the no-op on a
# Mac that has hostkeeper, and the bounded wait.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-bootstrap/tests/bootstrap/run.rs (the refusals and the failures are in
# test_run_failures.mojo). The pause of a run is `Pauses`, which returns at once and remembers its lengths: no test waits.
# Deviations: the Rust test of a staging path that is not UTF-8 is not ported (a path is a `String` here, always UTF-8).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.files import Written
from hostkeeper_bootstrap.run import Outcome, Paths, RunError, ThreadPause, installed_marker, is_set_up
from hostkeeper_bootstrap.testing import (
    BASE,
    CA,
    PKG_BYTES,
    PKG_URL,
    VERSION,
    World,
    exists,
    leaf_hex,
    mode_of,
    paths_in,
    read,
    write_mode,
)
from hostkeeper_bootstrap.run import Pause
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_install.tools import Tool
from hostkeeper_steps._sys import join, unlink
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_run_" + name)


def _no_wait() -> String:
    return "[bounds]\nwait_secs = 0\n"


def _ran_is(world: World, want: List[Tool]) -> Bool:
    var ran = world.tools.ran()
    if len(ran) != len(want):
        return False
    for i in range(len(ran)):
        if ran[i] != want[i]:
            return False
    return True


def _tools(a: Tool, b: Tool) -> List[Tool]:
    var out = List[Tool]()
    out.append(a)
    out.append(b)
    return out^


# Proves a good pkg is fetched, checked by `pkgutil`, configured and installed, in that order: `pkgutil` is asked about the downloaded bytes,
# the argument lists are exactly `--check-signature <staged>` and `-pkg <staged> -target /`, the config files are written with their modes,
# the staging directory is 0700 and the staged pkg is gone after. Catches a check of other bytes than the ones installed, or a step out of order.
def test_a_good_pkg_is_checked_then_configured_then_installed() raises:
    var dir = _dir("good")
    var paths = paths_in(dir, "")
    var world = World()
    var outcome = world.run(paths)
    assert_true(outcome.kind == Outcome.INSTALLED)
    assert_equal(outcome.version, VERSION)
    assert_true(outcome.daemon_config == Written.MADE)
    assert_true(outcome.signers_file == Written.MADE)
    assert_false(Bool(outcome.update_account))
    assert_true(_ran_is(world, _tools(Tool.PKGUTIL, Tool.INSTALLER)))
    var seen = world.tools.seen_pkg()
    assert_equal(len(seen), 1)
    assert_equal(seen[0], PKG_BYTES)
    var staged = join(paths.staging_dir, "hostkeeper.pkg")
    var calls = world.tools.calls()
    assert_equal(len(calls[0].args), 2)
    assert_equal(calls[0].args[0], "--check-signature")
    assert_equal(calls[0].args[1], staged)
    assert_equal(len(calls[1].args), 4)
    assert_equal(calls[1].args[0], "-pkg")
    assert_equal(calls[1].args[1], staged)
    assert_equal(calls[1].args[2], "-target")
    assert_equal(calls[1].args[3], "/")
    assert_false(exists(staged))
    assert_equal(mode_of(paths.staging_dir), 0o700)
    assert_equal(len(world.pauses.secs()), 0)
    var daemon = read(join(paths.config_dir, "hostkeeper.toml"))
    var config = DaemonConfig.parse(daemon)
    assert_equal(config.coordinator.as_str(), "https://coordinator.example")
    assert_equal(config.ca_sha256.as_str(), CA)
    assert_equal(mode_of(join(paths.config_dir, "hostkeeper.toml")), 0o600)
    assert_equal(
        read(join(paths.config_dir, "macos-pkg.toml")),
        "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\nsigners = [\"" + leaf_hex() + "\"]\n",
    )
    assert_equal(mode_of(join(paths.config_dir, "macos-pkg.toml")), 0o644)
    assert_equal(
        String(outcome),
        "installed hostkeeper 1.2.3 (hostkeeper.toml Made, macos-pkg.toml Made, no update account)",
    )


# Proves the settings' tool timeouts are the deadlines the two tools run under: `pkgutil` the tool timeout and `installer` the installer
# timeout. Catches a deadline of one tool taken for the other's.
def test_the_tools_run_under_the_deadlines_of_the_settings() raises:
    var paths = paths_in(_dir("deadlines"), "[bounds]\ntool_timeout_secs = 11\ninstaller_timeout_secs = 22\n")
    var world = World()
    _ = world.run(paths)
    var calls = world.tools.calls()
    assert_equal(calls[0].deadline_secs, UInt64(11))
    assert_equal(calls[1].deadline_secs, UInt64(22))


# Proves signers named in the settings are written instead of the checked pkg's leaf, as the one array the file holds. Catches the leaf being
# written over a signer the farm named.
def test_configured_signers_replace_the_checked_leaf() raises:
    var dir = _dir("signers")
    var named = String()
    for _ in range(32):
        named += "ab"
    var other = String()
    for _ in range(32):
        other += "CD"
    var paths = paths_in(dir, 'macos_pkg_signers = ["' + named + '", "' + other + '"]\n')
    _ = World().run(paths)
    assert_equal(
        read(join(paths.config_dir, "macos-pkg.toml")),
        "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\nsigners = [\"" + named + '", "' + other + '"]\n',
    )


# Proves config files that are there are kept byte for byte, and the install still runs. Catches a reinstall changing a Mac's trust root.
def test_existing_configs_are_kept_and_the_install_still_runs() raises:
    var dir = _dir("kept")
    var paths = paths_in(dir, "")
    write_mode(join(paths.config_dir, "hostkeeper.toml"), "# the operator's\n", 0o600)
    write_mode(join(paths.config_dir, "macos-pkg.toml"), "# the operator's signers\n", 0o644)
    var world = World()
    var outcome = world.run(paths)
    assert_true(outcome.daemon_config == Written.KEPT)
    assert_true(outcome.signers_file == Written.KEPT)
    assert_equal(read(join(paths.config_dir, "hostkeeper.toml")), "# the operator's\n")
    assert_equal(read(join(paths.config_dir, "macos-pkg.toml")), "# the operator's signers\n")
    assert_true(_ran_is(world, _tools(Tool.PKGUTIL, Tool.INSTALLER)))
    assert_equal(
        String(outcome),
        "installed hostkeeper 1.2.3 (hostkeeper.toml Kept, macos-pkg.toml Kept, no update account)",
    )


# Proves a Mac that has hostkeeper's binary and the marker of a finished install, or a host certificate, whose daemon job launchd has loaded is
# a no-op: no request, no tool but the one `launchctl print` of the job, no file written, not even the staging directory. Catches a reinstall
# of a Mac that is set up.
def test_a_mac_that_has_hostkeeper_is_left_alone() raises:
    for which in range(2):
        var dir = _dir("noop_" + String(which))
        var paths = paths_in(dir, "")
        if which == 0:
            write_mode(paths.binary, "x", 0o755)
            write_mode(join(paths.staging_dir, "installed"), "", 0o600)
        else:
            write_mode(paths.pki_current, "x", 0o755)
        var world = World()
        var outcome = world.run(paths)
        assert_true(outcome.kind == Outcome.ALREADY_SET_UP)
        assert_equal(len(world.repo.asked()), 0)
        var calls = world.tools.launchctl_calls()
        assert_equal(len(calls), 1)
        assert_equal(len(calls[0]), 2)
        assert_equal(calls[0][0], "print")
        assert_equal(calls[0][1], "system/dev.hostkeeper.hostkeeper")
        assert_equal(len(world.tools.ran()), 1)
        assert_false(exists(paths.config_dir))
        assert_false(exists(join(paths.staging_dir, "hostkeeper.pkg")))
        assert_true(is_set_up(paths))
        assert_equal(String(outcome), "hostkeeper is installed; nothing to do")
    assert_false(is_set_up(paths_in(_dir("not_set_up"), "")))
    # A path that cannot be looked at (under a file) is not there.
    var blocked = paths_in(_dir("blocked"), "")
    write_mode(join(blocked.staging_dir, "a-file"), "x", 0o600)
    blocked.pki_current = join(blocked.staging_dir, "a-file/current")
    blocked.binary = join(blocked.staging_dir, "a-file/hostkeeper")
    assert_false(is_set_up(blocked))


# Proves the binary alone is an install that may have failed after the pkg laid its payload down (its postinstall did not load the job): the Mac
# is installed again, and the marker is made when `installer` exits 0. Catches a half install being taken for a finished one.
def test_a_binary_without_a_finished_install_is_installed_again() raises:
    var paths = paths_in(_dir("half"), "")
    write_mode(paths.binary, "x", 0o755)
    assert_false(is_set_up(paths))
    var world = World()
    _ = world.run(paths)
    assert_true(_ran_is(world, _tools(Tool.PKGUTIL, Tool.INSTALLER)))
    assert_true(is_set_up(paths))
    assert_equal(installed_marker(paths), join(paths.staging_dir, "installed"))


# Proves the wait is bounded by the sum of the pauses: it pauses the configured time between attempts, the pauses add up to no more than
# `wait_secs`, each pause is told, and the run gives up with the last error. Catches a retry loop with no end.
def test_the_wait_is_bounded_by_the_sum_of_the_pauses() raises:
    var paths = paths_in(_dir("bounded"), "[bounds]\nwait_secs = 100\nretry_secs = 30\n")
    var world = World()
    world.repo.set_down(True)
    var gave_up = world.gave_up(paths)
    var pauses = world.pauses.secs()
    assert_equal(len(pauses), 3)
    for pause in pauses:
        assert_equal(pause, UInt64(30))
    assert_equal(gave_up.attempts, 4)
    assert_true(
        String(gave_up).startswith("gave up after 4 attempt(s); the last failed: GET ")
    )
    var again = 0
    for line in world.log.lines():
        if line == "trying again in 30 seconds":
            again += 1
    assert_equal(again, 3)
    assert_false(exists(paths.config_dir))
    assert_false(exists(join(paths.staging_dir, "hostkeeper.pkg")))


# Proves a bound of no wait is one attempt and no pause. Catches a pause before the first give-up.
def test_a_zero_wait_is_a_single_attempt() raises:
    var paths = paths_in(_dir("single"), _no_wait())
    var world = World()
    world.repo.set_down(True)
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.attempts, 1)
    assert_equal(len(world.pauses.secs()), 0)


# Proves settings that appear during the wait are used by the next attempt, and the first failed attempt says there were no farm values.
# Catches settings read once, before the wait.
def test_settings_that_arrive_during_the_wait_are_used() raises:
    var paths = paths_in(_dir("arrive"), "")
    var source = paths.sources.fallback.copy()
    var text = read(source)
    unlink(source)
    var world = World()
    world.pauses.arrive(source, text)
    var outcome = world.run(paths)
    assert_true(outcome.kind == Outcome.INSTALLED)
    var pauses = world.pauses.secs()
    assert_equal(len(pauses), 1)
    assert_equal(pauses[0], UInt64(30))
    assert_true(world.log.lines()[0].startswith("attempt 1 failed: no farm values"))


# Proves with no settings at all the run waits by the default bounds: 900 seconds of 30-second pauses, thirty pauses and thirty-one attempts,
# and gives up with the settings' error. Catches a default wait that changed.
def test_without_settings_the_default_bounds_apply() raises:
    var paths = paths_in(_dir("default"), "")
    unlink(paths.sources.fallback)
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(len(world.pauses.secs()), 30)
    assert_equal(gave_up.attempts, 31)
    assert_equal(gave_up.last.kind, RunError.SETTINGS)


# Proves a run that gave up on the network installs on the next start, and a stale staged file from a run that was cut is replaced. Catches a
# half download being installed, or a start that cannot recover.
def test_a_later_start_installs_after_the_network_returns_and_replaces_a_stale_file() raises:
    var paths = paths_in(_dir("recover"), "")
    write_mode(join(paths.staging_dir, "hostkeeper.pkg"), "half a download", 0o600)
    var world = World()
    world.repo.set_down(True)
    var first = world.gave_up(paths)
    assert_equal(first.attempts, 31)
    world.repo.set_down(False)
    assert_true(world.run(paths).kind == Outcome.INSTALLED)
    var seen = world.tools.seen_pkg()
    assert_equal(len(seen), 1)
    assert_equal(seen[0], PKG_BYTES)


# Proves the real pause returns; a pause of no seconds is the one a test can take. Catches a pause that cannot be run.
def test_the_thread_pause_returns() raises:
    ThreadPause().pause(UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
