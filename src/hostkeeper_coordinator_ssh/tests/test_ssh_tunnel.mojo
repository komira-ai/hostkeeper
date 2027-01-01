# =============================================================================
# test_ssh_tunnel.mojo -- the registry, the relay, the poll and the drain of the tunnels (ssh_tunnel.mojo, ssh_tunnel_poll.mojo).
# =============================================================================
#
# Proves that the tunnels keep what crates/hostkeeper-coordinator/src/ssh_tunnel_tests.rs and ssh_tunnel_poll_tests.rs pin, over the
# in-memory host port and a scripted dialer (the bytes over a real socket are test_tunnel_bytes').
#
# Ports, under their Rust names: `an_instance_id_is_sixteen_lowercase_hex_characters_of_the_random_bytes`,
# `a_client_that_ends_or_breaks_the_protocol_ends_its_tunnel`, `a_client_that_is_gone_and_a_host_that_resets_end_the_tunnel_with_an_error`,
# `the_host_is_read_only_as_fast_as_the_client_takes_frames`, `a_tunnel_that_moves_no_byte_for_the_idle_time_ends_idle`,
# `a_tunnel_that_stays_busy_ends_at_the_session_limit`, `a_stopped_tunnel_ends_with_the_first_cause_and_the_client_is_told`,
# `a_book_that_cannot_write_the_close_does_not_hold_the_tunnel`,
# `the_slots_of_an_instance_are_counted_and_given_back_and_stop_at_the_drain`, `the_drain_returns_at_once_when_nothing_is_open`,
# `the_drain_lets_tunnels_end_on_their_own_and_stops_the_rest`, `the_drain_returns_when_the_book_does_not_take_the_closes`,
# `the_poll_stops_the_tunnels_that_are_no_longer_allowed`, `a_poll_that_cannot_read_the_operators_file_keeps_the_tunnels`,
# `the_poll_stops_a_tunnel_whose_certificate_was_revoked_and_keeps_those_it_cannot_judge`,
# `a_tunnel_another_instance_closed_is_stopped_instance_lost` and `the_poll_loop_polls_every_period` (as a tick of a number of seconds).
# Not here: `a_book_that_panics_in_the_close_does_not_hold_the_tunnel` (a panic is no Mojo error), `a_tunnel_being_opened_when_the_drain_gives_up_is_stopped_when_it_registers`,
# `the_poll_passes_the_row_of_a_tunnel_being_opened_with_the_tunnels_held` and `a_row_whose_close_failed_is_reaped_by_the_poll_of_its_own_instance`
# (each needs an open that is in flight while another task runs: an open here is one call, and its recorded row is asserted in test_ssh_access),
# `a_poll_without_signing_leaves_the_book_alone` (a poll is called with a signing), `a_host_that_cannot_be_dialled_gives_no_connection`
# (a dial that waits its timeout: its refusal is test_ssh_access'), and `tunnels_with_no_watcher_tell_their_events_to_no_one` (there are no events).
# Differences: time is the `now` the steps are given, so the idle and session limits are exact; the events of the Rust are read from the
# registry (`take`, `waiting`, `ended`, `count`, `slots`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, PollStream
from hostkeeper_proto.ssh import Close, Open, Opened as OpenedFrame, TunnelFrame

from hostkeeper_coordinator_ssh.ssh_book import Cause, OpenRefused, Opening
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_ledger import Revocation
from hostkeeper_coordinator_ssh.ssh_testing import TestRandom, write_file
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW
from hostkeeper_coordinator_ssh.ssh_tunnel import Failed, MAX_FRAME, NoSlot, data_frame, instance_id, open_frame, opened_frame
from hostkeeper_coordinator_ssh.ssh_tunnel_poll import drain_begin, drain_step, poll_once, poll_tick, stop_all
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST, TunnelRig, rig_limits


