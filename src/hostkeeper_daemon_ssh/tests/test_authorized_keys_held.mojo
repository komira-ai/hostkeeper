# =============================================================================
# test_authorized_keys_held.mojo -- `held`: whether the account's file holds the block of a set, as a heartbeat reports it.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/authorized_keys_tests.rs about `held` and about a key line of the block
# that is not UTF-8: which files hold a set (none, the written one, with the block edited, with the block gone), which do not
# (a mode open to the group, a link, markers that make no block, binary, a `.ssh` of another user), and that a block whose key
# line is not text is replaced by the next put.
#
# Ported: a_set_is_held_while_the_file_holds_its_block, a_set_is_not_held_by_a_file_that_is_not_the_accounts_own,
# a_ssh_directory_with_no_file_holds_the_empty_set, a_block_key_line_that_is_not_utf8_is_not_held_and_is_replaced.
# Not ported: nothing of this part.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir, read_text, symlink, unlink
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END, BlockError, Put, held, put
from hostkeeper_daemon_ssh.testing_account import (
    account_in,
    block,
    bytes_of,
    cat3,
    keys,
    keys_file,
    keys_refused,
    latin1,
    me,
    raw,
    scratch_root,
    ssh_dir,
    write_bytes,
)
from hostkeeper_daemon_ssh.testing_keys import key


def _empty() -> String:
    """The digest of the empty set."""
    return digest(List[String]())


# Proves what a heartbeat reports: the empty set is held with no file, a set is held once written, and a block edited by hand, a
# key added to it, or the block removed is no longer held; the digest of another set is not held. Catches a report that says
# held for a file that was edited, or not held for one a put just wrote.
def test_a_set_is_held_while_the_file_holds_its_block() raises:
    var account = account_in(scratch_root("ak_held"))
    var set = keys([1, 2])
    var wanted = digest(set)
    assert_true(held(account, _empty()), "no file: the empty set")
    assert_false(held(account, wanted))
    _ = put(account, set)
    assert_true(held(account, wanted))
    assert_false(held(account, digest(keys([1]))))

    var text = read_text(keys_file(account))
    write_bytes(keys_file(account), bytes_of(text.replace(set[1], key(3, "ops laptop"))))
    assert_false(held(account, wanted), "a key edited by hand")
    _ = put(account, set)
    assert_true(held(account, wanted), "put back")
    write_bytes(keys_file(account), bytes_of("ssh-rsa HAND\n"))
    assert_false(held(account, wanted))
    assert_true(held(account, _empty()), "no block: the empty set")


# Proves a set is not held when the file is open to the group or others, is a link, is not text, holds markers that make no
# block, or when the account's `.ssh` is another user's. Catches a held check that trusts a file the account does not own
# alone, a link, or a file anyone else may read.
def test_a_set_is_not_held_by_a_file_that_is_not_the_accounts_own() raises:
    var root = scratch_root("ak_not_held")
    var account = account_in(root)
    var set = keys([1])
    var wanted = digest(set)
    _ = put(account, set)
    assert_true(held(account, wanted))

    chmod(keys_file(account), 0o640)
    assert_false(held(account, wanted), "a file the group can read")
    chmod(keys_file(account), 0o600)
    assert_true(held(account, wanted))

    var kept = read_text(keys_file(account))
    write_bytes(keys_file(account), bytes_of(kept + String(BEGIN) + "\n"))
    assert_false(held(account, wanted), "markers that make no block")
    write_bytes(keys_file(account), raw(0xFF))
    assert_false(held(account, wanted), "not text")
    unlink(keys_file(account))
    write_bytes(join(root, "elsewhere"), bytes_of(kept))
    symlink(join(root, "elsewhere"), keys_file(account))
    assert_false(held(account, wanted), "a link")
    unlink(keys_file(account))
    write_bytes(keys_file(account), bytes_of(kept))
    chmod(keys_file(account), 0o600)
    assert_true(held(account, wanted))

    account.uid = me() + 1
    assert_false(held(account, wanted), "a .ssh of another user")


# Proves a `.ssh` with no file in it holds the empty set and no other, and a `.ssh` that is not there holds it too. Catches an
# absent file taken for a file that holds nothing a heartbeat can match, or for one that holds a set.
def test_a_ssh_directory_with_no_file_holds_the_empty_set() raises:
    var account = account_in(scratch_root("ak_no_file"))
    var empty = _empty()
    assert_true(held(account, empty), "no .ssh")
    mkdir(ssh_dir(account))
    assert_true(held(account, empty), "no file")
    assert_false(held(account, digest(keys([1]))))


# Proves a key line of the block that is not UTF-8 is not a set the daemon sent: `block_keys` refuses it with its line and the
# message `line 2 of the block is not text`, the set is not held, and a put replaces the block. Catches a block read as text that
# failed or was taken for the set on such a line.
def test_a_block_key_line_that_is_not_utf8_is_not_held_and_is_replaced() raises:
    var account = account_in(scratch_root("ak_key_latin1"))
    mkdir(ssh_dir(account))
    var text = cat3(
        bytes_of(String(BEGIN) + "\n"), latin1("ssh-rsa caf", 0xE9, "\n"), bytes_of(String(END) + "\n")
    )
    assert_equal(keys_refused(Span(text)), BlockError.key_not_text(2))
    assert_equal(String(BlockError.key_not_text(2)), "line 2 of the block is not text")
    write_bytes(keys_file(account), text)
    chmod(keys_file(account), 0o600)
    assert_false(held(account, _empty()))
    var set = keys([1])
    assert_equal(put(account, set), Put.WRITTEN)
    assert_equal(read_text(keys_file(account)), block(set))
    assert_true(held(account, digest(set)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
