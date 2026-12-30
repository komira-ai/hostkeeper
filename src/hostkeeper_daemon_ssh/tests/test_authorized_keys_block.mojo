# =============================================================================
# test_authorized_keys_block.mojo -- the managed block of `authorized_keys` as text: `merged` and `block_keys`.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/authorized_keys_tests.rs that hold the block as text, with no file: where
# a block is added, replaced and removed, what a marker line is, which markers are refused (each with its line and its message),
# how the keys of a block are read, and that `merged` keeps a line that is not UTF-8 exactly.
#
# Ported: a_file_with_no_block_gets_the_block_at_its_end, the_block_is_replaced_and_every_other_line_is_kept_in_place,
# the_empty_set_removes_the_block_and_nothing_else, a_marker_is_a_whole_line_without_its_carriage_return,
# markers_that_do_not_make_one_block_are_refused, the_keys_of_a_block_are_read_as_written,
# merged_keeps_lines_that_are_not_utf8_exactly. Not ported: nothing of this part; the tests that put a file are in
# test_authorized_keys_put.mojo, test_authorized_keys_refused.mojo and test_authorized_keys_held.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END, BlockError, merged
from hostkeeper_daemon_ssh.testing_account import (
    block,
    bytes_of,
    cat,
    cat3,
    describe,
    keys,
    keys_of,
    keys_refused,
    merge,
    merge_refused,
    raw,
)


# Proves a file with no block gets the block at its end, after a newline when the text did not end with one, and every line
# before it is kept byte for byte. Catches a block put at the start, a missing newline before it (the block's begin line
# joined to a hand key), or a hand line changed.
def test_a_file_with_no_block_gets_the_block_at_its_end() raises:
    var set = keys([1, 2])
    assert_equal(merge("", set), block(set))
    assert_equal(merge("# hand\nssh-rsa AAAA hand\n", set), "# hand\nssh-rsa AAAA hand\n" + block(set))
    assert_equal(merge("ssh-rsa AAAA no newline", set), "ssh-rsa AAAA no newline\n" + block(set))


# Proves the block is replaced by exactly the keys given, and the lines before and after it, a line with a carriage return and a
# last line with no newline among them, are kept byte for byte and in place. Catches a replacement that drops, reorders or
# rewrites a line outside the block, or keeps a key of the old block.
def test_the_block_is_replaced_and_every_other_line_is_kept_in_place() raises:
    var before = String("# before\r\nssh-rsa BEFORE  with  spaces\n\n")
    var after = String("ssh-rsa AFTER\r\n# no newline at the end")
    var current = before + block(keys([1, 2, 3])) + after
    var set = keys([4, 2])
    assert_equal(merge(current, set), before + block(set) + after)


# Proves the empty set takes the block's lines away and nothing else, and a text with no block is given back as it is. Catches
# an empty set that leaves the two marker lines, removes a neighbouring line, or adds a block to a file with none.
def test_the_empty_set_removes_the_block_and_nothing_else() raises:
    var current = "# before\n" + block(keys([1])) + "# after\n"
    assert_equal(merge(current, List[String]()), "# before\n# after\n")
    assert_equal(merge("# only hand keys", List[String]()), "# only hand keys")
    assert_equal(merge("", List[String]()), "")


# Proves the markers are whole lines compared without a trailing carriage return, and a line that only starts with a marker's
# text is not one. Catches a marker found by prefix (a hand comment taken for the block), or one missed for its carriage return,
# and a block that ends at the end of the text with no newline after its end line.
def test_a_marker_is_a_whole_line_without_its_carriage_return() raises:
    var current = String(BEGIN) + "\r\nssh-rsa OLD\r\n" + String(END) + "\r\nafter\r\n"
    assert_equal(merge(current, keys([1])), block(keys([1])) + "after\r\n")
    var lookalike = String(BEGIN) + " and more\n" + String(END) + " and more\n"
    assert_equal(merge(lookalike, keys([1])), lookalike + block(keys([1])))
    var no_newline = String(BEGIN) + "\nold\n" + String(END)
    assert_equal(merge(no_newline, keys([1])), block(keys([1])))


def _each_refuses(text: String, why: BlockError) raises:
    """`merged` with a set and with none, and `block_keys`, all refuse `text` with `why`."""
    assert_equal(merge_refused(text, keys([1])), why, text)
    assert_equal(merge_refused(text, List[String]()), why, text)
    assert_equal(keys_refused(text.as_bytes()), why, text)


# Proves markers that do not make one block are refused by the rule they break, with the line: a begin with no end, an end with
# no begin (before any block, or after a whole one), and a second begin (inside an open block, or after a whole one), by
# `merged` with a set and with none and by `block_keys`; and the three messages. Catches a guess at which lines are the daemon's
# own, a wrong line number, and a changed message.
def test_markers_that_do_not_make_one_block_are_refused() raises:
    var begin = String(BEGIN)
    var end = String(END)
    _each_refuses("a\n" + begin + "\nb\n", BlockError.no_end(2))
    _each_refuses("a\n" + end + "\n", BlockError.end_without_begin(2))
    _each_refuses(begin + "\n" + end + "\n" + end + "\n", BlockError.end_without_begin(3))
    _each_refuses(begin + "\nx\n" + begin + "\n" + end + "\n", BlockError.second_begin(3))
    _each_refuses(begin + "\n" + end + "\n" + begin + "\n" + end + "\n", BlockError.second_begin(3))
    assert_equal(String(BlockError.no_end(2)), "the block that begins at line 2 has no end line")
    assert_equal(String(BlockError.end_without_begin(3)), "line 3 ends a block that was not begun")
    assert_equal(String(BlockError.second_begin(3)), "line 3 begins a second block")


# Proves the keys of a block are read as written, none when there is no block, and a carriage return at the end of a key line
# stays part of it, so a block written so is not the set sent. Catches a key line trimmed of its carriage return (a block the
# daemon did not write taken for its set), and keys read from outside the block.
def test_the_keys_of_a_block_are_read_as_written() raises:
    var set = keys([1, 2])
    assert_equal(keys_of("hand\n" + block(set)), set)
    assert_equal(keys_of("hand\n"), List[String]())
    assert_equal(keys_of(String(BEGIN) + "\n" + String(END) + "\n"), List[String]())
    var crlf = String(BEGIN) + "\r\n" + set[0] + "\r\n" + String(END) + "\r\n"
    var want = List[String]()
    want.append(set[0] + "\r")
    assert_equal(keys_of(crlf), want)


# Proves `merged` keeps the bytes of every line outside the block whatever they are, and puts the block after a last line that
# is not UTF-8 and has no newline. Catches a merge over text that could not hold a line that is not UTF-8.
def test_merged_keeps_lines_that_are_not_utf8_exactly() raises:
    var set = keys([1])
    var hand = cat(raw(0xE9, 0xFF), bytes_of(" hand\r\n"))
    var current = cat3(hand, bytes_of(block(set)), hand)
    var got = merged(Span(current), List[String]())
    var want = cat(hand, hand)
    assert_true(got == want, describe(Span(got)))

    var no_newline = raw(ord("c"), ord("a"), ord("f"), 0xE9)
    var with_block = merged(Span(no_newline), set)
    var expected = cat3(no_newline, raw(10), bytes_of(block(set)))
    assert_true(with_block == expected, describe(Span(with_block)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
