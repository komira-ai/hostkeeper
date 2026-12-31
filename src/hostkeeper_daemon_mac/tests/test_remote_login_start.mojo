# =============================================================================
# test_remote_login_start.mojo -- the probe's start on a thread of its own on a Mac alone, the slot the heartbeats read it from,
# and the real reader of `pmset -g log`.
# =============================================================================
#
# The port of the_probe_starts_on_a_mac_alone_and_its_slot_fills_when_it_is_done and
# the_host_start_gives_no_source_on_a_host_that_is_not_a_mac of crates/hostkeeper-daemon/tests/remote_login_probe.rs, and new tests of
# `HostLines` (the Rust's `LineProcess` has none in the Rust crate: it is run against `pmset` on a Mac).
#
# Deviations from the Rust: whether the slot is still empty while the probe runs is not asserted (it would need a program that
# waits, and no test waits); the reader's tests run small shell scripts of the scratch directory, and a deadline of 0 is judged at
# the first look, so the script that never ends by itself is always killed whatever the speed of the host.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.fakes import FakeClock
from hostkeeper_link.probe import RemoteLoginProbe
from hostkeeper_observe.fake_io import FakeConnect
from hostkeeper_steps._sys import chmod, join, remove_tree, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_mac.remote_login_probe import (
    HostLines,
    ProbeSlot,
    at_host_start,
    run,
    start,
)
from hostkeeper_daemon_mac.testing_probe import Fakes, places_under

comptime STARTED: UInt64 = 1_700_000_000


def _words(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _script(dir: String, name: String, body: String) raises -> String:
    """A script `name` of `dir` running `body` under /bin/sh, mode 0700."""
    write_atomic(dir, name, ("#!/bin/sh\n" + body + "\n").as_bytes())
    var path = join(dir, name)
    chmod(path, 448)
    return path


# Proves a host that is not a Mac starts no probe and never calls any program, and a Mac starts one on a thread of its own whose
# result, once it is joined, is in the slot exactly as `run` gives it, for every read after. Catches a probe run on a host that
# is not a Mac, and a result that is lost or changed on the way to the slot.
def test_the_probe_starts_on_a_mac_alone_and_its_slot_fills_when_it_is_done() raises:
    var dir = scratch(test_tmpdir(), "probe-start")
    var places = places_under(dir, 2222)
    var fakes = Fakes()
    var refused = FakeConnect()
    var off = start(False, fakes.tools(), places.copy(), refused.copy(), FakeClock(STARTED, 5))
    assert_false(Bool(off))
    assert_equal(len(fakes.systemsetup.calls()), 0)
    assert_equal(len(fakes.pmset_log.calls()), 0)
    assert_equal(len(refused.connected()), 0)

    var expected = run(Fakes().tools(), places, FakeConnect(), FakeClock(STARTED, 5))
    var started = start(True, fakes.tools(), places.copy(), refused.copy(), FakeClock(STARTED, 5))
    assert_true(Bool(started))
    var slot = started.value().slot.copy()
    started.take().join()
    var got = slot.remote_login_probe()
    assert_true(Bool(got))
    assert_equal(got.value().started_unix, STARTED)
    assert_equal(len(got.value().steps), 21)
    assert_equal(got.value().steps[0].error, expected.steps[0].error)
    assert_equal(len(fakes.systemsetup.calls()), 4)
    assert_equal(len(refused.connected()), 2)
    assert_true(slot.remote_login_probe().value() == got.value())
    remove_tree(dir)


# Proves a slot is empty until a probe is put in it and keeps the first it was given. Catches a slot that reports a probe before
# there is one, and a later probe that replaces the one already reported.
def test_a_slot_is_empty_until_filled_and_keeps_the_first_probe() raises:
    var slot = ProbeSlot()
    assert_false(Bool(slot.remote_login_probe()))
    var copy = slot.copy()
    slot.put(RemoteLoginProbe(1))
    copy.put(RemoteLoginProbe(2))
    assert_equal(copy.remote_login_probe().value().started_unix, 1)
    assert_equal(slot.remote_login_probe().value().started_unix, 1)


# Proves the host start gives no source on a host that is not a Mac, and does not start any thread or program. Catches a probe
# started where there is no Remote Login to probe.
def test_the_host_start_gives_no_source_on_a_host_that_is_not_a_mac() raises:
    assert_false(Bool(at_host_start(False, "/usr/local/bin/hostkeeper")))


# Proves the reader of a long log hands over, in order, the lines that the power log's step keeps and nothing else, and gives the
# program's exit code, none for a program ended by a signal. Catches a line of another kind held in memory, lines out of order and a
# signal read as an exit.
def test_the_line_reader_keeps_the_sleep_and_wake_lines_in_order_and_gives_the_exit_code() raises:
    var dir = scratch(test_tmpdir(), "probe-lines")
    var path = _script(
        dir,
        "log",
        "echo 'Time stamp  Domain  Message'\n"
        "echo '2026-11-16 04:57:12 -0800 Sleep               \tEntering Sleep state'\n"
        "echo '2026-11-16 05:13:40 -0800 DarkWake            \tDarkWake from Deep Idle'\n"
        "echo '2026-11-16 07:02:10 -0800 Wake                \tWake from Deep Idle'\n"
        "echo '2026-11-16 07:03:10 -0800 Assertions          \tPID 1'\n"
        "exit 3",
    )
    var lines = List[String]()
    var code = HostLines(path, 60_000).run_lines(_words("-g", "log"), lines)
    assert_equal(code.value(), 3)
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "2026-11-16 04:57:12 -0800 Sleep               \tEntering Sleep state")
    assert_equal(lines[1], "2026-11-16 07:02:10 -0800 Wake                \tWake from Deep Idle")
    var killed = _script(dir, "killed", "kill -9 $$")
    var none = HostLines(killed, 60_000).run_lines(List[String](), lines)
    assert_false(Bool(none))
    assert_equal(len(lines), 2)
    assert_equal(HostLines(path, 60_000).program(), path)
    remove_tree(dir)


# Proves the reader's failures: a program that does not exist is the spawn failure, a program past its deadline is "killed after N
# seconds" (the deadline 0 is judged at the first look), and an output that reaches its bound is refused naming the bound, not
# read from its start. Catches a hung `pmset` that holds the probe, and a half log read as the whole.
def test_the_line_reader_names_a_program_that_cannot_run_one_that_is_late_and_an_output_too_long() raises:
    var dir = scratch(test_tmpdir(), "probe-lines-fail")
    var lines = List[String]()
    var said = String()
    try:
        _ = HostLines(join(dir, "missing"), 60_000).run_lines(List[String](), lines)
    except e:
        said = e
    assert_true(said != "")
    var forever = _script(dir, "forever", "sleep 600")
    var late = String()
    try:
        _ = HostLines(forever, 0).run_lines(List[String](), lines)
    except e:
        late = e
    assert_equal(late, "killed after 0 seconds")
    var chatty = _script(dir, "chatty", "yes 2026-11-16-long-line | head -c 5000")
    var long = String()
    try:
        _ = HostLines.bounded(chatty, 60_000, 100).run_lines(List[String](), lines)
    except e:
        long = e
    assert_equal(long, "the output was longer than 100 bytes")
    assert_equal(len(lines), 0)
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