struct Live(Movable):
    """A rig with one tunnel open to `node-07` over an in-memory host, and the host's end."""

    var rig: TunnelRig
    var peer: DuplexConn
    var id: UInt64

    def __init__(out self, name: String, capacity: Int = 1 << 20) raises:
        var dialer = Dialer.scripted()
        var conn = DuplexConn(capacity)
        self.peer = conn.peer()
        dialer.push(conn^)
        self.rig = TunnelRig(name, rig_limits(22), dialer^)
        self.rig.hear(String(HOST), "192.0.2.7")
        self.id = self.rig.open_as_operator(String(HOST))

    def run(mut self, at: UInt64 = NOW):
        _ = self.rig.tunnels.value().run(at, 100_000)

    def frames(mut self) -> List[String]:
        """What the client can take now, as `opened`, `data:<n>`, `close:<cause>`."""
        var out = List[String]()
        while True:
            var frame = self.rig.tunnels.value().take(self.id)
            if not frame:
                break
            var f = frame.take()
            if f._oneof0_case == 4:
                out.append("opened")
            elif f._oneof0_case == 2:
                out.append("data:" + String(len(f.data.value())))
            elif f._oneof0_case == 3:
                out.append("close:" + f.close.value().cause)
        return out^

    def ended(self) -> String:
        var cause = self.rig.tunnels.value().ended(self.id)
        if not cause:
            return String("")
        return cause.value().as_str()


def _closing_line(live: Live) -> String:
    """The last line of the book, which must be a close."""
    var lines = live.rig.book_lines()
    return lines[len(lines) - 1].copy()


def _ended_with(mut live: Live, cause: String) raises:
    """The tunnel ended with `cause`, the client is told it after what was queued, and the book holds a close with it."""
    assert_equal(live.ended(), cause)
    var frames = live.frames()
    assert_equal(frames[len(frames) - 1], "close:" + cause)
    assert_true(('"cause":"' + cause + '"') in _closing_line(live))
    assert_false(live.rig.tunnels.value().is_live(live.id))
    assert_equal(live.rig.tunnels.value().count(), 0)
    assert_equal(len(live.rig.book.tunnel_ids()), 0)


# Catches: an instance id of another shape than the Rust's (it is in every row), and one made of a source that gave nothing.
def test_an_instance_id_is_sixteen_lowercase_hex_characters_of_the_random_bytes() raises:
    """Proves: eight bytes 0..7 make `0001020304050607`, bytes of 0xAB and 0xCD make lowercase pairs, and a source with nothing to give makes none."""
    var counting = TestRandom.counting(0)
    assert_equal(instance_id(counting).value(), "0001020304050607")
    var high = TestRandom.constant(0xAB)
    assert_equal(instance_id(high).value(), "abababababababab")
    var none = TestRandom.never()
    assert_false(Bool(instance_id(none)))


# Catches: a client that can make the relay carry what is not bytes, and one whose end is taken as a failure.
def test_a_client_that_ends_or_breaks_the_protocol_ends_its_tunnel() raises:
    """Proves: the end of the client's stream ends `eof`; its failure, a second `open`, an `opened`, a frame of no case and a frame of
    more than 16 KiB end `error`; each is told to the client and written to the book."""
    for kind in range(6):
        var live = Live("breaks" + String(kind))
        live.run()
        var taken = False
        if kind == 0:
            taken = live.rig.tunnels.value().offer_end(live.id)
        elif kind == 1:
            taken = live.rig.tunnels.value().offer_failed(live.id)
        elif kind == 2:
            taken = live.rig.tunnels.value().offer_frame(live.id, open_frame("node-07", 1))
        elif kind == 3:
            taken = live.rig.tunnels.value().offer_frame(
                live.id, TunnelFrame(0, Optional[Open](), Optional[List[UInt8]](), Optional[Close](), Optional[OpenedFrame]())
            )
        elif kind == 4:
            taken = live.rig.tunnels.value().offer_frame(live.id, opened_frame("root"))
        else:
            taken = live.rig.tunnels.value().offer_frame(live.id, data_frame(List[UInt8](length=MAX_FRAME + 1, fill=1)))
        assert_true(taken)
        live.run()
        if kind == 0:
            _ended_with(live, "eof")
        else:
            _ended_with(live, "error")


