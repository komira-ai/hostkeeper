# =============================================================================
# test_streams_descriptor.mojo -- the streams of the command line: a stream of a descriptor keeps no text, a write to a descriptor
# that cannot be written is dropped, and a buffer stream keeps what its copies write.
# =============================================================================
#
# No Rust counterpart: the Rust functions of the command line (crates/hostkeeper-daemon/src/local.rs and
# crates/hostkeeper-daemon/src/cli.rs) take `&mut dyn Write` and print with `eprintln!`, and a stream is the Mojo handle that stands
# for either. The tests of the command line read the buffers (ported throughout); these tests call the streams on their own.
#
# Deviations from the Rust: `put` drops a write error, as the Rust code does (`drop(writeln!(..))`).
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.streams import Stream, Streams


# Proves a stream of a descriptor holds no text to read back, and that a write to a descriptor that is not open is dropped without
# an error. Catches a descriptor stream that answers text it was never given, or one whose failed write raises.
def test_a_descriptor_stream_keeps_no_text_and_drops_a_failed_write() raises:
    var closed = Stream.fd(Int32(-1))
    closed.put("never seen\n")
    assert_equal(closed.text(), "")
    assert_equal(closed.kind, Stream.FD)
    assert_equal(Int(closed.descriptor), -1)


# Proves the process's own streams are the descriptors 1 and 2, and the captured streams are two buffers that do not share their
# text. Catches an output stream that is standard error, or two buffers that are one.
def test_the_process_streams_are_the_descriptors_and_the_captured_ones_are_two_buffers() raises:
    var process = Streams.process()
    assert_equal(process.out.kind, Stream.FD)
    assert_equal(Int(process.out.descriptor), 1)
    assert_equal(Int(process.err.descriptor), 2)
    assert_equal(process.out.text(), "")
    var captured = Streams.captured()
    captured.out.put("out\n")
    captured.err.put("err\n")
    assert_equal(captured.out.text(), "out\n")
    assert_equal(captured.err.text(), "err\n")


# Proves a copy of a buffer stream shares the text of the stream it was copied from, in the order written. Catches a copy that
# starts a text of its own, so that what a command wrote is not what the test reads.
def test_the_copies_of_a_buffer_stream_share_its_text() raises:
    var stream = Stream.buffer()
    var copy = stream.copy()
    stream.put("one\n")
    copy.put("two\n")
    assert_equal(stream.text(), "one\ntwo\n")
    assert_equal(copy.text(), "one\ntwo\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
