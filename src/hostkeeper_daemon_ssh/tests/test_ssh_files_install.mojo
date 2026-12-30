# =============================================================================
# test_ssh_files_install.mojo -- installing the sshd setup's files: written once at mode 0644, the principals of other accounts removed, and a failing install names the path.
# =============================================================================
#
# Port of the install tests of crates/hostkeeper-daemon/src/ssh_files_tests.rs, run in a scratch directory (never a real /etc/ssh);
# test_ssh_files_plan.mojo ports the record's checks and test_ssh_files_restore.mojo the snapshot and uninstall tests.
#
# Ported: install_writes_the_files_once, install_removes_the_principals_of_other_accounts, an_install_that_fails_names_the_path.
# Not ported: nothing.
# Deviations from the Rust: `install` raises a `String`, which `_install_error` catches; the files a test changes are written with
# `write_private` (a new file renamed over the old, so a mode of 0600 which the next install makes 0644 again) and removed with
# `unlink_if_there`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.link_seam import PushedSsh
from hostkeeper_daemon_ssh.ssh_files import Plan, SshPaths, Wanted, current, install, plan, wanted
from hostkeeper_steps._sys import geteuid, join, lstat, mkdir_p, read_file, unlink_if_there, write_private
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


def _installed(paths: SshPaths, files: Wanted) raises -> Bool:
    """Whether installing `files` changed anything; the test fails when the install fails."""
    try:
        return install(paths, files, _me())
    except e:
        raise Error("install failed: " + String(e))


def _install_error(paths: SshPaths, files: Wanted) raises -> String:
    """Why installing `files` fails; the test fails when it does not."""
    try:
        _ = install(paths, files, _me())
    except e:
        return String(e)
    raise Error("install did not fail")


# Proves installing writes every file with mode 0644 and makes the directories, says it changed something, says nothing changed the
# second time, and `current` follows the bytes on disk. Catches an install that leaves a file at another mode (sshd refuses a
# group-writable one), rewrites files whose bytes are the same and reports a change each time, and a `current` that says yes after a
# file changed or the revoked list was removed.
def test_install_writes_the_files_once() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_install")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    assert_true(_installed(paths, files))
    for file in files.files:
        assert_true(read_file(file.path) == file.bytes, msg=file.path)
        var found = lstat(file.path)
        assert_true(Bool(found), msg=file.path + " is there")
        assert_equal(Int(found.value().mode) & 0o7777, 0o644, msg=file.path)
    assert_false(_installed(paths, files))
    var without_list = _wanted(paths, Optional[List[UInt8]]())
    assert_true(current(paths, without_list))
    write_private(paths.ca_keys(), _bytes("other\n"))
    assert_false(current(paths, without_list))
    _ = _installed(paths, files)
    _ = unlink_if_there(paths.revoked())
    assert_false(current(paths, without_list))


# Proves installing removes the principals file of any other account, which this setup did not write for the login user, and leaves
# the login user's and every file that is not a principals file. Catches a stale principals file left (an old login user stays
# allowed to log in by certificate), a sweep that removes the login user's own file or a file of someone else's, and an install that
# reports no change when it removed a file.
def test_install_removes_the_principals_of_other_accounts() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_stale")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    mkdir_p(paths.own_dir)
    write_private(paths.principals("alice"), _bytes("hk-host-other\n"))
    write_private(join(paths.own_dir, "notes"), _bytes("mine"))
    assert_true(_installed(paths, files))
    assert_false(_exists(paths.principals("alice")))
    assert_true(_exists(paths.principals("root")))
    assert_true(_exists(join(paths.own_dir, "notes")), msg="only principals.* files are removed")
    assert_false(_installed(paths, files))


# Proves an install that cannot write a file (something that is not a file is at its path) or remove a stale one is an error that
# names the path, and so is one whose directory is a file. Catches an install that reports success past a failed write or removal,
# and an error without the path the operator has to fix.
def test_an_install_that_fails_names_the_path() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_install_fail")
    var paths = _paths_in(dir)
    var files = _with_list(paths)
    mkdir_p(paths.drop_in())
    var why = _install_error(paths, files)
    assert_true(why.endswith("10-hostkeeper.conf: not a file"), msg=why)

    var other = scratch(test_tmpdir(), "ssh_files_install_stale")
    var other_paths = _paths_in(other)
    var other_files = _with_list(other_paths)
    mkdir_p(join(other_paths.principals("alice"), "inside"))
    var not_removed = _install_error(other_paths, other_files)
    assert_true("principals.alice" in not_removed, msg=not_removed)

    var blocked = scratch(test_tmpdir(), "ssh_files_install_io")
    var blocked_paths = _paths_in(blocked)
    var blocked_files = _with_list(blocked_paths)
    write_private(blocked_paths.own_dir, _bytes("a file where the directory goes"))
    var no_directory = _install_error(blocked_paths, blocked_files)
    assert_true("hostkeeper" in no_directory, msg=no_directory)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
