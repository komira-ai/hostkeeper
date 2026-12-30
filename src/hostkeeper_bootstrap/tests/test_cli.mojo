# =============================================================================
# test_cli.mojo -- the command line: flags, exit statuses and the host's tools.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/cli.rs (the tests that run `execute` over the fakes, under the same names), with
# the flags on komira's `cli_flags`. `execute` takes the arguments after the program's name, and returns the exit status (0, 1 or 2) where
# the Rust returns an `ExitCode`. The tests of the host's own ports and of the program are in test_program.mojo.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.cli import command, execute
from hostkeeper_bootstrap.run import Paths
from hostkeeper_bootstrap.testing import Answer, World, exists, exit_output, paths_in, read, mode_of, write_mode
from hostkeeper_install.tools import Tool, ToolOutput
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_cli_" + name)


def _args(paths: Paths) -> List[String]:
    """The flags that point a run at `paths`."""
    var all = List[String]()
    all.append("--managed-preferences")
    all.append(paths.sources.managed.copy())
    all.append("--fallback-file")
    all.append(paths.sources.fallback.copy())
    all.append("--config-dir")
    all.append(paths.config_dir.copy())
    all.append("--staging-dir")
    all.append(paths.staging_dir.copy())
    all.append("--installed-binary")
    all.append(paths.binary.copy())
    all.append("--update-account-file")
    all.append(paths.update_account.copy())
    all.append("--trusted-uid")
    all.append(String(paths.sources.trusted_uid))
    return all^


def _run(world: World, args: List[String]) -> Int:
    return execute(args, world.repo.copy(), world.tools.copy(), world.pauses.copy(), world.log.copy())


def _not_loaded() -> Answer:
    return Answer.ok(exit_output(113, ""))


# Proves a run with every path given by flag installs the pkg and exits 0. Catches a flag that does not reach the path it names.
def test_flags_point_a_run_at_its_own_paths_and_it_exits_zero() raises:
    var paths = paths_in(_dir("ok"), "")
    var world = World()
    assert_equal(_run(world, _args(paths)), 0)
    assert_true(exists(join(paths.config_dir, "hostkeeper.toml")))
    assert_true(exists(join(paths.staging_dir, "installed")))


# Proves `--update-account-file` names where the update-account file is written, byte for byte, with mode 0600, and the run exits 0. Catches
# the flag being ignored.
def test_the_update_account_file_flag_names_where_the_file_is_written() raises:
    var keys = "update_account_name = \"hkupdate\"\nupdate_account_password = 'pw one'\nadmin_name = \"admin\"\nadmin_password = 'pw two'\n"
    var paths = paths_in(_dir("account"), keys)
    var world = World()
    var args = _args(paths)
    var given = String()
    for i in range(len(args) - 1):
        if args[i] == "--update-account-file":
            given = args[i + 1].copy()
    assert_equal(given, paths.update_account)
    assert_equal(_run(world, args), 0)
    assert_equal(read(paths.update_account), "name=hkupdate\npassword=pw one\n")
    assert_equal(mode_of(paths.update_account), 0o600)


# Proves a run that gives up exits 1, so launchd starts the program again. Catches a failed run that exits 0.
def test_a_run_that_gives_up_exits_one() raises:
    var paths = paths_in(_dir("gave_up"), "[bounds]\nwait_secs = 0\n")
    var world = World()
    world.repo.set_down(True)
    assert_equal(_run(world, _args(paths)), 1)
    var lines = world.log.lines()
    assert_equal(lines[len(lines) - 1].startswith("gave up after 1 attempt(s); the last failed: GET "), True)


# Proves a Mac that has hostkeeper and whose daemon job is loaded (the fake `launchctl` answers the `print` with exit 0) exits 0 with nothing
# fetched and only that `print` run. Catches a reinstall of a Mac that is set up.
def test_an_installed_mac_exits_zero_without_a_request() raises:
    var paths = paths_in(_dir("noop"), "")
    write_mode(paths.binary, "x", 0o755)
    write_mode(join(paths.staging_dir, "installed"), "", 0o600)
    var world = World()
    assert_equal(_run(world, _args(paths)), 0)
    assert_equal(len(world.repo.asked()), 0)
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == Tool.LAUNCHCTL)
    assert_equal(world.log.lines()[0], "hostkeeper is installed; nothing to do")


