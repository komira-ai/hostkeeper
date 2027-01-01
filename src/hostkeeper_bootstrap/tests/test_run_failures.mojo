# =============================================================================
# test_run_failures.mojo -- what a run refuses, and what it leaves behind when an attempt fails.
# =============================================================================
#
# The port of the second half of crates/hostkeeper-bootstrap/tests/bootstrap/run.rs: the pkg that is refused before anything is written, the
# files an attempt made that are removed when it fails, and the staging directory that is not trusted. The Rust test of a staging path that
# is not UTF-8 is not ported (a path is a `String` here, always UTF-8).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.files import FileError
from hostkeeper_bootstrap.run import Paths, RunError, is_set_up
from hostkeeper_bootstrap.testing import (
    PKG_BYTES,
    PKG_URL,
    Answer,
    World,
    bytes_of,
    exists,
    paths_in,
    pkgutil_output,
    read,
    repeat,
    write_mode,
)
from hostkeeper_install.tools import Tool, ToolOutput
from hostkeeper_steps._sys import chmod, join, mkdir_p
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_run_failures_" + name)


def _no_wait() -> String:
    return "[bounds]\nwait_secs = 0\n"


def _nothing_changed(world: World, paths: Paths) raises:
    """Asserts that nothing was configured or installed and that the staged pkg was removed."""
    for tool in world.tools.ran():
        assert_false(tool == Tool.INSTALLER)
    assert_false(exists(paths.config_dir))
    assert_false(exists(join(paths.staging_dir, "hostkeeper.pkg")))


# Proves a pkg whose digest is not the pointer's is refused before `pkgutil` reads it. Catches a pkg that is not the one the pointer names
# reaching the signature check.
def test_a_pkg_with_the_wrong_digest_is_refused_before_anything_reads_it() raises:
    var paths = paths_in(_dir("digest"), _no_wait())
    var world = World()
    world.repo.serve(PKG_URL, repeat("x", PKG_BYTES.byte_length()))
    var gave_up = world.gave_up(paths)
    assert_true("SHA-256" in String(gave_up.last))
    assert_equal(len(world.tools.ran()), 0)
    _nothing_changed(world, paths)


# Proves a pkg whose size is not the pointer's is refused. Catches a short pkg being staged.
def test_a_pkg_with_the_wrong_size_is_refused() raises:
    var paths = paths_in(_dir("size"), _no_wait())
    var world = World()
    var whole = String(PKG_BYTES)
    world.repo.serve(PKG_URL, String(whole[byte=:5]))
    var gave_up = world.gave_up(paths)
    assert_true("5 bytes" in String(gave_up.last))
    assert_equal(len(world.tools.ran()), 0)
    _nothing_changed(world, paths)


# Proves a pkg signed by another Team ID is refused after `pkgutil` and before any config or install, and says so. Catches a pkg of a stranger
# being installed.
def test_a_pkg_signed_by_another_team_id_is_refused() raises:
    var paths = paths_in(_dir("team"), _no_wait())
    var world = World()
    world.tools.set_pkgutil(
        Answer.ok(
            ToolOutput.success(
                pkgutil_output(
                    "signed by a developer certificate issued by Apple for distribution",
                    "Developer ID Installer: Other Co (ABCDE12345)",
                )
            )
        )
    )
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.SIGNER)
    assert_equal(
        String(gave_up.last),
        "the pkg is refused: the pkg is signed by Team ID ABCDE12345, not U7RTX4XD3X",
    )
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == Tool.PKGUTIL)
    _nothing_changed(world, paths)


# Proves the Team ID is a key: a pkg of another team installs when the settings name that team. Catches a Team ID that is fixed in the code.
def test_the_team_id_is_a_setting() raises:
    var paths = paths_in(_dir("team_setting"), 'team_id = "ABCDE12345"\n')
    var world = World()
    world.tools.set_pkgutil(
        Answer.ok(
            ToolOutput.success(
                pkgutil_output(
                    "signed by a developer certificate issued by Apple for distribution",
                    "Developer ID Installer: Other Co (ABCDE12345)",
                )
            )
        )
    )
    _ = world.run(paths)


# Proves a `pkgutil` that fails, or cannot run, refuses the pkg: the failure names its exit, or the tool, and nothing is written or run after
# it. Catches a signature check that is skipped when pkgutil fails.
def test_a_pkgutil_failure_refuses_the_pkg() raises:
    var paths = paths_in(_dir("pkgutil"), _no_wait())
    var world = World()
    world.tools.set_pkgutil(Answer.ok(ToolOutput(Optional[Int](1), List[UInt8](), bytes_of("unsigned"))))
    var gave_up = world.gave_up(paths)
    assert_true("exited Some(1)" in String(gave_up.last))
    _nothing_changed(world, paths)
    world.tools.set_pkgutil(Answer.cannot_start())
    var cannot = world.gave_up(paths)
    assert_equal(cannot.last.kind, RunError.TOOL)
    assert_equal(cannot.last.tool, "pkgutil")
    _nothing_changed(world, paths)


