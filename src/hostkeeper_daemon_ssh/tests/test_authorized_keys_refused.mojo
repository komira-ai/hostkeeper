# =============================================================================
# test_authorized_keys_refused.mojo -- what `put` refuses, and that a refusal leaves everything as it was.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/authorized_keys_tests.rs that hold a refusal: a `.ssh` or an
# `authorized_keys` that is a link (dangling or not), a directory, a pipe or a file where a directory belongs, a `.ssh` of another
# user, a file whose markers make no block, a home that is not a directory, a temporary file a killed run left. Each error is
# held by its text and its kind, and each test looks at the disk after it: nothing was written through a link, the file is
# byte for byte as it was, no temporary file is left.
#
# Ported: a_symlinked_ssh_directory_is_refused, a_file_that_is_a_link_or_a_directory_is_refused,
# a_ssh_directory_of_another_account_is_refused, a_malformed_block_is_refused_and_the_file_is_left_as_it_is,
# a_home_that_is_not_a_directory_is_refused, a_ssh_path_that_is_a_file_is_refused,
# a_dangling_link_is_refused_and_a_linked_home_is_followed, a_pipe_is_refused_without_waiting,
# a_leftover_temporary_file_is_replaced_and_one_that_cannot_be_removed_fails. Not ported: nothing of this part.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir, mkfifo, read_text, symlink, unlink
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon_ssh.authorized_keys import BEGIN, TEMPORARY, KeysFileError, Put, held, put
from hostkeeper_daemon_ssh.login_account import Account
from hostkeeper_daemon_ssh.testing_account import (
    account_in,
    block,
    bytes_of,
    exists,
    keys,
    keys_file,
    me,
    names_of,
    put_refused,
    scratch_root,
    ssh_dir,
    write_bytes,
)
from hostkeeper_daemon_ssh.testing_keys import key


