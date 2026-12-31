# =============================================================================
# test_authorized_keys_put.mojo -- `put` makes the account's `authorized_keys` hold the block of a set, in a scratch home.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/authorized_keys_tests.rs that write the file: a new file with its
# directory, the hand keys kept, the empty set, a set already there, a loose mode, a writable `.ssh`, and the lines that are not
# UTF-8. Every home is a new directory of the test's own scratch directory, owned by the test's own user and group.
#
# Ported: keys_are_written_into_a_new_file_and_a_new_directory,
# hand_keys_outside_the_block_are_kept_and_a_removed_key_is_removed, the_empty_set_removes_the_block_and_makes_no_file,
# an_unchanged_set_leaves_the_file_as_it_is, a_file_with_a_loose_mode_is_rewritten_with_mode_0600,
# a_writable_ssh_directory_has_its_group_and_other_write_bits_cleared,
# hand_lines_that_are_not_utf8_are_kept_byte_for_byte_and_the_set_is_held. Not ported: nothing of this part. The refusals are in
# test_authorized_keys_refused.mojo, the held checks in test_authorized_keys_held.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, mkdir, read_file, read_text
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon._sys import stat_follow

from hostkeeper_daemon_ssh.authorized_keys import Put, held, put
from hostkeeper_daemon_ssh.testing_account import (
    account_in,
    block,
    bytes_of,
    cat,
    cat3,
    describe,
    exists,
    inode_of,
    keys,
    keys_file,
    latin1,
    me,
    mode_of,
    my_group,
    names_of,
    scratch_root,
    ssh_dir,
    write_bytes,
)


# Proves a new file is made with its directory: `.ssh` mode 0700 and `authorized_keys` mode 0600, owned by the account, holding
# the block alone, and no temporary file is left. Catches a directory or file made with the umask's mode, an owner left as the
# process's when the account's is another, a block with extra text, and a temporary file left in `.ssh`.
def test_keys_are_written_into_a_new_file_and_a_new_directory() raises:
    var account = account_in(scratch_root("ak_new"))
    var set = keys([1, 2])
    assert_equal(put(account, set), Put.WRITTEN)
    assert_equal(read_text(keys_file(account)), block(set))
    assert_equal(mode_of(ssh_dir(account)), 0o700)
    assert_equal(mode_of(keys_file(account)), 0o600)
    var meta = stat_follow(keys_file(account)).value()
    assert_equal(meta.uid, me())
    assert_equal(meta.gid, my_group())
    var names = List[String]()
    names.append("authorized_keys")
    assert_equal(names_of(ssh_dir(account)), names)


# Proves a key added by hand before the block and another after it are kept byte for byte when the block changes, and a key
# dropped from the set is dropped from the block. Catches a rewrite that loses the hand keys or keeps the dropped key.
def test_hand_keys_outside_the_block_are_kept_and_a_removed_key_is_removed() raises:
    var account = account_in(scratch_root("ak_hand"))
    var before = String("ssh-rsa BEFORE hand key\n")
    var after = String("ssh-rsa AFTER hand key\n")
    mkdir(ssh_dir(account))
    write_bytes(keys_file(account), bytes_of(before + block(keys([1, 2])) + after))
    chmod(keys_file(account), 0o600)
    chmod(ssh_dir(account), 0o700)
    var set = keys([2])
    assert_equal(put(account, set), Put.WRITTEN)
    assert_equal(read_text(keys_file(account)), before + block(set) + after)


# Proves the empty set takes the block away and keeps the hand keys, and with no file (and no `.ssh`) it makes none. Catches an
# empty set that makes a `.ssh` or an empty file for nothing, or leaves the old block or drops the hand key.
def test_the_empty_set_removes_the_block_and_makes_no_file() raises:
    var account = account_in(scratch_root("ak_empty"))
    assert_equal(put(account, List[String]()), Put.UNCHANGED)
    assert_false(exists(ssh_dir(account)), "no .ssh made for nothing")

    mkdir(ssh_dir(account))
    assert_equal(put(account, List[String]()), Put.UNCHANGED)
    assert_false(exists(keys_file(account)), "no file made for nothing")

    assert_equal(put(account, keys([1])), Put.WRITTEN)
    var text = read_text(keys_file(account))
    text += "ssh-rsa AFTER hand key\n"
    write_bytes(keys_file(account), bytes_of(text))
    assert_equal(put(account, List[String]()), Put.WRITTEN)
    assert_equal(read_text(keys_file(account)), "ssh-rsa AFTER hand key\n")


