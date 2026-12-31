# =============================================================================
# test_testing_mirror_push_harness.mojo -- the failure paths of the mirror tests' harness: what its assertions say when a test
# misuses them, and how its fake coordinator ends a call whose sink refuses.
# =============================================================================
#
# The Rust helpers of crates/hostkeeper-daemon/src/mirror_tests.rs (`Origin`, the assertion macros) have no tests of their own; the
# tests of the mirror use these helpers and never meet their failure texts. Each test below misuses one helper and asserts the text
# it gives, so a harness that fails with another text (or does not fail) is seen.
#
# Not ported: none. Deviations from the Rust: the helpers raise an `Error` where the Rust panics, and `Origin.get` reports the sink's
# refusal as `GetError.sink_of`.
# =============================================================================

from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_steps._sys import IoError, join
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.fetch_seam import Bound, ByteSink, GetError
from hostkeeper_daemon.testing_mirror_push import Bench, Origin, assert_strs, bytes_of, kind_of, mode_of, must, strs
from hostkeeper_daemon_health.testing_scratch import Scratch


struct _RefusingSink(ByteSink):
    """A sink that refuses the first chunk it is given."""

    var seen: Int

    def __init__(out self):
        self.seen = 0

    def chunk(mut self, bytes: Span[UInt8, _]) raises IoError:
        self.seen += 1
        raise IoError.os(13)


# The text `assert_strs` raised for `found` against `expected`; empty when the lists are the same.
def _assertion(found: List[String], expected: List[String]) -> String:
    try:
        assert_strs(found, expected, "listing")
    except e:
        return String(e)
    return String()


# Proves `assert_strs` is silent for equal lists and, for lists that differ, says what: the sizes when they differ, else the first
# item that differs, and the whole list found. Catches an assertion that passes lists of other lengths or other items, or that
# does not say which item is wrong.
def test_assert_strs_says_how_two_lists_differ() raises:
    assert_equal(_assertion(strs("a", "b"), strs("a", "b")), "")
    assert_equal(_assertion(strs("a"), strs("a", "b")), "listing: 1 items, expected 2: [a]")
    assert_equal(_assertion(strs("a", "b"), strs("a", "c")), "listing: item 1 is b, expected c: [a, b]")


# Proves `mode_of` of a path that is not there raises that the path is not there, and of a file gives its permission bits. Catches
# a mode read of a missing path that is a bare crash, or bits of another file.
def test_mode_of_a_missing_path_says_it_is_not_there() raises:
    var scratch = Scratch.new("mirror-harness-mode")
    var missing = join(scratch.path, "absent")
    var said = String()
    try:
        _ = mode_of(missing)
    except e:
        said = String(e)
    assert_equal(said, missing + " is not there")
    assert_true(mode_of(scratch.path) > 0, "the scratch directory has permission bits")


# Proves `kind_of` of a call that ended well raises that it succeeded, and `must` of a call that failed raises the text of the
# mirror's error. Catches a helper that reads a kind off a success, or hides what failed.
def test_kind_of_a_success_and_must_of_a_failure_say_so() raises:
    var bench = Bench.new("mirror-harness-kind")
    var failed = bench.index()
    assert_true(Bool(failed), "an origin with nothing published gave an index")
    var wanted = String(failed.value())
    var said = String()
    try:
        must(failed)
    except e:
        said = String(e)
    assert_equal(said, wanted)
    assert_true(kind_of(failed) == failed.value().kind, "kind_of reads the kind of the error")
    var ended_well = String()
    try:
        _ = kind_of(Optional[MirrorError]())
    except e:
        ended_well = String(e)
    assert_equal(ended_well, "the call succeeded")


# Proves a body the sink refuses ends the fake coordinator's call with the sink's refusal (the Display of its kind) after the first
# chunk, and nothing more is sent. Catches a fake that goes on with the body after the sink said no, or loses the kind.
def test_a_sink_that_refuses_a_chunk_ends_the_origins_call() raises:
    var origin = Origin()
    origin.body("/file", bytes_of("more than seven bytes"))
    var sink = _RefusingSink()
    var refused = Optional[GetError]()
    try:
        _ = origin.get("/file", Bound(UInt64(100), UInt64(10)), sink)
    except e:
        refused = Optional[GetError](e.copy())
    assert_true(Bool(refused), "the call ended well though the sink refused")
    assert_equal(refused.value(), GetError.sink_of(IoError.os(13)))
    assert_equal(sink.seen, 1)
    assert_equal(origin.paths(), strs("/file"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