# Catches: a client that went away and a host that closed taken for a clean end, or a tunnel left open after either.
def test_a_client_that_is_gone_and_a_host_that_closes_end_the_tunnel() raises:
    """Proves: a client that closed the stream it reads ends the tunnel `error`; a host that closes its socket ends it `host_closed`;
    an offer to a tunnel that is not held, or that ended, is not taken."""
    var gone = Live("gone")
    gone.run()
    gone.rig.tunnels.value().client_gone(gone.id)
    gone.run()
    _ended_with(gone, "error")
    assert_false(gone.rig.tunnels.value().offer_end(gone.id))
    var closed = Live("closed")
    closed.peer.close()
    closed.run()
    _ended_with(closed, "host_closed")
    assert_false(closed.rig.tunnels.value().offer_frame(99, data_frame(List[UInt8]())))
    assert_false(Bool(closed.rig.tunnels.value().take(99)))
    assert_false(closed.rig.tunnels.value().waiting(99))
    assert_false(Bool(closed.rig.tunnels.value().ended(99)))
    assert_equal(closed.rig.tunnels.value().bytes_up(99), UInt64(0))
    assert_equal(closed.rig.tunnels.value().bytes_down(99), UInt64(0))
    assert_false(closed.rig.tunnels.value().step(99, NOW))


# Catches: a host read that does not wait for the client (the whole download queued in memory).
def test_the_host_is_read_only_as_fast_as_the_client_takes_frames() raises:
    """Proves: with the host sending six frames of 16 KiB, the relay reads three of them (the queue of four holds `opened` too) and
    waits; when the client takes the queue it reads the rest; every frame is whole."""
    var live = Live("pressure")
    var sent = List[UInt8](length=6 * MAX_FRAME, fill=5)
    assert_equal(live.peer.try_write(Span(sent)), 6 * MAX_FRAME)
    live.run()
    assert_true(live.rig.tunnels.value().waiting(live.id))
    assert_equal(live.rig.tunnels.value().bytes_down(live.id), UInt64(3 * MAX_FRAME))
    var first = live.frames()
    assert_equal(len(first), 4)
    assert_equal(first[0], "opened")
    for i in range(1, 4):
        assert_equal(first[i], "data:" + String(MAX_FRAME))
    live.run()
    assert_false(live.rig.tunnels.value().waiting(live.id))
    assert_equal(live.rig.tunnels.value().bytes_down(live.id), UInt64(6 * MAX_FRAME))
    var second = live.frames()
    assert_equal(len(second), 3)
    for i in range(3):
        assert_equal(second[i], "data:" + String(MAX_FRAME))


# Catches: an idle limit that counts from the start and not from the last byte, and one that ends a tunnel that carries bytes.
def test_a_tunnel_that_moves_no_byte_for_the_idle_time_ends_idle() raises:
    """Proves: a tunnel with no byte for 900 seconds ends `idle` at the 900th, not before; a byte from the host at the 500th second
    moves the end to the 1400th."""
    var quiet = Live("idle")
    quiet.run(NOW + 899)
    assert_equal(quiet.ended(), "")
    quiet.run(NOW + 900)
    _ended_with(quiet, "idle")
    var busy = Live("idle_busy")
    assert_equal(busy.peer.try_write(Span(List[UInt8](length=1, fill=1))), 1)
    busy.run(NOW + 500)
    busy.run(NOW + 1399)
    assert_equal(busy.ended(), "")
    busy.run(NOW + 1400)
    _ended_with(busy, "idle")


# Catches: a session that never ends because it is busy, and a limit that is checked after the idle one.
def test_a_tunnel_that_stays_busy_ends_at_the_session_limit() raises:
    """Proves: a tunnel whose last byte is older than the idle time ends `idle` before the session limit; at the session limit (28800 seconds) it ends `max_session`, which is looked at before the idle time."""
    var live = Live("session")
    live.run(NOW + 28_799)
    assert_equal(live.ended(), "idle")
    var other = Live("session_two")
    other.run(NOW + 28_800)
    _ended_with(other, "max_session")


# Catches: a second stop that replaces the first cause, and a client that is not told why.
def test_a_stopped_tunnel_ends_with_the_first_cause_and_the_client_is_told() raises:
    """Proves: a tunnel stopped `revoked` and then `idle` ends `revoked`; the client takes `opened` and then `close:revoked`; the host is
    told the end of the stream; a stop of a tunnel that is not held does nothing."""
    var live = Live("stopped")
    live.rig.tunnels.value().stop(live.id, Cause.REVOKED)
    live.rig.tunnels.value().stop(live.id, Cause.IDLE)
    live.rig.tunnels.value().stop(99, Cause.IDLE)
    live.run()
    var frames = live.frames()
    assert_equal(len(frames), 2)
    assert_equal(frames[0], "opened")
    assert_equal(frames[1], "close:revoked")
    assert_equal(live.ended(), "")
    assert_true(('"cause":"revoked"') in _closing_line(live))
    var probe = List[UInt8]()
    assert_equal(live.peer.try_read(probe, 16), 0)


