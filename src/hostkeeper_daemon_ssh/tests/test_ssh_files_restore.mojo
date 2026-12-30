# =============================================================================
# test_ssh_files_restore.mojo -- the snapshot of the sshd setup's files and its restoration, and the uninstall that removes them.
# =============================================================================
#
# Port of the snapshot, restore and uninstall tests of crates/hostkeeper-daemon/src/ssh_files_tests.rs, run in a scratch directory
# (never a real /etc/ssh); test_ssh_files_plan.mojo ports the record's checks and test_ssh_files_install.mojo the install tests.
#
# Ported: a_snapshot_puts_the_files_back, a_restore_that_fails_names_the_paths_and_restores_the_rest,
# uninstall_removes_every_file_of_the_setup, an_uninstall_that_fails_names_the_path.
# Not ported: nothing.
# Deviations from the Rust: `restore` and `uninstall` raise a `String`, which `_restored` and `_uninstall_error` catch; the files a
# test changes are written with `write_private` and removed with `unlink_if_there`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_daemon_ssh.link_seam import PushedSsh
from hostkeeper_daemon_ssh.ssh_files import (
    Plan,
    Snapshot,
    SshPaths,
    Wanted,
    install,
    plan,
    render_ca_keys,
    uninstall,
    wanted,
)
from hostkeeper_steps._sys import geteuid, join, lstat, mkdir_p, read_file, read_text, unlink_if_there, write_private
from hostkeeper_steps.fakes import scratch

comptime ED = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
"""A CA public key, as the coordinator sends it."""


def _me() -> UInt32:
    """The user id that owns every file a test makes: this process's."""
    return geteuid()


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def _access() -> PushedSsh:
    """A good record: key `ED` with a comment, login user root, principal hk-host-web-04, serials 9, 3, 9, passwords kept."""
    return PushedSsh(
        4, True, [ED + " fleet-ca"], "root", "hk-host-web-04", [UInt64(9), UInt64(3), UInt64(9)], "keep"
    )


def _paths_in(dir: String) -> SshPaths:
    """The paths of a setup below the scratch directory `dir`."""
    return SshPaths(config_dir=join(dir, "sshd_config.d"), own_dir=join(dir, "hostkeeper"))


def _planned(access: PushedSsh) raises -> Plan:
    """The plan of `access`; the test fails when it is refused."""
    try:
        return plan(access)
    except e:
        raise Error("plan was refused: " + String(e))


def _wanted(paths: SshPaths, revoked: Optional[List[UInt8]]) raises -> Wanted:
    """The files of the good record, with the revoked list when one is given."""
    return wanted(paths, _planned(_access()), revoked.copy())


