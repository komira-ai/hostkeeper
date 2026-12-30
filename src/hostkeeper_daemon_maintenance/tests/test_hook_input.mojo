# =============================================================================
# test_hook_input.mojo -- where the maintenance hook's parameters come from: a file, or bytes a test gives.
# =============================================================================
#
# New in the Mojo port (the Rust reads through `&mut dyn Read`: a `File`, or standard input; here the seam is `ParamsInput`, whose
# standard-input form is the daemon package's `StdinInput`): the file and in-memory sources and the word `-`.
#
# Tests:
#   test_a_file_input_gives_at_most_the_limit_of_its_bytes -- a file of 10 bytes read at limits 0, 4, 10 and 11 gives 0, 4, 10 and
#       10 bytes, the first ones. Catches a limit ignored (a file of any size read whole), or the last byte of the bound lost.
#   test_a_file_that_cannot_be_read_names_the_path_and_why -- a file that is not there and a directory both raise an error whose
#       text is "{path}: {why}", the why as the operating system words it. Catches an error that does not say which file.
#   test_a_bytes_input_gives_the_first_bytes_it_holds -- `BytesInput` gives the first `limit` bytes, all of them when fewer, none for
#       an empty input; `of_text` holds the UTF-8 bytes of the text. Catches a test source that returns more than it was asked for.
#   test_the_stdin_word_is_the_dash -- `STDIN_PARAMS` is `-`, the `--params` word that names standard input. Catches a word the
#       command line and the record's lookup disagree on.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_maintenance.hook_input import STDIN_PARAMS, BytesInput, FileInput


def _text(bytes: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(bytes))


def test_a_file_input_gives_at_most_the_limit_of_its_bytes() raises:
    var dir = scratch(test_tmpdir(), "mh-input-limit")
    var path = join(dir, "ten.txt")
    with open(path, "w") as f:
        f.write("0123456789")
    var source = FileInput(path)
    assert_equal(len(source.read_at_most(0)), 0)
    assert_equal(_text(source.read_at_most(4)), "0123")
    assert_equal(_text(source.read_at_most(10)), "0123456789")
    assert_equal(_text(source.read_at_most(11)), "0123456789")
    assert_equal(source.path, path)


def test_a_file_that_cannot_be_read_names_the_path_and_why() raises:
    var dir = scratch(test_tmpdir(), "mh-input-missing")
    var missing = join(dir, "missing.json")
    var absent = False
    try:
        _ = FileInput(missing).read_at_most(10)
    except e:
        absent = True
        assert_equal(e.message, String(missing, ": No such file or directory (os error 2)"))
    assert_true(absent)
    var directory = False
    try:
        _ = FileInput(dir).read_at_most(10)
    except e:
        directory = True
        assert_true(e.message.startswith(String(dir, ": ")))
    assert_true(directory)


def test_a_bytes_input_gives_the_first_bytes_it_holds() raises:
    var source = BytesInput.of_text("abcdef")
    assert_equal(_text(source.read_at_most(3)), "abc")
    assert_equal(_text(source.read_at_most(6)), "abcdef")
    assert_equal(_text(source.read_at_most(60)), "abcdef")
    assert_equal(len(source.read_at_most(0)), 0)
    assert_equal(len(BytesInput.of_text("").read_at_most(5)), 0)
    var bytes = List[UInt8]()
    bytes.append(UInt8(65))
    bytes.append(UInt8(66))
    assert_equal(_text(BytesInput(bytes^).read_at_most(1)), "A")
    assert_equal(len(BytesInput.of_text("é").read_at_most(5)), 2)


def test_the_stdin_word_is_the_dash() raises:
    assert_equal(String(STDIN_PARAMS), "-")
    assert_false(String(STDIN_PARAMS) == "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