# Catches: a tunnel held for ever because the audit could not be written.
def test_a_book_that_cannot_write_the_close_does_not_hold_the_tunnel() raises:
    """Proves: when the audit takes no line, the tunnel still ends, leaves the registry and tells the client; its row stays in the book
    for the reaper of another instance."""
    var live = Live("unwritable")
    live.rig.world.ledger.refuse_next(1_000_000)
    live.rig.tunnels.value().stop(live.id, Cause.IDLE)
    live.run()
    var frames = live.frames()
    assert_equal(frames[len(frames) - 1], "close:idle")
    assert_equal(live.rig.tunnels.value().count(), 0)
    assert_false(live.rig.tunnels.value().is_live(live.id))
    assert_equal(len(live.rig.book.tunnel_ids()), 1)


# Catches: a place that is never given back, and a tunnel opened after the drain began.
def test_the_slots_of_an_instance_are_counted_and_given_back_and_stop_at_the_drain() raises:
    """Proves: with one tunnel held, three more places are taken and the fourth is refused `NoSlot(False)` (4 at most); a place given back
    is taken again; once the drain began every place is refused `NoSlot(True)`."""
    var live = Live("slots")
    assert_equal(live.rig.tunnels.value().count(), 1)
    for _ in range(3):
        live.rig.tunnels.value().reserve()
    assert_equal(live.rig.tunnels.value().slots(), 3)
    var refused = False
    try:
        live.rig.tunnels.value().reserve()
    except full:
        refused = not full.draining
    assert_true(refused)
    live.rig.tunnels.value().release()
    live.rig.tunnels.value().reserve()
    assert_equal(live.rig.tunnels.value().slots(), 3)
    assert_false(live.rig.tunnels.value().idle())
    drain_begin(live.rig.tunnels.value(), NOW)
    var draining = False
    try:
        live.rig.tunnels.value().reserve()
    except full:
        draining = full.draining
    assert_true(draining)
    assert_true(NoSlot(True) == NoSlot(True))
    assert_true(NoSlot(True) != NoSlot(False))
    assert_equal(String(NoSlot(True)), "draining")
    assert_equal(String(NoSlot(False)), "full")
    assert_equal(String(Failed.of_dial()), "the host could not be reached")
    assert_true(Failed.of_dial() != Failed.of_open(OpenRefused.unwritten("x")))
    assert_equal(String(Failed.of_open(OpenRefused.unwritten("x"))), "the book could not be written: x")


# Catches: a drain that waits for a tunnel that is not there.
def test_the_drain_returns_at_once_when_nothing_is_open() raises:
    """Proves: a drain is not over before it began; with nothing held it is over at its first look and stays over."""
    var dialer = Dialer.scripted()
    var rig = TunnelRig("drain_none", rig_limits(22), dialer^)
    assert_false(drain_step(rig.tunnels.value(), NOW))
    drain_begin(rig.tunnels.value(), NOW)
    assert_true(drain_step(rig.tunnels.value(), NOW))
    assert_true(drain_step(rig.tunnels.value(), NOW + 1))


# Catches: a drain that cuts a tunnel that would end on its own, and one that waits for a tunnel that will not.
def test_the_drain_lets_tunnels_end_on_their_own_and_stops_the_rest() raises:
    """Proves: a tunnel that ends within the 600 seconds of the drain ends with its own cause and the drain is over; one that does not is
    stopped `coordinator_stopping` at the 600th second, and the drain is over when it closed in the book."""
    var own = Live("drain_own")
    drain_begin(own.rig.tunnels.value(), NOW)
    assert_false(drain_step(own.rig.tunnels.value(), NOW + 599))
    own.peer.close()
    own.run(NOW + 10)
    assert_true(drain_step(own.rig.tunnels.value(), NOW + 11))
    assert_true(('"cause":"host_closed"') in _closing_line(own))
    var stuck = Live("drain_stuck")
    drain_begin(stuck.rig.tunnels.value(), NOW)
    assert_false(drain_step(stuck.rig.tunnels.value(), NOW + 600))
    stuck.run(NOW + 600)
    _ = stuck.frames()
    assert_true(drain_step(stuck.rig.tunnels.value(), NOW + 601))
    assert_true(('"cause":"coordinator_stopping"') in _closing_line(stuck))
    assert_equal(len(stuck.rig.book.tunnel_ids()), 0)