def _with_list(paths: SshPaths) raises -> Wanted:
    """The files of the good record with the revoked list `list`."""
    return _wanted(paths, Optional(_bytes("list")))


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link not followed."""
    return Bool(lstat(path))


def _is_file(path: String) raises -> Bool:
    """Whether a regular file is at `path`."""
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.REGULAR


def _installed(paths: SshPaths, files: Wanted) raises -> Bool:
    """Whether installing `files` changed anything; the test fails when the install fails."""
    try:
        return install(paths, files, _me())
    except e:
        raise Error("install failed: " + String(e))


def _restored(snapshot: Snapshot, paths: SshPaths) raises:
    """Puts the snapshot back; the test fails when that fails."""
    try:
        snapshot.restore(_me(), paths)
    except e:
        raise Error("restore failed: " + String(e))


def _uninstalled(paths: SshPaths) raises -> Bool:
    """Whether anything was there to remove; the test fails when the uninstall fails."""
    try:
        return uninstall(paths)
    except e:
        raise Error("uninstall failed: " + String(e))


# Proves a snapshot puts back what was there: a file's old bytes, no file where there was none, and no principals file the run made.
# Catches a restore that leaves a changed file changed, leaves a removed file removed, leaves a principals file the run made (an
# account the failed run allowed), or leaves files behind when the snapshot was taken of an empty host.
def test_a_snapshot_puts_the_files_back() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_snapshot")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    _ = _installed(paths, files)
    write_private(paths.principals("alice"), _bytes("hk-host-old\n"))
    var snapshot = Snapshot.of(paths)
    write_private(paths.ca_keys(), _bytes("changed\n"))
    _ = unlink_if_there(paths.revoked())
    _ = unlink_if_there(paths.principals("alice"))
    write_private(paths.principals("bob"), _bytes("hk-host-new\n"))
    _restored(snapshot, paths)
    assert_true(read_file(paths.ca_keys()) == render_ca_keys(_planned(_access()).ca_keys))
    assert_equal(read_text(paths.revoked()), "list")
    assert_equal(read_text(paths.principals("alice")), "hk-host-old\n")
    assert_false(_exists(paths.principals("bob")))

    var empty = scratch(test_tmpdir(), "ssh_files_snapshot_empty")
    var empty_paths = _paths_in(empty)
    var nothing = Snapshot.of(empty_paths)
    _ = _installed(empty_paths, _with_list(empty_paths))
    _restored(nothing, empty_paths)
    assert_false(_exists(empty_paths.drop_in()))
    assert_false(_exists(empty_paths.ca_keys()))
    assert_false(_exists(empty_paths.principals("root")))


# Proves a file that cannot be put back, and a run's file that cannot be removed, are named in the error, and the others are still
# put back. Catches a restore that stops at the first failure and leaves the later files unrestored, and an error that does not
# name the paths.
def test_a_restore_that_fails_names_the_paths_and_restores_the_rest() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_restore_fail")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    _ = _installed(paths, files)
    var snapshot = Snapshot.of(paths)
    _ = unlink_if_there(paths.ca_keys())
    mkdir_p(paths.ca_keys())
    _ = unlink_if_there(paths.drop_in())
    mkdir_p(join(paths.principals("bob"), "inside"))
    var why = String()
    var failed = False
    try:
        snapshot.restore(_me(), paths)
    except e:
        failed = True
        why = String(e)
    assert_true(failed, msg="the restore did not fail")
    assert_true(why.startswith("not restored: "), msg=why)
    assert_true("user_ca.pub" in why and "principals.bob" in why, msg=why)
    assert_true(_is_file(paths.drop_in()), msg="the others are put back")


# Proves uninstalling removes every file of the setup, the principals files of every account and a candidate left behind, removes
# the directory when it is then empty and not otherwise, and says whether anything was there. Catches an uninstall that leaves a
# principals file or the candidate, removes sshd's own directory, removes a directory with a file of someone else's in it, and
# reports a change when nothing was there.
def test_uninstall_removes_every_file_of_the_setup() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_uninstall")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    _ = _installed(paths, files)
    write_private(paths.principals("alice"), _bytes("x\n"))
    write_private(paths.candidate(), _bytes("x\n"))
    assert_true(_uninstalled(paths))
    assert_false(_exists(paths.own_dir))
    assert_false(_exists(paths.drop_in()))
    assert_true(_exists(paths.config_dir), msg="sshd's own directory stays")
    assert_false(_uninstalled(paths))

    _ = _installed(paths, files)
    write_private(join(paths.own_dir, "notes"), _bytes("mine"))
    assert_true(_uninstalled(paths))
    assert_true(_exists(join(paths.own_dir, "notes")), msg="a directory with a file of someone else's stays")


# Proves an uninstall that cannot remove a path says which. Catches an uninstall that reports success past a failed removal, or an
# error without the path.
def test_an_uninstall_that_fails_names_the_path() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_uninstall_fail")
    var paths = _paths_in(dir)
    mkdir_p(join(paths.drop_in(), "inside"))
    var why = String()
    var failed = False
    try:
        _ = uninstall(paths)
    except e:
        failed = True
        why = String(e)
    assert_true(failed, msg="the uninstall did not fail")
    assert_true("10-hostkeeper.conf" in why, msg=why)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
