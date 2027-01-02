# =============================================================================
# test_sweep.mojo -- the console's sweep on the coordinator's clock, its drain at the stop and its start line: each tells the
# streams it must to stop with their code (sweep.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/sweep_tests.rs): idle_and_total_timers_close_a_session,
# a_revoked_operator_loses_its_stream, a_stream_attached_with_a_session_lives_and_dies_with_that_session,
# a_console_in_use_keeps_its_browsers_sign_in_alive, the_sweep_ends_an_unattached_session_at_its_window,
# the_drain_closes_every_stream_and_cleans_up, a_drain_that_runs_out_of_grace_returns,
# the_start_line_is_written_with_console_files_only.
#
# Differences from the Rust: the sweep and the drain are tested at the table: a session is attached and given a stream's live entry
# (`attach_live`), and what is asserted is the stop the sweep or the drain asks of it (its close and who asked); the close frame,
# the clean-up and the close line that follow are the stream's and are asserted in test_stream.mojo. Not ported:
# the_console_part_of_a_stop_returns_or_answers_the_listeners_failure and the_sweep_runs_on_its_tick, which run a `select` of
# futures and a tokio interval; the lane that calls `console_sweep` every `SWEEP_EVERY_SECS` and `console_drain` until it answers
# True is the lane's (step H14) and is tested there.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.close import Close
from hostkeeper_console.session import Bounds, Sessions

from hostkeeper_coordinator_fleet.credential import Credential

from hostkeeper_coordinator_console.console import NANOS
from hostkeeper_coordinator_console.files import ConsoleFiles
from hostkeeper_coordinator_console.sweep import console_drain, console_started, console_sweep
from hostkeeper_coordinator_console.testing import FakeCredentials, Fixture, MAC, NODE, attach_live, line


def _stop_close(f: Fixture, host: String) -> Int:
    """The code of the close the table's stream of `host` was told, -1 when it was told none."""
    var at = f.console.table.index_of(host)
    var stop = f.console.table.live[at].stopped()
    if not stop:
        return -1
    return stop.value().close.code()


def _stop_by(f: Fixture, host: String) -> String:
    var at = f.console.table.index_of(host)
    return f.console.table.live[at].stopped().value().by.name


# Proves: a stream idle for the idle limit is told to stop with `idle` (code 4005) and one open for the total limit with
# `total_limit` (4006), by the coordinator; bytes moved since the last pass restart the idle clock, a second before the limit is
# not yet a limit.
# Catches: an idle clock that the stream's bytes do not restart, limits that are off by a second, and a stop under the operator's name.
def test_idle_and_total_timers_close_a_session() raises:
    var f = Fixture("sweep-idle")
    f.console.table.sessions = Sessions(Bounds(8, 30 * NANOS, 100 * NANOS, 1000 * NANOS))
    var credentials = FakeCredentials()
    f.rig.at(2000)
    var moved = attach_live(f, "alice", String(MAC), Credential.token())
    f.rig.at(2060)
    moved.add_to_device(1)
    console_sweep(f.console, f.rig.c, credentials)
    f.rig.at(2159)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), -1)
    moved.add_to_browser(10)
    f.rig.at(2160)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), -1)
    f.rig.at(2259)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), -1)
    f.rig.at(2260)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), Close.IDLE.code())
    assert_equal(_stop_by(f, MAC), "coordinator")

    var g = Fixture("sweep-total")
    g.console.table.sessions = Sessions(Bounds(8, 30 * NANOS, 100 * NANOS, 1000 * NANOS))
    g.rig.at(2000)
    var busy = attach_live(g, "alice", String(MAC), Credential.token())
    for at in range(2050, 3000, 50):
        g.rig.at(at)
        busy.add_to_browser(1)
        console_sweep(g.console, g.rig.c, credentials)
        assert_equal(_stop_close(g, MAC), -1)
    g.rig.at(3000)
    console_sweep(g.console, g.rig.c, credentials)
    assert_equal(_stop_close(g, MAC), Close.TOTAL_LIMIT.code())