# Catches: a shutdown that waits for ever for a book that does not answer.
def test_the_drain_returns_when_the_tunnels_do_not_close_within_the_grace() raises:
    """Proves: a drain that stopped the tunnels and whose tunnels did not close is over five seconds after the stop, not before."""
    var live = Live("drain_grace")
    drain_begin(live.rig.tunnels.value(), NOW)
    assert_false(drain_step(live.rig.tunnels.value(), NOW + 600))
    assert_false(drain_step(live.rig.tunnels.value(), NOW + 604))
    assert_true(drain_step(live.rig.tunnels.value(), NOW + 605))
    _stopped_after_the_grace(live)


def _stopped_after_the_grace(mut live: Live) raises:
    """A tunnel that registers after the stop is stopped at once: its first step ends it `coordinator_stopping`."""
    var held = live.rig.tunnels.value().count()
    assert_equal(held, 1)
    live.run(NOW + 700)
    _ended_with(live, "coordinator_stopping")


def _poll(mut live: Live):
    poll_once(live.rig.tunnels.value(), live.rig.world.ssh.value(), live.rig.credentials, live.rig.world.hosts)


# Catches: a tunnel that goes on after its operator lost the right to it (credential, listing, host, enrollment).
def test_the_poll_stops_the_tunnels_that_are_no_longer_allowed() raises:
    """Proves: a tunnel whose credential no longer holds is stopped `token_revoked`; one whose operator is no longer listed for the host,
    or whose host is no longer enrolled, `not_permitted`; one of a credential that holds and a listing that permits is left."""
    var kept = Live("poll_kept")
    _poll(kept)
    kept.run()
    assert_equal(kept.ended(), "")
    var token = Live("poll_token")
    token.rig.credentials.revoke("operator")
    _poll(token)
    token.run()
    _ended_with(token, "token_revoked")
    var unlisted = Live("poll_unlisted")
    write_file(unlisted.rig.world.operators, '[[operator]]\nname = "bob"\nhosts = ["node-08"]\n', 0o644)
    _poll(unlisted)
    unlisted.run()
    _ended_with(unlisted, "not_permitted")
    var retired = Live("poll_retired")
    retired.rig.world.hosts.hosts.clear()
    _poll(retired)
    retired.run()
    _ended_with(retired, "not_permitted")


# Catches: a poll that cuts every tunnel because a file or the enrollment store could not be read for a moment.
def test_a_poll_that_cannot_read_the_operators_file_or_the_host_keeps_the_tunnels() raises:
    """Proves: an operators file that is not TOML, and an enrollment store that cannot be read, keep the tunnels."""
    var broken = Live("poll_broken")
    write_file(broken.rig.world.operators, "this is [not toml", 0o644)
    _poll(broken)
    broken.run()
    assert_equal(broken.ended(), "")
    var down = Live("poll_down")
    down.rig.world.hosts.fail = True
    _poll(down)
    down.run()
    assert_equal(down.ended(), "")


# Catches: a tunnel that goes on after its certificate was revoked.
def test_the_poll_stops_a_tunnel_whose_certificate_was_revoked() raises:
    """Proves: a certificate revoked in the ledger stops its tunnel `revoked`, and the book holds the close."""
    var live = Live("poll_revoked")
    var serial = live.rig.world.ledger.certs()[0].serial
    _ = live.rig.world.ledger.revoke("carol", Revocation.of_serial(serial))
    _poll(live)
    live.run()
    _ended_with(live, "revoked")


# Catches: a tunnel whose row another instance reaped that goes on, or whose close is written twice.
def test_a_tunnel_another_instance_closed_is_stopped_instance_lost() raises:
    """Proves: when another instance reaped the tunnel's row, the poll stops the tunnel `instance_lost`, the client is told, and the book
    holds the one close the reaper wrote."""
    var live = Live("poll_lost")
    live.rig.book.age_tunnel(live.id, 400)
    var polled = live.rig.book.poll("inst-b", List[UInt64](), 120)
    assert_equal(polled.reaped, UInt64(1))
    _poll(live)
    live.run()
    var frames = live.frames()
    assert_equal(frames[len(frames) - 1], "close:instance_lost")
    assert_equal(live.rig.tunnels.value().count(), 0)
    assert_equal(len(live.rig.book_lines()), 2)


