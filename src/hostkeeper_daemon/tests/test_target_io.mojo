# =============================================================================
# test_target_io.mojo -- what `target.json` does when its file is not what a stage wrote: text that is not UTF-8, a read that fails
# after the file was seen, text over the size limit, and a file that cannot be made read-only.
# =============================================================================
#
# The port of the refusal arms of crates/hostkeeper-daemon/src/target.rs's `read` and `write`, which the tests of target_tests.rs
# (a_target_json_that_is_not_an_entry_is_invalid, a_target_json_over_the_size_limit_is_refused_by_size,
# a_target_json_that_cannot_be_read_is_an_io_error) reach with a file; test_target_unit.mojo has those. These tests reach the arms
# a file on a quiet scratch directory cannot: the failure mapping and the length check of the bytes read are the functions
# `read_failed` and `entry_of_text`, and the mode call is `set_read_only`.
#
# Not ported: none. Deviation: the Rust reads at most one byte over the limit, so its second size check is the read itself; here the
# size seen before the read and the length of the text read are two checks, the second `entry_of_text`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.target import (
    MAX_TARGET_BYTES,
    TARGET_FILE,
    TargetError,
    entry_of_text,
    read,
    read_failed,
    set_read_only,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import IoError, join, write_private

comptime _NOT_AN_ENTRY = "target.json is not an entry: "


# The error `read_failed` raises for `error`; the test fails when it returns.
def _refused(error: IoError) raises -> TargetError:
    try:
        _ = read_failed(error)
    except e:
        return e.copy()
    raise Error("read_failed did not raise")


# The error `entry_of_text` raises for `text`; the test fails when it returns an entry.
def _not_an_entry(text: String) raises -> TargetError:
    try:
        _ = entry_of_text(text)
    except e:
        return e.copy()
    raise Error("entry_of_text took the text")


# `MAX_TARGET_BYTES` letters x, which is 2 to the power of 20 of them.
def _letters() -> String:
    var text = String("x")
    for _ in range(20):
        text += text.copy()
    return text^


# Whether a read that failed with `error` after the file was seen is taken for no entry.
def _is_no_entry(error: IoError) raises -> Bool:
    try:
        return not Bool(read_failed(error))
    except e:
        raise Error(String(e))


# Proves a `target.json` that is not UTF-8 is `INVALID` with the text of the failed decoding, not an I/O error and not no entry:
# `target.json is not an entry: stream did not contain valid UTF-8`. Catches a read that takes a file of other bytes for an I/O
# fault (the stage would be retried for ever) or for none.
def test_a_target_json_that_is_not_utf8_is_invalid() raises:
    var scratch = Scratch.new("target-not-utf8")
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    write_private(join(scratch.path, TARGET_FILE), Span(bytes))

    var caught = Optional[TargetError]()
    try:
        _ = read(scratch.path)
    except e:
        caught = Optional[TargetError](e.copy())
    assert_true(Bool(caught), msg="the file was taken")
    assert_equal(caught.value().kind, TargetError.INVALID)
    assert_equal(String(caught.value()), _NOT_AN_ENTRY + "stream did not contain valid UTF-8")
    assert_true(scratch.path.byte_length() > 0)


# Proves a read that fails after the file was seen is mapped as the file's kind says: a file that went away meanwhile is no entry,
# text that is not UTF-8 is `INVALID` with the failure's own text, and any other failure is an I/O error whose text starts
# `target.json: ` and carries the operating system's text. Catches a vanished file reported as a fault, or a fault reported as
# no entry (the version would be read as one a `hostkeeper-archive` left).
def test_a_read_that_fails_after_the_file_was_seen_is_mapped_by_its_kind() raises:
    assert_true(_is_no_entry(IoError.os(2)), msg="a file that went away is no entry")

    var invalid = _refused(IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8"))
    assert_equal(invalid.kind, TargetError.INVALID)
    assert_equal(String(invalid), _NOT_AN_ENTRY + "stream did not contain valid UTF-8")

    var denied = _refused(IoError.os(13))
    assert_equal(denied.kind, TargetError.IO)
    assert_equal(String(denied), "target.json: " + String(IoError.os(13)))


# Proves the text read is measured again: text of one byte over the limit is `INVALID` with `it is larger than 1048576 bytes`,
# text of exactly the limit (letters, which are no JSON) passes that check and is judged as JSON instead (so its refusal is another text). Catches a limit that
# is off by one either way, or a read of a file that grew after it was measured that takes any size.
def test_text_over_the_limit_is_refused_by_its_length_and_text_at_the_limit_is_not() raises:
    var at_limit = _letters()
    assert_equal(at_limit.byte_length(), MAX_TARGET_BYTES)
    var over = _not_an_entry(at_limit + " ")
    assert_equal(over.kind, TargetError.INVALID)
    assert_equal(String(over), _NOT_AN_ENTRY + "it is larger than 1048576 bytes")

    var judged = _not_an_entry(at_limit)
    assert_equal(judged.kind, TargetError.INVALID)
    assert_true(String(judged).startswith(_NOT_AN_ENTRY))
    assert_false(String(judged).endswith("it is larger than 1048576 bytes"), msg=String(judged))


# Proves the call that makes a new file read-only reports a descriptor that is not open as the operating system's `EBADF`
# (os error 9), and does not pass it. Catches a mode call whose failure is dropped, which would leave a stage file writable.
def test_a_descriptor_that_is_not_open_cannot_be_made_read_only() raises:
    var caught = Optional[IoError]()
    try:
        set_read_only(Int32(-1))
    except e:
        caught = Optional[IoError](e.copy())
    assert_true(Bool(caught), msg="the call passed")
    assert_true(caught.value() == IoError.os(9))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
