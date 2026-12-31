# =============================================================================
# test_serve_log.mojo -- the lines a run writes: the buffer a test reads while the run goes on, and the log that stamps them.
# =============================================================================
#
# Mojo-only: the Rust crate's log is a closure over a clock and a sink; its tests are the log lines every other test asserts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.serve_log import Lines, Log, system_now


def test_lines_are_kept_in_order_and_found_from_an_index() raises:
    """Proves that the lines pushed are read back in order, counted, and found by the text they hold from a start index, and
    that a text that is not there is -1. Catches a search that ignores its start, which would match a line of an earlier
    answer."""
    var lines = Lines()
    lines.push("alpha one")
    lines.push("beta")
    lines.push("alpha two")
    assert_equal(lines.count(), 3)
    assert_equal(lines.find_from("alpha", 0), 0)
    assert_equal(lines.find_from("alpha", 1), 2)
    assert_equal(lines.find_from("gamma", 0), -1)
    var all = lines.all()
    assert_equal(len(all), 3)
    assert_equal(all[1], "beta")
    assert_equal(lines.wait_for("two"), 2)
    assert_equal(lines.wait_for("alpha", 1), 2)


def test_a_wait_on_a_closed_buffer_fails_with_the_lines_so_far() raises:
    """Proves that a wait for a line that never comes ends with an error that names the line and holds the lines so far once
    the buffer is closed, and that closing is seen by every copy. Catches a test that waits out its guard on a run that
    already ended."""
    var lines = Lines()
    var other = lines.copy()
    lines.push("only")
    assert_false(other.is_closed())
    lines.close()
    assert_true(other.is_closed())
    var said = String()
    try:
        _ = other.wait_for("never")
    except e:
        said = String(e)
    assert_true("no log line with \"never\"" in said, said)
    assert_true("only" in said, said)


def test_a_log_stamps_its_lines_with_its_clock() raises:
    """Proves that a log made over a buffer and a fixed time writes each line as `<time> <text>` into the buffer, and that the
    log of the host reads the wall clock. Catches a log line without its stamp, which every other test's expected lines hold."""
    var lines = Lines()
    var log = Log.to_lines(UInt64(1_800_000_000), lines)
    assert_equal(log.stamp(), UInt64(1_800_000_000))
    log.line("hello")
    assert_equal(lines.all()[0], "1800000000 hello")
    var stamped = Log.stamped(UInt64(7))
    assert_equal(stamped.stamp(), UInt64(7))
    assert_true(system_now() > UInt64(1_700_000_000))
    var host = Log()
    assert_true(host.stamp() > UInt64(1_700_000_000))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