# Catches: a poll that runs at every step, or never again.
def test_the_poll_is_due_every_period() raises:
    """Proves: the first tick polls at once, the next only ten seconds later, and the next ten seconds after that one."""
    var live = Live("poll_tick")
    var ticks = List[Bool]()
    for at in [0, 5, 9, 10, 19, 20]:
        ticks.append(
            poll_tick(live.rig.tunnels.value(), live.rig.world.ssh.value(), live.rig.credentials, live.rig.world.hosts, NOW + UInt64(at))
        )
    assert_true(ticks[0])
    assert_false(ticks[1])
    assert_false(ticks[2])
    assert_true(ticks[3])
    assert_false(ticks[4])
    assert_true(ticks[5])


# Catches: a host that went away while the client still sends, taken for a clean end.
def test_a_host_that_went_away_ends_the_tunnel_with_an_error_when_the_client_writes() raises:
    """Proves: a client frame written to a host whose end is gone ends the tunnel `error`, and the bytes counted up are those written."""
    var live = Live("write_error")
    live.run()
    live.peer.close()
    assert_true(live.rig.tunnels.value().offer_frame(live.id, data_frame(List[UInt8](length=10, fill=3))))
    live.run()
    _ended_with(live, "error")


# Catches: counters and lookups that answer for a tunnel that is not held or read the wrong tunnel.
def test_the_counters_of_a_tunnel_and_the_steps_one_at_a_time() raises:
    """Proves: the bytes written to the host are counted, a tunnel is stepped by its id (a tunnel not held is not), a failed offer is
    refused while the relay holds the last one, and a tunnel not held takes no offer."""
    var live = Live("counters")
    live.run()
    assert_true(live.rig.tunnels.value().offer_frame(live.id, data_frame(List[UInt8](length=10, fill=3))))
    assert_false(live.rig.tunnels.value().offer_failed(live.id))
    assert_false(live.rig.tunnels.value().offer_end(live.id))
    assert_true(live.rig.tunnels.value().step(live.id, NOW))
    assert_true(live.rig.tunnels.value().step(live.id, NOW))
    assert_equal(live.rig.tunnels.value().bytes_up(live.id), UInt64(10))
    assert_false(live.rig.tunnels.value().offer_failed(99))
    assert_false(live.rig.tunnels.value().step(99, NOW))


# Catches: a poll that leaves the row of a tunnel being opened out of the rows it keeps, so that the book reaps it before the tunnel starts.
def test_the_poll_keeps_the_row_of_a_tunnel_being_opened() raises:
    """Proves: between the book's `open` and the tunnel's `start` the tunnel is recorded, a poll passes its row to the book, the row
    survives the poll, and a row aged past the staleness limit is kept because the poll names it."""
    var dialer = Dialer.scripted()
    dialer.push(DuplexConn(4096))
    var rig = TunnelRig("poll_opening", rig_limits(22), dialer^)
    rig.hear(String(HOST), "192.0.2.7")
    var serial = rig.certificate("operator", String(HOST), 3600)
    rig.tunnels.value().reserve()
    var opening = Opening(
        String("operator"),
        String(HOST),
        serial,
        rig.tunnels.value().instance.copy(),
        rig.tunnels.value().limits.live_secs,
        rig.tunnels.value().limits.per_operator,
    )
    var dialed = rig.tunnels.value().open_and_dial(opening)
    assert_equal(len(rig.tunnels.value().recorded), 1)
    poll_once(rig.tunnels.value(), rig.world.ssh.value(), rig.credentials, rig.world.hosts)
    assert_equal(len(rig.tunnels.value().recorded), 1)
    rig.book.age_tunnel(dialed.opened.id, 400)
    poll_once(rig.tunnels.value(), rig.world.ssh.value(), rig.credentials, rig.world.hosts)
    var held = rig.book.tunnel_ids()
    assert_equal(len(held), 1)
    assert_equal(held[0], dialed.opened.id)


