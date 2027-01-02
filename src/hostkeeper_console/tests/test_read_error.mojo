# =============================================================================
# test_read_error.mojo -- reading one of the console's plain files (read_error.mojo).
# =============================================================================
#
# The Rust module file (crates/hostkeeper-console/src/file.rs) has no test of its own: its cases are asserted through the files
# that read with it (the tests of operators and of targets, ported in test_operators and test_targets); the cases below hold
# the reader itself, including the text of each of the four errors and the order of its checks (a file too long is refused
# before a file that is not text).
#
# Differences from the Rust: none of the texts; a missing file reads `entity not found` as Rust's `ErrorKind::NotFound`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_console.read_error import ReadError, checked, read_text
from hostkeeper_console.testing_files import Scratch

comptime _FLAG = "--a-file"


def _refusal(path: String, limit: UInt64) -> ReadError:
    try:
        _ = read_text(path, String(_FLAG), limit)
    except e:
        return e^
    return ReadError.io(String(_FLAG), String("<read>"))


def _refusal_of(bytes: List[UInt8], limit: UInt64) -> ReadError:
    try:
        _ = checked(bytes, String(_FLAG), limit)
    except e:
        return e^
    return ReadError.io(String(_FLAG), String("<checked>"))


# Proves: each error prints as `<flag>: <what>`, with the limit in the too-long one, and two errors are equal only when every
# part is.
# Catches: an error text that drops the flag, or a limit that is not the cap.
def test_each_error_names_its_flag_and_says_what_is_wrong() raises:
    assert_equal(String(ReadError.io(String(_FLAG), String("entity not found"))), "--a-file: entity not found")
    assert_equal(String(ReadError.not_a_file(String(_FLAG))), "--a-file: it is not a regular file")
    assert_equal(String(ReadError.too_long(String(_FLAG), 65536)), "--a-file: it is over 65536 bytes")
    assert_equal(String(ReadError.not_text(String(_FLAG))), "--a-file: it is not UTF-8")
    assert_true(ReadError.too_long(String(_FLAG), 5) == ReadError.too_long(String(_FLAG), 5))
    assert_true(ReadError.too_long(String(_FLAG), 5) != ReadError.too_long(String(_FLAG), 6))
    assert_true(ReadError.not_text(String(_FLAG)) != ReadError.not_a_file(String(_FLAG)))


# Proves: a regular file of at most the cap is read as text, and a file of exactly the cap is taken.
# Catches: a cap that refuses the file of exactly the cap (off by one).
def test_a_file_up_to_the_cap_is_read() raises:
    var dir = Scratch.new("read-error-ok")
    var path = dir.put_text("a.txt", "hello\n", 0o644)
    assert_equal(read_text(path, String(_FLAG), 6), "hello\n")
    assert_equal(read_text(path, String(_FLAG), 100), "hello\n")
    var again = _refusal(path, 5)
    assert_true(again == ReadError.too_long(String(_FLAG), 5))
    _ = dir^


# Proves: a missing path is `entity not found`, a directory is not a regular file, and a file over the cap is too long, each
# naming the flag and never the path.
# Catches: a directory read as an empty file, and an error that prints where the file is.
def test_a_missing_path_a_directory_and_a_long_file_are_refused() raises:
    var dir = Scratch.new("read-error-refused")
    var missing = _refusal(dir.join("nothing"), 10)
    assert_true(missing == ReadError.io(String(_FLAG), String("entity not found")))
    assert_true(_refusal(dir.path, 10) == ReadError.not_a_file(String(_FLAG)))
    var big = dir.put_text("big", "0123456789a", 0o644)
    var long = _refusal(big, 10)
    assert_true(long == ReadError.too_long(String(_FLAG), 10))
    assert_true(String(dir.path) not in String(missing))
    assert_true(String(dir.path) not in String(long))
    _ = dir^


# Proves: a file that is not UTF-8 is refused, and a file that is both too long and not UTF-8 is refused as too long.
# Catches: the two checks made in the other order.
def test_a_file_that_is_not_text_is_refused_after_the_length() raises:
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFE)
    assert_true(_refusal_of(bytes, 10) == ReadError.not_text(String(_FLAG)))
    assert_true(_refusal_of(bytes, 1) == ReadError.too_long(String(_FLAG), 1))
    assert_equal(checked(List[UInt8](), String(_FLAG), 0), "")
    var dir = Scratch.new("read-error-text")
    var path = dir.put("bin", Span(bytes), 0o644)
    assert_true(_refusal(path, 10) == ReadError.not_text(String(_FLAG)))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