# Proves an `installer` that fails ends the attempt with its last line, the staged pkg is removed, and one that cannot be started is an error
# naming installer. Catches a failed install reported as done, or a staged pkg left behind.
def test_a_failed_installer_is_reported_and_its_pkg_removed() raises:
    var paths = paths_in(_dir("installer"), _no_wait())
    var world = World()
    world.tools.set_installer_code(Optional[Int](1))
    var gave_up = world.gave_up(paths)
    assert_equal(String(gave_up.last), "installer exited Some(1): installer: the install failed")
    assert_equal(gave_up.last.kind, RunError.INSTALLER)
    assert_false(exists(join(paths.staging_dir, "hostkeeper.pkg")))
    world.tools.set_installer_spawn_fails(True)
    var cannot = world.gave_up(paths)
    assert_equal(cannot.last.kind, RunError.TOOL)
    assert_equal(cannot.last.tool, "installer")


# Proves an `installer` killed by a signal (no exit code) is reported as such. Catches a missing code read as success.
def test_an_installer_with_no_exit_code_is_a_failure() raises:
    var paths = paths_in(_dir("signalled"), _no_wait())
    var world = World()
    world.tools.set_installer_code(Optional[Int]())
    var gave_up = world.gave_up(paths)
    assert_equal(String(gave_up.last), "installer exited None: installer: the install failed")
    assert_false(is_set_up(paths))


# Proves a marker that cannot be written is an error of the attempt. Catches an install that is reported done with no marker to say so.
def test_an_unwritable_marker_is_an_error() raises:
    var paths = paths_in(_dir("marker"), _no_wait())
    mkdir_p(join(paths.staging_dir, "installed"))
    var gave_up = World().gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.STAGING)
    assert_true(join(paths.staging_dir, "installed") in String(gave_up.last))


# Proves a staging directory others can write is refused before anything is fetched. Catches a pkg staged where another account can replace
# it.
def test_a_staging_directory_others_can_write_is_refused() raises:
    var paths = paths_in(_dir("staging"), _no_wait())
    mkdir_p(paths.staging_dir)
    chmod(paths.staging_dir, 0o770)
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.STAGING_NOT_TRUSTED)
    assert_equal(len(world.repo.asked()), 0)


# Proves config files an attempt made are removed when `installer` fails, so a corrected setting is not shadowed by a stale file, and a file the
# operator had is left. Catches a stale config of a failed attempt.
def test_a_failed_install_removes_the_configs_it_made() raises:
    var paths = paths_in(_dir("rollback"), _no_wait())
    write_mode(join(paths.config_dir, "macos-pkg.toml"), "# the operator's signers\n", 0o644)
    var world = World()
    world.tools.set_installer_code(Optional[Int](1))
    _ = world.gave_up(paths)
    assert_false(exists(join(paths.config_dir, "hostkeeper.toml")))
    assert_equal(read(join(paths.config_dir, "macos-pkg.toml")), "# the operator's signers\n")
    assert_false(is_set_up(paths))


# Proves a staging directory that cannot be made is an error of the attempt, and nothing is fetched. Catches a download started with no place to
# put it.
def test_staging_problems_are_errors_of_the_attempt() raises:
    var dir = _dir("staging_problems")
    var paths = paths_in(dir, _no_wait())
    write_mode(join(dir, "a-file"), "x", 0o600)
    paths.staging_dir = join(dir, "a-file/staging")
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.STAGING)
    assert_true(paths.staging_dir in String(gave_up.last))
    assert_equal(len(world.repo.asked()), 0)


# Proves a config that cannot be written (a directory where the file goes) stops the attempt before `installer` runs. Catches an install run
# without its config.
def test_a_config_that_cannot_be_written_stops_before_the_installer() raises:
    var paths = paths_in(_dir("config"), _no_wait())
    mkdir_p(join(paths.config_dir, "hostkeeper.toml"))
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.FILE)
    assert_equal(gave_up.last.file_kind, FileError.NOT_A_FILE)
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == Tool.PKGUTIL)


# Proves a signers file that cannot be written removes the daemon config this attempt made: the attempt fails before `installer`. Catches a
# half-written pair of configs.
def test_a_signers_file_that_cannot_be_written_removes_the_config_the_attempt_made() raises:
    var paths = paths_in(_dir("signers_dir"), _no_wait())
    mkdir_p(join(paths.config_dir, "macos-pkg.toml"))
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.FILE)
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_false(exists(join(paths.config_dir, "hostkeeper.toml")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