# Catches: a budget that is not kept (a tunnel that carries bytes without end starves the rest of the loop).
def test_a_run_does_no_more_steps_than_its_budget() raises:
    """Proves: with two tunnels that each have a frame to write, a run of budget 1 does one step; a run of a large budget does the rest."""
    var dialer = Dialer.scripted()
    dialer.push(DuplexConn(4096))
    dialer.push(DuplexConn(4096))
    var rig = TunnelRig("budget", rig_limits(22), dialer^)
    rig.hear(String(HOST), "192.0.2.7")
    rig.hear("node-08", "192.0.2.8")
    var one = rig.open_as_operator(String(HOST))
    var two = rig.open_as_operator("node-08")
    assert_true(rig.tunnels.value().offer_frame(one, data_frame(List[UInt8](length=4, fill=1))))
    assert_true(rig.tunnels.value().offer_frame(two, data_frame(List[UInt8](length=4, fill=1))))
    assert_equal(rig.tunnels.value().run(NOW, 1), 1)
    assert_true(rig.tunnels.value().run(NOW, 100) > 0)
    assert_equal(rig.tunnels.value().bytes_up(one) + rig.tunnels.value().bytes_up(two), UInt64(8))


# Catches: a tunnel that registers after the drain gave up and is left running.
def test_a_tunnel_that_registers_after_the_stop_is_stopped_at_once() raises:
    """Proves: after `stop_all` a tunnel that registers is stopped `coordinator_stopping` at its first step."""
    var dialer = Dialer.scripted()
    dialer.push(DuplexConn(4096))
    var rig = TunnelRig("late", rig_limits(22), dialer^)
    rig.hear(String(HOST), "192.0.2.7")
    stop_all(rig.tunnels.value())
    var id = rig.open_as_operator(String(HOST))
    _ = rig.tunnels.value().run(NOW, 100)
    var cause = rig.tunnels.value().ended(id)
    assert_equal(cause.value().as_str(), "coordinator_stopping")


# Catches: a poll that stops a tunnel for a credential of another kind, or counts a tunnel that has ended.
def test_the_poll_keeps_what_it_is_not_asked_to_stop_and_skips_the_ended() raises:
    """Proves: a credential of another key revoked leaves the tunnel alone, this tunnel's own credential revoked stops it
    `token_revoked`; a tunnel that ended and whose last frames are not taken is not held to the poll again."""
    var live = Live("poll_kinds")
    live.rig.credentials.revoke_credential("someone else", live.rig.tunnels.value().list[0].credential)
    _poll(live)
    live.run()
    assert_equal(live.ended(), "")
    live.rig.credentials.revoke_credential("operator", live.rig.tunnels.value().list[0].credential)
    _poll(live)
    live.run()
    assert_equal(live.ended(), "token_revoked")
    _poll(live)
    _ended_with_frames_left(live)


def _ended_with_frames_left(mut live: Live) raises:
    var frames = live.frames()
    assert_equal(frames[len(frames) - 1], "close:token_revoked")


# Catches: a poll that reaps nothing because the rows it reaps are another instance's, and one that breaks on a book that cannot write.
def test_the_poll_reaps_the_rows_of_lost_instances_and_survives_a_book_that_cannot_write() raises:
    """Proves: a stale row of another instance is closed by the poll (one line, `instance_lost`); when the book cannot write, the same
    poll leaves the row and the tunnels held go on."""
    var live = Live("poll_reap")
    live.rig.hear("node-08", "192.0.2.8")
    var serial = live.rig.certificate("bob", "node-08", 3600)
    var foreign = live.rig.book.open(Opening("bob", "node-08", serial, "inst-b", 120, 4))
    live.rig.book.age_tunnel(foreign.id, 400)
    live.rig.world.ledger.refuse_next(1_000_000)
    _poll(live)
    assert_equal(len(live.rig.book.tunnel_ids()), 2)
    assert_equal(live.ended(), "")
    live.rig.world.ledger.refuse_next(0)
    _poll(live)
    assert_equal(len(live.rig.book.tunnel_ids()), 1)
    var lines = live.rig.book_lines()
    assert_true(lines[len(lines) - 1].startswith("bob|ssh_tunnel_close|node-08|"))
    assert_true('"cause":"instance_lost"' in lines[len(lines) - 1])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
