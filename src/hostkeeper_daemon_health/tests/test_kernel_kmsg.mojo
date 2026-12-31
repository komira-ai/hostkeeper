# =============================================================================
# test_kernel_kmsg.mojo -- the reading of `/dev/kmsg`: records cut across reads, the end of a call, the errors of a read, and the
# device kept open from one read to the next.
# =============================================================================
#
# The port of the `read_records` and `DevKmsg` tests of crates/hostkeeper-daemon/src/kernel_sources_tests.rs (of its 28 tests):
# a_record_cut_across_two_reads_is_completed_by_the_second, a_record_cut_at_the_end_of_a_call_is_kept_for_the_next_call,
# would_block_the_end_of_a_file_and_the_max_bound_end_the_call,
# broken_pipe_and_interrupted_reads_are_passed_over_and_another_error_is_returned, a_dev_kmsg_read_goes_on_from_the_last and
# a_dev_kmsg_that_is_missing_is_an_error_until_it_is_there.
# Its a_poll_with_no_dev_kmsg_says_the_journal_source_is_unreadable is in test_kernel_sources_log.mojo.
#
# Added here (the Rust has no test of them): a_record_cut_before_its_first_newline_waits_for_it,
# a_device_that_fails_midway_keeps_the_bytes_of_a_cut_record, and the_device_is_not_a_link.
# Not ported: none.
#
# Where the Mojo differs from the Rust: an error is told by its errno (`EAGAIN` for `WouldBlock`, `EPIPE` for `BrokenPipe`,
# `EINTR` for `Interrupted`, `EACCES` for `PermissionDenied`). The file a `DevKmsg` reads is appended to by `sh`
# (`testing_kernel_host.append`), the Mojo libraries having no working call that appends.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError, symlink

from hostkeeper_daemon_health.kernel_kmsg import DevKmsg, read_records
from hostkeeper_daemon_health.kernel_log import KmsgRecord
from hostkeeper_daemon_health.testing_kernel import assert_kmsgs, bytes_of, kmsg
from hostkeeper_daemon_health.testing_kernel_host import Chunks, EACCES, EAGAIN, EINTR, EPIPE, append, put
from hostkeeper_daemon_health.testing_scratch import Scratch


def _drain(mut reader: Chunks, max: Int) raises IoError -> List[KmsgRecord]:
    """The records `reader` gives with no bytes kept before."""
    var partial = List[UInt8]()
    return read_records(reader, partial, max)


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves a record cut across two reads is completed by the second, in one call. Catches a cut record that is dropped.
def test_a_record_cut_across_two_reads_is_completed_by_the_second() raises:
    var reader = Chunks()
    reader.ok("6,1,10,-;one\n6,2,20,-;tw")
    reader.ok("o\n")
    var partial = List[UInt8]()
    var records = read_records(reader, partial, 10)
    assert_kmsgs(records, kmsg(1, 10, "one"), kmsg(2, 20, "two"))
    assert_equal(len(partial), 0)


# Proves the cut end of a call stays in `partial` and is completed by the next call. Catches a cut end lost between two calls.
def test_a_record_cut_at_the_end_of_a_call_is_kept_for_the_next_call() raises:
    var partial = List[UInt8]()
    var first = Chunks()
    first.ok("6,1,10,-;one\n6,2,20,-;tw")
    first.fail(EAGAIN)
    assert_kmsgs(read_records(first, partial, 10), kmsg(1, 10, "one"))
    assert_equal(_text(partial), "6,2,20,-;tw")
    var second = Chunks()
    second.ok("o\n")
    assert_kmsgs(read_records(second, partial, 10), kmsg(2, 20, "two"))


# Proves `WouldBlock`, the end of a file and the max bound each end a call, the rest left over. Catches a call that reads past
# nothing-to-read, or past its bound.
def test_would_block_the_end_of_a_file_and_the_max_bound_end_the_call() raises:
    var blocked = Chunks()
    blocked.ok("6,1,1,-;a\n")
    blocked.fail(EAGAIN)
    blocked.ok("6,2,2,-;b\n")
    assert_kmsgs(_drain(blocked, 10), kmsg(1, 1, "a"))
    assert_equal(blocked.left(), 1)

    var eof = Chunks()
    eof.ok("6,1,1,-;a\n")
    eof.ok("")
    eof.ok("6,2,2,-;b\n")
    assert_kmsgs(_drain(eof, 10), kmsg(1, 1, "a"))
    assert_equal(eof.left(), 1)

    var five = Chunks()
    for _ in range(5):
        five.ok("6,1,1,-;a\n")
    assert_equal(len(_drain(five, 2)), 2)
    assert_equal(five.left(), 3)

    var burst = Chunks()
    burst.ok("6,1,1,-;a\n6,2,2,-;b\n6,3,3,-;c\n")
    burst.ok("6,4,4,-;d\n")
    var records = _drain(burst, 2)
    assert_equal(len(records), 3)
    assert_equal(burst.left(), 1)


