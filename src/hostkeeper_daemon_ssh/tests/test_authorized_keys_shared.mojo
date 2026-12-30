# =============================================================================
# test_authorized_keys_shared.mojo -- an `authorized_keys` the Rust daemon wrote keeps every line outside the managed block.
# =============================================================================
#
# New in the Mojo port (design 2.2, step H23: "an authorized_keys written by Rust keeps every line outside the managed block",
# "shared fixtures read by both languages"). The Rust daemon holds the same fixtures in
# crates/hostkeeper-daemon/tests/authorized_keys_shared.rs (`the_shared_fixtures_are_what_this_writer_makes`,
# `every_shared_case_is_checked`), and the README of the fixture directory says what each case holds: a file as found (`before`:
# hand lines that are not UTF-8, end in a carriage return, a key with options, a line that only starts with a marker's text, a last
# line with no newline), the set sent (`keys`, one per line) and the file the writer makes of them (`after`).
#
# Ported: the_shared_fixtures_are_what_this_writer_makes is the Mojo side of the Rust test of that name. New, with no Rust
# counterpart: a_file_the_rust_writer_left_keeps_every_line_outside_the_block, the_block_of_what_is_put_is_the_set_and_is_held,
# the_same_set_is_not_written_again. Not ported: every_shared_case_is_checked (it lists the fixture directory, and the BUCK
# `test_data` of this file stages the four cases by name; the Rust test holds that the four are all there are).
#
# Files read, staged by the BUCK `test_data` of this file: fixtures/shared/authorized_keys from
# //crates/hostkeeper-daemon:tests/fixtures/shared.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_install._text import lines
from hostkeeper_steps._sys import chmod, join, mkdir, read_file
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END, Put, block_keys, held, merged, put
from hostkeeper_daemon_ssh.login_account import Account
from hostkeeper_daemon_ssh.testing_account import (
    account_in,
    describe,
    inode_of,
    keys_file,
    scratch_root,
    ssh_dir,
    write_bytes,
)

comptime SHARED = "fixtures/shared/authorized_keys"
"""The directory of the shared cases, staged from the Rust crate."""


def _cases() -> List[String]:
    """Every case, by its directory's name, as the Rust test lists them."""
    var names = List[String]()
    names.append("add_to_a_hand_file")
    names.append("remove_the_block")
    names.append("replace_the_block")
    names.append("the_same_set")
    return names^


def _part(fixture: String, name: String) raises -> List[UInt8]:
    """The file `name` (`before`, `keys` or `after`) of the case, as bytes."""
    return read_file(join(join(SHARED, fixture), name))


def _keys(fixture: String) raises -> List[String]:
    """The set of the case: the lines of its `keys` file, none for an empty file."""
    var bytes = _part(fixture, "keys")
    return lines(String(unsafe_from_utf8=Span(bytes)))


def _is_marker(line: Span[UInt8, _], marker: String) -> Bool:
    """Whether `line` is the marker `marker`, without its line feed and then a carriage return."""
    var end = len(line)
    if end > 0 and line[end - 1] == 10:
        end -= 1
    if end > 0 and line[end - 1] == 13:
        end -= 1
    var want = marker.as_bytes()
    if end != len(want):
        return False
    for i in range(end):
        if line[i] != want[i]:
            return False
    return True


def _hand_lines(text: List[UInt8]) -> List[List[UInt8]]:
    """The lines of `text` outside its one block, each without its line feed, as the Rust test reads them."""
    var inside = False
    var kept = List[List[UInt8]]()
    var start = 0
    var n = len(text)
    while start < n:
        var stop = start
        while stop < n and text[stop] != 10:
            stop += 1
        var next = stop + 1 if stop < n else n
        var line = Span(text)[start:next]
        if _is_marker(line, String(BEGIN)):
            inside = True
        elif _is_marker(line, String(END)):
            inside = False
        elif not inside:
            var bare = List[UInt8]()
            for i in range(start, stop):
                bare.append(text[i])
            kept.append(bare^)
        start = next
    return kept^