# Proves: an operator whose credential no longer holds has its stream told to stop with `token_revoked` (4008), and so has one
# the operators file no longer names after a reload; the others are left.
# Catches: a stream that outlives the token of the operator who opened it, and a revocation that stops everyone's.
def test_a_revoked_operator_loses_its_stream() raises:
    var f = Fixture("sweep-revoked")
    var credentials = FakeCredentials()
    _ = attach_live(f, "alice", String(NODE), Credential.token())
    _ = attach_live(f, "bob", String(MAC), Credential.token())
    credentials.revoke("alice")
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, NODE), Close.TOKEN_REVOKED.code())
    assert_equal(_stop_close(f, MAC), -1)
    assert_equal(_stop_by(f, NODE), "coordinator")
    _ = write_only_alice(f)
    f.console.files.reload()
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), Close.TOKEN_REVOKED.code())


def write_only_alice(f: Fixture) raises -> String:
    return f.dir.put_text("console-operators.toml", String('[[operator]]\nname = "alice"\n'), 0o644)


# Proves: a stream attached with a login session touches that session when it moved bytes (and only then), and is told to stop
# with `token_revoked` when the session is gone.
# Catches: a console in use whose sign-in idles out under it, and a stream that outlives the sign-out.
def test_a_stream_attached_with_a_session_lives_and_dies_with_that_session() raises:
    var f = Fixture("sweep-session")
    var credentials = FakeCredentials()
    f.console.table.sessions = Sessions(Bounds(8, 30 * NANOS, 86400 * NANOS, 86400 * NANOS))
    var moved = attach_live(f, "alice", String(MAC), Credential.session("key-1"))
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(len(credentials.touched()), 0)
    moved.add_to_device(3)
    console_sweep(f.console, f.rig.c, credentials)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(len(credentials.touched()), 1)
    assert_equal(credentials.touched()[0], "key-1")
    assert_equal(_stop_close(f, MAC), -1)
    credentials.revoke("alice")
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(_stop_close(f, MAC), Close.TOKEN_REVOKED.code())


# Proves: the sweep ends an unattached session at its window with a `console_close` line of the coordinator saying `not_attached`.
# Catches: an unattached session that only the next call of an operator would end.
def test_the_sweep_ends_an_unattached_session_at_its_window() raises:
    var f = Fixture("sweep-unattached")
    var credentials = FakeCredentials()
    from hostkeeper_coordinator_console.sessions import console_open
    from hostkeeper_proto.console import OpenConsoleRequest
    from hostkeeper_coordinator_console.testing import caller
    _ = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(NODE), "x"))
    f.rig.at(2030)
    console_sweep(f.console, f.rig.c, credentials)
    assert_equal(len(f.console.table.sessions), 0)
    var lines = f.lines()
    assert_true("coordinator | console_close" in lines[len(lines) - 1])
    assert_true("cause=not_attached;" in lines[len(lines) - 1])


# Proves: the drain tells each live stream to stop with `coordinator_stopping` (4010) and says whether any is left, and a drain of
# a table with none answers at once; a stream that does not clean up leaves the drain saying no (the lane stops after its grace).
# Catches: a drain that waits for nothing, and one that returns while a stream is still live.
def test_the_drain_closes_every_stream_and_cleans_up() raises:
    var f = Fixture("sweep-drain")
    assert_true(console_drain(f.console))
    _ = attach_live(f, "alice", String(NODE), Credential.token())
    _ = attach_live(f, "bob", String(MAC), Credential.token())
    assert_false(console_drain(f.console))
    assert_equal(_stop_close(f, NODE), Close.COORDINATOR_STOPPING.code())
    assert_equal(_stop_close(f, MAC), Close.COORDINATOR_STOPPING.code())
    assert_equal(_stop_by(f, NODE), "coordinator")
    f.console.table.remove(String(NODE))
    assert_false(console_drain(f.console))
    f.console.table.remove(String(MAC))
    assert_true(console_drain(f.console))


# Proves: the start line is written with console files and only then, by the coordinator, with no node.
# Catches: a start line from a coordinator that has no console, and a line that names a host.
def test_the_start_line_is_written_with_console_files_only() raises:
    var f = Fixture("sweep-start")
    console_started(f.console, f.rig.c)
    var lines = f.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], line("coordinator", "console_coordinator_start", "", "every console session open before this start ended"))
    var bare = Fixture("sweep-start-bare")
    bare.console.files = ConsoleFiles()
    console_started(bare.console, bare.rig.c)
    assert_equal(len(bare.lines()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