# Proves a file that holds the block already, owned by the account with mode 0600, is not written: the same inode, and
# `Put.UNCHANGED`. Catches a put that rewrites a file that is right, which a rename would show as a new inode.
def test_an_unchanged_set_leaves_the_file_as_it_is() raises:
    var account = account_in(scratch_root("ak_same"))
    var set = keys([1, 2])
    assert_equal(put(account, set), Put.WRITTEN)
    var inode = inode_of(keys_file(account))
    assert_equal(put(account, set), Put.UNCHANGED)
    assert_equal(inode_of(keys_file(account)), inode)


# Proves a file holding the block with a mode open to the group or others is written again, mode 0600, though its text is right.
# Catches an unchanged check that looks at the text alone, so a file the group can read stays readable.
def test_a_file_with_a_loose_mode_is_rewritten_with_mode_0600() raises:
    var account = account_in(scratch_root("ak_mode"))
    var set = keys([1])
    _ = put(account, set)
    chmod(keys_file(account), 0o644)
    assert_equal(put(account, set), Put.WRITTEN)
    assert_equal(mode_of(keys_file(account)), 0o600)
    assert_equal(read_text(keys_file(account)), block(set))


# Proves a `.ssh` that the group or others may write has those bits cleared, and its other bits are kept. Catches a directory
# left writable to others, one whose other bits are changed (0755 is the mode left of 0777), and a mode already closed that is
# touched.
def test_a_writable_ssh_directory_has_its_group_and_other_write_bits_cleared() raises:
    var account = account_in(scratch_root("ak_dir_mode"))
    mkdir(ssh_dir(account))
    chmod(ssh_dir(account), 0o777)
    _ = put(account, keys([1]))
    assert_equal(mode_of(ssh_dir(account)), 0o755)
    _ = put(account, keys([2]))
    assert_equal(mode_of(ssh_dir(account)), 0o755, "a mode already closed is left")


# Proves a hand line that is not UTF-8 (a Latin-1 byte, which sshd accepts), before and after the block, is kept byte for byte
# through a put, a key removal and the empty set, and the set is held all the while. Catches a file read as text, so one such
# line made every set fail and the file never held.
def test_hand_lines_that_are_not_utf8_are_kept_byte_for_byte_and_the_set_is_held() raises:
    var account = account_in(scratch_root("ak_latin1"))
    mkdir(ssh_dir(account))
    var before = latin1("ssh-rsa BEFORE caf", 0xE9, "\n")
    var after = latin1("ssh-rsa AFTER na", 0xEF, "ve\n")
    write_bytes(keys_file(account), cat3(before, bytes_of(block(keys([3]))), after))
    chmod(keys_file(account), 0o600)

    var both = keys([1, 2])
    assert_equal(put(account, both), Put.WRITTEN)
    var around = cat3(before, bytes_of(block(both)), after)
    var got = read_file(keys_file(account))
    assert_true(got == around, describe(Span(got)))
    assert_true(held(account, digest(both)))

    var one = keys([2])
    assert_equal(put(account, one), Put.WRITTEN)
    var around_one = cat3(before, bytes_of(block(one)), after)
    var got_one = read_file(keys_file(account))
    assert_true(got_one == around_one, describe(Span(got_one)))
    assert_true(held(account, digest(one)))
    assert_equal(put(account, one), Put.UNCHANGED)

    assert_equal(put(account, List[String]()), Put.WRITTEN)
    var got_none = read_file(keys_file(account))
    assert_true(got_none == cat(before, after), describe(Span(got_none)))
    assert_true(held(account, digest(List[String]())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
