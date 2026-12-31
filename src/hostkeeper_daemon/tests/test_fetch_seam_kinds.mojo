# =============================================================================
# test_fetch_seam_kinds.mojo -- the texts a failed `GET` of the coordinator is reported with, the io kinds a refusing sink is
# reported as, and the fetch of a daemon with no coordinator.
# =============================================================================
#
# New in the Mojo port: the Rust has no test of these texts (the `#[error(..)]` attributes of `GetError` in
# crates/hostkeeper-link/src/fetch.rs are the specification the assertions read) and no `NoFetch` (the daemon of the Rust always
# has a link), so each test asserts what the code does: the text of each variant, the text of each io kind, and that every call of
# `NoFetch` is `NotEnrolled` with the sink never given a chunk.
# Deviations from the Rust: `Limit` is `Bound` and `Got` is `Answer` (the header of fetch_seam.mojo); the `io::ErrorKind`s that
# `IoError` has no kind for (every errno of its own) are all "other error".
# Not ported: the real link's errors (`Link(LinkError)` is a text here; the link is step H18).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon.fetch_seam import Answer, Bound, ByteSink, GetError, NoFetch


struct _CountingSink(ByteSink):
    """A sink that counts the bytes it is given."""

    var seen: Int

    def __init__(out self):
        self.seen = 0

    def chunk(mut self, bytes: Span[UInt8, _]) raises IoError:
        self.seen += len(bytes)


# Proves each variant of `GetError` writes the text of the Rust Display: the path quoted as Rust's Debug quotes it, the link's text
# as it is, the status, the two lengths of a body too long, and the fixed texts. Catches a text that drifts from the one the
# mirror's callers log and the tests of the daemon compare against.
def test_each_get_error_writes_its_text() raises:
    assert_equal(String(GetError.path("/a b")), 'the path "/a b" is not a path the call sends')
    assert_equal(String(GetError.not_enrolled()), "the host has no certificate to present")
    assert_equal(String(GetError.link("the connection was refused")), "the connection was refused")
    assert_equal(String(GetError.status(503)), "the coordinator answered 503")
    assert_equal(String(GetError.too_long(11, 10)), "the body is 11 bytes, more than the 10 the call takes")
    assert_equal(String(GetError.truncated()), "the connection ended before the whole body came")
    assert_equal(String(GetError.deadline()), "the call took longer than its bound")
    assert_equal(String(GetError.sink("permission denied")), "the sink refused the body: permission denied")


# Proves a sink's `IoError` is reported as the Display of the `io::ErrorKind` it has: one text for each kind the error names, and
# "other error" for the kind that has no text of its own. Catches a kind mapped to its neighbour's text, which would send an
# operator after a full disk when the sink was refused permission.
def test_a_refusing_sink_is_reported_as_the_display_of_its_io_kind() raises:
    var kinds = List[Int]()
    var texts = List[String]()
    kinds.append(IoError.NOT_FOUND)
    texts.append("entity not found")
    kinds.append(IoError.PERMISSION_DENIED)
    texts.append("permission denied")
    kinds.append(IoError.ALREADY_EXISTS)
    texts.append("entity already exists")
    kinds.append(IoError.INVALID_INPUT)
    texts.append("invalid input parameter")
    kinds.append(IoError.INVALID_DATA)
    texts.append("invalid data")
    kinds.append(IoError.INVALID_FILENAME)
    texts.append("invalid filename")
    kinds.append(IoError.IS_A_DIRECTORY)
    texts.append("is a directory")
    kinds.append(IoError.NOT_A_DIRECTORY)
    texts.append("not a directory")
    kinds.append(IoError.OTHER)
    texts.append("other error")
    for i in range(len(kinds)):
        var made = GetError.sink_of(IoError.own(kinds[i], "ignored"))
        assert_equal(made.kind, GetError.SINK)
        assert_equal(made.text, texts[i])
        assert_equal(made, GetError.sink(texts[i]))
        assert_equal(String(made), "the sink refused the body: " + texts[i])
    assert_equal(GetError.sink_of(IoError.os(2)), GetError.sink("entity not found"))


# Proves the values of the seam compare by their parts: two errors differ in any one field, two answers in kind or length, two
# bounds in either number. Catches an equality that ignores a field, which would let a mirror test pass on the wrong error.
def test_the_values_of_the_seam_compare_by_all_their_parts() raises:
    assert_true(GetError.status(404) == GetError.status(404))
    assert_true(GetError.status(404) != GetError.status(500))
    assert_true(GetError.too_long(5, 4) != GetError.too_long(5, 3))
    assert_true(GetError.link("a") != GetError.link("b"))
    assert_true(GetError.truncated() != GetError.deadline())
    assert_true(Answer.body(3) == Answer.body(3))
    assert_true(Answer.body(3) != Answer.body(4))
    assert_true(Answer.not_found() != Answer.body(0))
    assert_true(Bound(10, 20) == Bound(10, 20))
    assert_true(Bound(10, 20) != Bound(10, 21))
    assert_true(Bound(10, 20) != Bound(11, 20))


# Proves the fetch of a daemon with no coordinator answers every call with `NotEnrolled`, whatever the path and bound, and never
# gives its sink a chunk. Catches a stand-in that answers 404 (a mirror would then read "the coordinator has no such file" for
# a host that has no coordinator).
def test_no_fetch_answers_every_call_not_enrolled_and_touches_no_sink() raises:
    var fetch = NoFetch()
    var sink = _CountingSink()
    var failed = False
    try:
        _ = fetch.get("/repositories/acme/dists/web/InRelease", Bound(100, 5), sink)
    except e:
        failed = True
        assert_equal(e, GetError.not_enrolled())
        assert_equal(String(e), "the host has no certificate to present")
    assert_true(failed, "NoFetch.get answered")
    assert_equal(sink.seen, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