# Proves `BrokenPipe` and `Interrupted` reads are passed over and another error is returned. Catches a record lost to the
# kernel's overwrite, or a permission error that is passed over as if it were nothing.
def test_broken_pipe_and_interrupted_reads_are_passed_over_and_another_error_is_returned() raises:
    var passed = Chunks()
    passed.fail(EPIPE)
    passed.ok("6,1,1,-;a\n")
    passed.fail(EINTR)
    passed.ok("6,2,2,-;b\n")
    assert_kmsgs(_drain(passed, 10), kmsg(1, 1, "a"), kmsg(2, 2, "b"))

    var denied = Chunks()
    denied.ok("6,1,1,-;a\n")
    denied.fail(EACCES)
    var raised = False
    try:
        _ = _drain(denied, 10)
    except e:
        raised = True
        assert_equal(e, IoError.os(EACCES))
    assert_true(raised)


# Proves bytes with no newline yet are kept, and give a record once the newline comes. Catches a record read before its end.
def test_a_record_cut_before_its_first_newline_waits_for_it() raises:
    var partial = List[UInt8]()
    var first = Chunks()
    first.ok("6,1,1,-;ab")
    assert_equal(len(read_records(first, partial, 10)), 0)
    assert_equal(_text(partial), "6,1,1,-;ab")
    var second = Chunks()
    second.ok("cd\n")
    assert_kmsgs(read_records(second, partial, 10), kmsg(1, 1, "abcd"))
    assert_equal(len(partial), 0)


# Proves a read goes on from the last: all records, then none, then only the appended ones. Catches a device opened again at each
# read, which would give the records again.
def test_a_dev_kmsg_read_goes_on_from_the_last() raises:
    var dir = Scratch.new("kernel-devkmsg")
    put(dir, "kmsg", "6,1,10,-;one\n6,2,20,-;two\n")
    var path = dir.join("kmsg")
    var device = DevKmsg.at(path)
    assert_kmsgs(device.read(100), kmsg(1, 10, "one"), kmsg(2, 20, "two"))
    assert_equal(len(device.read(100)), 0)
    append(path, "6,3,30,-;three\n")
    assert_kmsgs(device.read(100), kmsg(3, 30, "three"))
    assert_true(dir.path.byte_length() > 0)


# Proves a device that is not there is an error, and is opened again at the next read. Catches a missing device remembered as
# missing.
def test_a_dev_kmsg_that_is_missing_is_an_error_until_it_is_there() raises:
    var dir = Scratch.new("kernel-devkmsg-missing")
    var path = dir.join("kmsg")
    var device = DevKmsg.at(path)
    var raised = False
    try:
        _ = device.read(10)
    except e:
        raised = True
        assert_equal(e.kind, IoError.NOT_FOUND)
    assert_true(raised)
    put(dir, "kmsg", "6,1,10,-;one\n")
    assert_kmsgs(device.read(10), kmsg(1, 10, "one"))
    assert_true(dir.path.byte_length() > 0)


# Proves a cut record is kept by the device from one read to the next. Catches a cut record lost between two reads of the device.
def test_a_device_that_fails_midway_keeps_the_bytes_of_a_cut_record() raises:
    var dir = Scratch.new("kernel-devkmsg-cut")
    put(dir, "kmsg", "6,1,10,-;one\n6,2,20,-;tw")
    var path = dir.join("kmsg")
    var device = DevKmsg.at(path)
    assert_kmsgs(device.read(100), kmsg(1, 10, "one"))
    append(path, "o\n")
    assert_kmsgs(device.read(100), kmsg(2, 20, "two"))
    assert_true(dir.path.byte_length() > 0)


# Proves a device that is a link is refused, never followed. Catches a `/dev/kmsg` swapped for a link to another file.
def test_the_device_is_not_a_link() raises:
    var dir = Scratch.new("kernel-devkmsg-link")
    put(dir, "real", "6,1,10,-;one\n")
    symlink(dir.join("real"), dir.join("kmsg"))
    var device = DevKmsg.at(dir.join("kmsg"))
    var raised = False
    try:
        _ = device.read(10)
    except:
        raised = True
    assert_true(raised)
    assert_true(dir.path.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
