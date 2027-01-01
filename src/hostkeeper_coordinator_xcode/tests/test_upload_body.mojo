# =============================================================================
# test_upload_body.mojo -- `StreamedBody`: komira's request body read as frames for the upload handlers (upload_body.mojo)
# =============================================================================
#
# New (no Rust test: hyper's `Body` is the Rust's own frame source): `a_streamed_body_gives_its_bytes_in_frames_and_then_ends` and
# `a_streamed_body_cut_short_raises_body_failed`.
# Not ported: the reader's making from a connection, and trailers (step H11's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_server.request_body import RequestBodyReader

from hostkeeper_coordinator_xcode.upload_body import BodyFailed, FRAME_BYTES, StreamedBody


# Proves: a body of 70 000 bytes that the reader holds whole is given as frames of at most `FRAME_BYTES` that join to the bytes, and
# then as none; a body of no bytes is none at once.
# Catches: a frame that is the whole body, one that repeats or loses bytes at the frame edge, and an end that is never reported.
def test_a_streamed_body_gives_its_bytes_in_frames_and_then_ends() raises:
    var seed = List[UInt8]()
    for n in range(70_000):
        seed.append(UInt8(n % 251))
    var body = StreamedBody(RequestBodyReader._with_length(-1, seed.copy(), 70_000, 100))
    var got = List[UInt8]()
    var frames = 0
    while True:
        var frame = body.next()
        if not frame:
            break
        assert_true(len(frame.value()) > 0 and len(frame.value()) <= FRAME_BYTES)
        got.extend(frame.take())
        frames += 1
    assert_equal(len(got), 70_000)
    for n in range(70_000):
        assert_equal(got[n], UInt8(n % 251))
    assert_equal(frames, 2)
    assert_false(Bool(body.next()))

    var empty = StreamedBody(RequestBodyReader._with_length(-1, List[UInt8](), 0, 100))
    assert_false(Bool(empty.next()))


# Proves: a body that promises more bytes than the connection gave raises `BodyFailed` after the bytes there were.
# Catches: a cut-off body taken as complete.
def test_a_streamed_body_cut_short_raises_body_failed() raises:
    var seed = List[UInt8]()
    for n in range(10):
        seed.append(UInt8(n))
    var body = StreamedBody(RequestBodyReader._with_length(-1, seed^, 20, 0))
    var first = body.next()
    assert_equal(len(first.value()), 10)
    var failed = False
    try:
        _ = body.next()
    except why:
        failed = why.why.byte_length() > 0
    assert_true(failed)


# Proves: a body that failed writes as `the request body failed: ` and the reason the reader gave, and two failures are the same when
# their reasons are.
# Catches: a failure logged without its reason, or two different reasons taken as one.
def test_a_failed_body_says_why_and_compares_by_its_reason() raises:
    var failed = BodyFailed("the client went away")
    assert_equal(String(failed), "the request body failed: the client went away")
    assert_true(failed == BodyFailed("the client went away"))
    assert_true(failed != BodyFailed("no byte came within the wait"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