# Proves a Mac that has hostkeeper and whose job is not loaded exits 0 once the job is enabled and loaded; when `launchctl` cannot load it, the
# run gives up and exits 1 (launchd then starts the program again). Catches a job that is not loaded reported as done.
def test_an_installed_mac_whose_job_is_not_loaded_exits_zero_when_it_is_loaded_and_one_when_it_is_not() raises:
    var paths = paths_in(_dir("job"), "")
    write_mode(paths.binary, "x", 0o755)
    write_mode(join(paths.staging_dir, "installed"), "", 0o600)
    var world = World()
    var one = List[Answer]()
    one.append(_not_loaded())
    world.tools.print_answers(one^)
    assert_equal(_run(world, _args(paths)), 0)
    assert_equal(len(world.tools.launchctl_calls()), 3)
    var failing = paths_in(_dir("job_fails"), "[bounds]\nwait_secs = 0\n")
    write_mode(failing.binary, "x", 0o755)
    write_mode(join(failing.staging_dir, "installed"), "", 0o600)
    var other = World()
    var two = List[Answer]()
    two.append(_not_loaded())
    two.append(_not_loaded())
    other.tools.print_answers(two^)
    other.tools.set_bootstrap(Answer.exits(5, "no"))
    assert_equal(_run(other, _args(failing)), 1)


# Proves a flag the program does not know exits 2 and `--help` exits 0, and neither fetches anything. Catches a wrong exit status of a bad
# command line.
def test_unknown_flags_exit_two_and_help_exits_zero() raises:
    var paths = paths_in(_dir("flags"), "")
    var world = World()
    var bad = _args(paths)
    bad.append("--bogus")
    assert_equal(_run(world, bad), 2)
    var help = List[String]()
    help.append("--help")
    assert_equal(_run(world, help), 0)
    assert_equal(len(world.repo.asked()), 0)
    var ran = world.tools.ran()
    assert_equal(len(ran), 0)


# Proves a trusted user id that is not a number, or does not fit 32 bits, is a command line that is not understood (exit 2), and one that does
# is taken. Catches a user id truncated to 32 bits.
def test_the_trusted_uid_must_fit_32_bits() raises:
    var paths = paths_in(_dir("uid"), "")
    var world = World()
    var wide = _args(paths)
    wide[len(wide) - 1] = "4294967296"
    assert_equal(_run(world, wide), 2)
    var word = _args(paths)
    word[len(word) - 1] = "root"
    assert_equal(_run(world, word), 2)
    assert_equal(len(world.repo.asked()), 0)
    var largest = _args(paths)
    largest[len(largest) - 1] = "4294967295"
    assert_equal(_run(world, largest), 1)


# Proves the help names every flag with the default the Mac has, and the program's own words. Catches a flag whose default drifted, or one
# that went missing from the help.
def test_the_help_names_each_flag_and_its_default() raises:
    var help = command().help()
    assert_true("Installs hostkeeper's signed macOS pkg and exits; the daemon then enrolls." in help)
    assert_true("--managed-preferences <MANAGED_PREFERENCES>" in help)
    assert_true("[default: /Library/Managed Preferences/dev.hostkeeper.config.plist]" in help)
    assert_true("--fallback-file <FALLBACK_FILE>" in help)
    assert_true("[default: /Library/Application Support/hostkeeper/bootstrap.toml]" in help)
    assert_true("--config-dir <CONFIG_DIR>" in help)
    assert_true("[default: /etc/hostkeeper]" in help)
    assert_true("--staging-dir <STAGING_DIR>" in help)
    assert_true("[default: /var/lib/hostkeeper-bootstrap]" in help)
    assert_true("--trusted-uid <TRUSTED_UID>" in help)
    assert_true("[default: 0]" in help)
    assert_true("--installed-binary <INSTALLED_BINARY>" in help)
    assert_true("[default: /usr/local/bin/hostkeeper]" in help)
    assert_true("--update-account-file <UPDATE_ACCOUNT_FILE>" in help)
    assert_true("[default: /Library/Application Support/hostkeeper/update-account]" in help)
    assert_false("--version" in help)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