def _staged(fixture: String, tag: String) raises -> Account:
    """A new account whose `authorized_keys` holds the `before` of the case: mode 0600, the test's own user and group, in a
    `.ssh` of mode 0700, as the Rust daemon leaves a file it wrote."""
    var account = account_in(scratch_root(tag + "_" + fixture))
    mkdir(ssh_dir(account))
    write_bytes(keys_file(account), _part(fixture, "before"))
    chmod(keys_file(account), 0o600)
    chmod(ssh_dir(account), 0o700)
    return account^


# Proves the committed fixtures, which the Rust writer's test holds to the Rust writer, are exactly what this writer makes of
# `before` and `keys`, byte for byte; that the block of `after` holds the keys as sent; and that every line outside the block of
# `before` (a line that is not UTF-8, one that ends in a carriage return, a key with options, a last line with no newline, a line
# that only starts with a marker's text) is in `after`, byte for byte and in order. Catches a writer whose bytes drift from the
# other implementation's: a line outside the block changed or moved, a block read in a form the other does not write.
def test_the_shared_fixtures_are_what_this_writer_makes() raises:
    for fixture in _cases():
        var before = _part(fixture, "before")
        var after = _part(fixture, "after")
        var set = _keys(fixture)
        var made = merged(Span(before), set)
        assert_true(made == after, fixture + ": " + describe(Span(made)))
        assert_equal(block_keys(Span(after)), set, fixture)
        assert_true(_hand_lines(after) == _hand_lines(before), fixture + ": the lines outside the block")


# Proves a `put` into a home whose `authorized_keys` is the file the Rust daemon left (`before`, mode 0600, the account's own)
# leaves exactly `after`, and every line outside the block of `before` is in the file in order byte for byte. Catches a Mojo
# writer that cannot read, or rewrites, the lines another build wrote: a line that is not UTF-8 lost, a carriage return dropped,
# a hand key moved.
def test_a_file_the_rust_writer_left_keeps_every_line_outside_the_block() raises:
    for fixture in _cases():
        var account = _staged(fixture, "ak_shared_put")
        var before = _part(fixture, "before")
        _ = put(account, _keys(fixture))
        var got = read_file(keys_file(account))
        var after = _part(fixture, "after")
        assert_true(got == after, fixture + ": " + describe(Span(got)))
        assert_true(_hand_lines(got) == _hand_lines(before), fixture + ": the lines outside the block")


# Proves the block of the file a put leaves holds the set as sent, and the account holds the digest of the set. Catches a block
# written in a form `block_keys` does not read back, and a file `held` does not accept (so every heartbeat would put it again).
def test_the_block_of_what_is_put_is_the_set_and_is_held() raises:
    for fixture in _cases():
        var account = _staged(fixture, "ak_shared_held")
        var set = _keys(fixture)
        _ = put(account, set)
        var got = read_file(keys_file(account))
        assert_equal(block_keys(Span(got)), set, fixture)
        assert_true(held(account, digest(set)), fixture + ": held")


# Proves the file of the case `the_same_set`, which already holds the set, is not written: `Put.UNCHANGED` and the same inode;
# and the other three cases write: `Put.WRITTEN`. Catches a Mojo writer that rewrites a file the Rust daemon left right (a new
# inode on every heartbeat), or one that leaves a file that differs.
def test_the_same_set_is_not_written_again() raises:
    for fixture in _cases():
        var account = _staged(fixture, "ak_shared_same")
        var inode = inode_of(keys_file(account))
        var done = put(account, _keys(fixture))
        if fixture == "the_same_set":
            assert_equal(done, Put.UNCHANGED, fixture)
            assert_equal(inode_of(keys_file(account)), inode, fixture + ": the same inode")
        else:
            assert_equal(done, Put.WRITTEN, fixture)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