def _names(*names: String) -> List[String]:
    """The given names as a list."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(String(names[i]))
    return out^


def _empty() -> String:
    """The digest of the empty set, which an account whose file is refused does not hold."""
    return digest(List[String]())


# Proves a `.ssh` that is a link, even to a directory the account owns, is refused with `<path> is not a directory` and nothing is
# written through it, and the set is not held. Catches a `.ssh` followed through a link, which lets an account steer the daemon's
# write.
def test_a_symlinked_ssh_directory_is_refused() raises:
    var root = scratch_root("ak_ssh_link")
    var account = account_in(root)
    var outside = join(root, "outside")
    mkdir(outside)
    symlink(outside, ssh_dir(account))
    var error = put_refused(account, keys([1]))
    assert_equal(error.kind, KeysFileError.NOT_A_DIRECTORY)
    assert_equal(String(error), ssh_dir(account) + " is not a directory")
    assert_equal(len(names_of(outside)), 0)
    assert_false(held(account, _empty()))


# Proves an `authorized_keys` that is a link is refused with `<path> is not a regular file` and the file it points at is not
# written; so is a directory at its path. Catches a write through a link to a file elsewhere, and a directory taken for a file.
def test_a_file_that_is_a_link_or_a_directory_is_refused() raises:
    var root = scratch_root("ak_file_link")
    var account = account_in(root)
    mkdir(ssh_dir(account))
    var outside = join(root, "outside")
    write_bytes(outside, bytes_of("elsewhere\n"))
    symlink(outside, keys_file(account))
    var error = put_refused(account, keys([1]))
    assert_equal(error.kind, KeysFileError.NOT_A_FILE)
    assert_equal(String(error), keys_file(account) + " is not a regular file")
    assert_equal(read_text(outside), "elsewhere\n")
    assert_false(held(account, _empty()))

    unlink(keys_file(account))
    mkdir(keys_file(account))
    assert_equal(put_refused(account, keys([1])).kind, KeysFileError.NOT_A_FILE)


# Proves a `.ssh` another user owns is refused with the owner and the account's user in the text, never taken over, and nothing
# is written in it, and the set is not held. Catches a daemon that writes into a directory another account owns.
def test_a_ssh_directory_of_another_account_is_refused() raises:
    var account = account_in(scratch_root("ak_other_owner"))
    mkdir(ssh_dir(account))
    account.uid = me() + 1
    var error = put_refused(account, keys([1]))
    assert_equal(error.kind, KeysFileError.NOT_OWNED)
    assert_equal(
        String(error),
        ssh_dir(account)
        + " is owned by user "
        + String(me())
        + ", not by the login account's user "
        + String(me() + 1),
    )
    assert_equal(len(names_of(ssh_dir(account))), 0)
    assert_false(held(account, _empty()))


# Proves a file whose markers do not make one block is refused with the file byte-identical and no temporary file left, and the
# error names the file and the line, never a key. Catches a guess at the block that rewrites the file, a temporary file left
# behind, and an error that names a key.
def test_a_malformed_block_is_refused_and_the_file_is_left_as_it_is() raises:
    var account = account_in(scratch_root("ak_malformed"))
    mkdir(ssh_dir(account))
    var text = "ssh-rsa HAND\n" + String(BEGIN) + "\n" + key(9, "ops laptop") + "\n"
    write_bytes(keys_file(account), bytes_of(text))
    var error = put_refused(account, keys([1]))
    assert_equal(error.kind, KeysFileError.BLOCK)
    assert_equal(String(error), keys_file(account) + ": the block that begins at line 2 has no end line")
    assert_equal(read_text(keys_file(account)), text)
    assert_equal(names_of(ssh_dir(account)), _names("authorized_keys"))
    assert_false(held(account, _empty()))


# Proves a home that is missing, or is a file, is refused: a missing one as the filesystem call's failure on the home, a file as
# `<path> is not a directory`. Catches a home made for the account, or a file taken for a home.
def test_a_home_that_is_not_a_directory_is_refused() raises:
    var root = scratch_root("ak_home")
    var account = account_in(root)
    var missing = join(root, "missing")
    account.home = missing.copy()
    var gone = put_refused(account, keys([1]))
    assert_equal(gone.kind, KeysFileError.IO)
    assert_equal(gone.path, missing)
    assert_false(exists(missing), "no home made")
    var plain = join(root, "plain")
    write_bytes(plain, bytes_of(""))
    account.home = plain.copy()
    assert_equal(String(put_refused(account, keys([1]))), plain + " is not a directory")
    assert_false(held(account, _empty()))


# Proves a `.ssh` that is a regular file is refused as not a directory. Catches a file at `.ssh` replaced or written into.
def test_a_ssh_path_that_is_a_file_is_refused() raises:
    var account = account_in(scratch_root("ak_ssh_file"))
    write_bytes(ssh_dir(account), bytes_of(""))
    assert_equal(put_refused(account, keys([1])).kind, KeysFileError.NOT_A_DIRECTORY)


# Proves a dangling link at `.ssh` or at `authorized_keys` is refused like any link, nothing is made through it, and a link at
# the home is followed, since it is the account's home. Catches a path looked at with `lstat` and then used by name, which a
# swapped link steers.
def test_a_dangling_link_is_refused_and_a_linked_home_is_followed() raises:
    var root = scratch_root("ak_dangling")
    var account = account_in(root)
    var nowhere = join(root, "nowhere")
    symlink(nowhere, ssh_dir(account))
    assert_equal(put_refused(account, keys([1])).kind, KeysFileError.NOT_A_DIRECTORY)
    assert_false(exists(nowhere), "nothing made through the link")
    assert_false(held(account, _empty()))
    unlink(ssh_dir(account))

    mkdir(ssh_dir(account))
    symlink(nowhere, keys_file(account))
    assert_equal(put_refused(account, keys([1])).kind, KeysFileError.NOT_A_FILE)
    assert_false(exists(nowhere), "nothing made through the link")
    unlink(keys_file(account))

    var linked = Account(String(account.name), account.uid, account.gid, join(root, "linked-home"))
    symlink(account.home, linked.home)
    assert_equal(put(linked, keys([1])), Put.WRITTEN)
    assert_true(held(linked, digest(keys([1]))))
    assert_equal(names_of(ssh_dir(account)), _names("authorized_keys"))


# Proves a named pipe at `authorized_keys` is refused as not a regular file without the daemon waiting on it, in a put and in a
# held check. Catches a file opened for reading by name that blocks the daemon on a pipe the account made.
def test_a_pipe_is_refused_without_waiting() raises:
    var account = account_in(scratch_root("ak_pipe"))
    mkdir(ssh_dir(account))
    mkfifo(keys_file(account), 0o600)
    assert_equal(put_refused(account, keys([1])).kind, KeysFileError.NOT_A_FILE)
    assert_false(held(account, _empty()))
    unlink(keys_file(account))


# Proves a temporary file a killed run left is replaced, and one that cannot be removed (a directory at its path) fails the write
# with the file as it was and nothing left. Catches a create-new that fails on the leftover, and a failed write that leaves the
# file changed or a temporary file behind.
def test_a_leftover_temporary_file_is_replaced_and_one_that_cannot_be_removed_fails() raises:
    var account = account_in(scratch_root("ak_leftover"))
    mkdir(ssh_dir(account))
    var temporary = join(ssh_dir(account), "." + String(TEMPORARY) + "." + String(getpid()) + ".tmp")
    write_bytes(temporary, bytes_of("left by a killed run"))
    assert_equal(put(account, keys([1])), Put.WRITTEN)
    assert_equal(names_of(ssh_dir(account)), _names("authorized_keys"))

    mkdir(temporary)
    var error = put_refused(account, keys([2]))
    assert_equal(error.kind, KeysFileError.IO)
    assert_equal(error.path, keys_file(account))
    assert_equal(read_text(keys_file(account)), block(keys([1])))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
