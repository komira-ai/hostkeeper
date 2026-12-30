# =============================================================================
# test_mirror_index_wanted.mojo -- what an `InRelease` lists: the line endings it may have, the sizes and digests it may carry,
# and the lines that are no file of the list.
# =============================================================================
#
# The port of the parsing half of crates/hostkeeper-daemon/src/mirror.rs (`wanted`) for the cases mirror_tests.rs does not run:
# the Rust tests reach `wanted` through the mirror's fill and read only a release with no list and a list of the host's files.
# Here `wanted` is called with the text itself, so each rule of a line is asserted by the file it gives or the error text.
#
# Deviations from the Rust: the error is the text the function raises (`raises String`), compared by exact equality; the Rust
# `u64` parse is `_parse_u64`, called here as well, because the fields of a split line are never empty and so the empty text
# can only be given to it directly.
#
# Not ported: none of mirror_tests.rs is left to this file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import debug_str

from hostkeeper_daemon.mirror_index import Listed, _parse_u64, wanted
from hostkeeper_daemon.testing_mirror_push import repeat


def _main() -> List[String]:
    """The one component of the entries these tests read."""
    var out = List[String]()
    out.append("main")
    return out^


def _refused(text: String) raises -> String:
    """The error text of `wanted` for `main` and `amd64`; a list that is accepted is an error of the test."""
    try:
        _ = wanted(text, _main(), "amd64")
    except e:
        return e
    raise Error("the list was accepted")


def _no_file(line: String) -> String:
    """The error of a line that is no file of the list."""
    return "has the line " + debug_str(line) + ", which is no file of the list"


# Proves a list whose lines end in a carriage return and a line feed is read as one that ends in a line feed alone: the `SHA256:`
# field is found, each file is read with the carriage return dropped from its path, the files come in the order of their paths,
# and the field ends at the first line that does not begin with a space. Catches a carriage return kept in a path, or a field
# header that is not found because of one.
def test_a_list_with_carriage_returns_is_read_as_one_without() raises:
    var first = repeat("ab", 32)
    var second = repeat("cd", 32)
    var text = (
        "Origin: acme\r\nSHA256:\r\n "
        + second
        + " 7 main/i18n/Translation-en\r\n "
        + first
        + " 5 main/binary-amd64/Packages\r\nDate: later\r\n "
        + first
        + " 9 main/binary-amd64/Ignored\r\n"
    )
    var files = wanted(text, _main(), "amd64")
    assert_equal(len(files), 2)
    assert_true(files[0] == Listed(first, 5, "main/binary-amd64/Packages"))
    assert_true(files[1] == Listed(second, 7, "main/i18n/Translation-en"))


# Proves a digest is kept in lower case and a size may carry a leading plus: an upper-case digest is listed lower-cased and a size
# of `+7` is 7. Catches a digest compared or fetched in the case the origin wrote it, or a size that is refused for its sign.
def test_a_digest_is_lower_cased_and_a_size_may_have_a_plus() raises:
    var upper = repeat("AB", 32)
    var mixed = repeat("aB", 32)
    var text = (
        "SHA256:\n " + upper + " +7 main/binary-all/Packages\n " + mixed + " 0 main/binary-amd64/Packages\n"
    )
    var files = wanted(text, _main(), "amd64")
    assert_equal(len(files), 2)
    var lower = repeat("ab", 32)
    # In the order of the paths: `binary-all` before `binary-amd64`.
    assert_true(files[0] == Listed(lower, 7, "main/binary-all/Packages"))
    assert_true(files[1] == Listed(lower, 0, "main/binary-amd64/Packages"))


# Proves a line whose size is not a number, or whose digest is not 64 hexadecimal digits, is refused with the line quoted: a size
# of `5x`, a negative size, a size past the largest `u64`, a digest with a letter past `f`, and a line of two fields each give the
# text `has the line "...", which is no file of the list`, whether or not the file is one the host wants. Catches a list that is
# taken with a size or a digest it cannot use.
def test_a_line_with_a_bad_size_or_digest_is_refused_with_the_line() raises:
    var good = repeat("ab", 32)
    var bad_digest = repeat("g", 64)
    var lines = List[String]()
    lines.append(" " + good + " 5x main/binary-amd64/Packages")
    lines.append(" " + good + " -1 main/binary-amd64/Packages")
    lines.append(" " + good + " 18446744073709551616 main/binary-amd64/Packages")
    lines.append(" " + bad_digest + " 5 main/binary-amd64/Packages")
    lines.append(" " + bad_digest + " 5 other/Contents")
    lines.append(" " + good + " 5")
    for line in lines:
        assert_equal(_refused("SHA256:\n" + line + "\n"), _no_file(line), line)


# Proves the size of a line is read as a `u64` is: nothing is no number, a lone plus is none, a plus and digits is the number, the
# largest `u64` is read and one more digit of it overflows. Catches a parse that reads an empty size as 0 or wraps past the
# largest `u64`.
def test_a_size_is_read_as_a_u64_is_read() raises:
    assert_false(Bool(_parse_u64("")))
    assert_false(Bool(_parse_u64("+")))
    assert_false(Bool(_parse_u64("-1")))
    assert_false(Bool(_parse_u64("12a")))
    assert_false(Bool(_parse_u64("18446744073709551616")))
    assert_false(Bool(_parse_u64("99999999999999999999")))
    assert_equal(_parse_u64("+7").value(), UInt64(7))
    assert_equal(_parse_u64("007").value(), UInt64(7))
    assert_equal(_parse_u64("18446744073709551615").value(), UInt64(18446744073709551615))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
