# =============================================================================
# test_credentials.mojo -- whether the credential an operator began under still holds (credentials.mojo), the sessions it asks, the table of upgrades
# (upgrades.mojo) and the ticks of the tunnels (ssh_tick.mojo).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_tunnel.rs `credential_holds` and the session part of session.rs (`Sessions::is_live`, `touch`,
# `key_of`), as their tests state the rules:
#   - a token of the tokens file holds while the file names the operator; an API token while it is stored and its owner is the operator and an enabled
#     user; a session while it lives, asked without using it;
#   - the terminal's `touch` pushes a session's idle deadline out and the console sweep's touches are applied after the pass.
# The tunnels' own tests of the revocation (a tunnel that ends `token_revoked`) are in hostkeeper_coordinator_ssh (test_ssh_tunnel); the console's (a stream that
# ends `credential_revoked`) in hostkeeper_coordinator_console (test_sweep).
#
# Not ported: the Rust checks the three tables under their own locks at the moment of each question; here a pass asks a view made at its start
# (`credentials_of`), so what changes after the view is taken is seen by the next pass (the test `a_view_does_not_follow_later_changes`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_ssh.ssh_access import hear_ssh
from hostkeeper_coordinator_ssh.ssh_terminal import TerminalStart
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY
from hostkeeper_coordinator_ssh.ssh_testing_rig import operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel import open_frame
from hostkeeper_coordinator_ssh.ssh_tunnel_poll import DRAIN_STOPPING, DRAIN_WAITING
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken
from hostkeeper_proto.ssh import SignUserCertRequest, TunnelFrame

from hostkeeper_coordinator_api.account_builders import with_enabled, with_token, with_user
from hostkeeper_coordinator_api.credentials import ApiCredentials, ApiTouch, apply_touches, credentials_of
from hostkeeper_coordinator_api.login_testing import cheap_user, sign_in, with_users
from hostkeeper_coordinator_api.operator_ssh import ssh_call, ssh_tunnel_open_call
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.sessions import Sessions, key_of, session_digest
from hostkeeper_coordinator_api.ssh_tick import ssh_drain, ssh_drain_step, ssh_tick
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.testing_attach import attach_ssh
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.upgrades import MAX_PENDING, Upgrades

comptime START: UInt64 = 1_800_000_000


def _token(name: String, owner: String) -> ApiToken:
    var t = ApiToken()
    t.name = name.copy()
    t.sha256 = String("a") * 64
    t.owner = owner.copy()
    t.created_by = owner.copy()
    t.created_at = 1
    return t^


def _start(n: Int) -> TerminalStart:
    return TerminalStart(String("bob"), String("key-", n), String("csrf"), String("node-08"), 10)


# Proves: a token of the tokens file holds while the file names the operator (the name of a one-token file is `operator`); an API token holds while it is
# stored and its owner is the operator and an enabled user: a token nobody stored, one owned by another user and one whose owner was disabled do not; a session
# holds while its key is among the live ones.
# Catches: a credential that holds for an operator that the tables no longer name.
def test_a_credential_holds_while_the_table_that_names_it_does() raises:
    """Proves: the matrix of the three kinds over a token, an account with a token and a session."""
    var held = with_user(Accounts(), cheap_user("alice"))
    held = with_user(held, cheap_user("carol"))
    held = with_token(held, _token("deploy-bot", "alice"))
    var live = List[String]()
    live.append(String("digest-1"))
    var view = ApiCredentials(OperatorTokens.single("a-token"), held.copy(), live^)
    assert_true(view.credential_holds("operator", Credential.token()))
    assert_false(view.credential_holds("carol", Credential.token()))
    assert_true(view.credential_holds("alice", Credential.api_token("deploy-bot")))
    assert_false(view.credential_holds("bob", Credential.api_token("deploy-bot")), "another user's token")
    assert_false(view.credential_holds("alice", Credential.api_token("gone")), "a token nobody stored")
    assert_true(view.credential_holds("alice", Credential.session("digest-1")))
    assert_false(view.credential_holds("alice", Credential.session("digest-2")))
    var off = ApiCredentials(OperatorTokens(), with_enabled(held, "alice", False), List[String]())
    assert_false(off.credential_holds("alice", Credential.api_token("deploy-bot")), "its owner was disabled")


# Proves: the view of an `Api` says a signed-in session holds, a session of another key does not, and a session that its idle deadline passed does not, with
# nothing pushed out by asking.
# Catches: a question that uses the session it asks about (keeping it alive for ever), and a session that holds after it ended.
def test_the_view_of_an_api_asks_its_sessions_without_using_them() raises:
    """Proves: live at +1000, dead at +1900 of an idle 1800, and the asking moved no deadline."""
    var rig = ApiRig()
    with_users(rig)
    var alice = sign_in(rig, "alice", "correct horse battery")
    var key = key_of(alice.id)
    assert_equal(key, session_digest(alice.id))
    rig.at(2000)
    var live = credentials_of(rig.api)
    assert_true(live.credential_holds("alice", Credential.session(key)))
    assert_false(live.credential_holds("alice", Credential.session(key_of("another"))))
    rig.at(2900)
    var asked = credentials_of(rig.api)
    assert_false(asked.credential_holds("alice", Credential.session(key)), "idle 1900 > 1800: the asking at 2000 did not push it out")


# Proves: the sessions a pass used (`touch_session`) have their idle deadline pushed out after the pass (`apply_touches`), so a session a console stream keeps
# moving bytes under outlives its idle limit, while an unused one of the same age ends; a key the table does not hold is ignored.
# Catches: a stream that the sweep ends for a session it keeps using.
def test_the_sessions_a_pass_used_outlive_their_idle_limit() raises:
    """Proves: after a touch at 2000, live at 3000 (idle 1800 from 1000 would have ended at 2800); the untouched session is gone."""
    var rig = ApiRig()
    with_users(rig)
    var used = sign_in(rig, "alice", "correct horse battery")
    var unused = sign_in(rig, "bob", "correct horse battery")
    rig.at(2000)
    var pass_view = credentials_of(rig.api)
    pass_view.touch_session(key_of(used.id))
    pass_view.touch_session("no-such-key")
    assert_equal(len(pass_view.touched()), 2)
    apply_touches(rig.api, pass_view)
    rig.at(3000)
    var later = credentials_of(rig.api)
    assert_true(later.credential_holds("alice", Credential.session(key_of(used.id))))
    assert_false(later.credential_holds("bob", Credential.session(key_of(unused.id))))


# Proves: the table's own questions: `is_live` changes nothing and leaves an expired row for the next `find`; `touch` pushes the idle deadline out and says
# whether the session lives, forgets an expired row, and answers false for an unknown key; `live_keys` lists the keys of the live sessions in the order they were made.
# Catches: an `is_live` that uses the session, a `touch` that revives an expired session, and a `live_keys` that lists a dead one.
def test_the_table_answers_is_live_touch_and_live_keys() raises:
    """Proves: the three questions at the idle edge."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 10_000)
    var first = sessions.open("alice", False, Optional[UInt64](), START, random)
    var second = sessions.open("bob", False, Optional[UInt64](), START + 50, random)
    var a = key_of(first.id)
    var b = key_of(second.id)
    assert_true(sessions.is_live(a, START + 99))
    assert_false(sessions.is_live(a, START + 100), "the idle deadline is at +100")
    assert_equal(sessions.len(), 2, "asking forgot nothing")
    assert_false(sessions.is_live("unknown", START))
    var keys = sessions.live_keys(START + 99)
    assert_equal(len(keys), 2)
    assert_equal(keys[0], a)
    assert_equal(keys[1], b)
    assert_equal(len(sessions.live_keys(START + 120)), 1)
    assert_true(sessions.touch(a, START + 99))
    assert_true(sessions.is_live(a, START + 198))
    assert_false(sessions.touch("unknown", START))
    assert_false(sessions.touch(b, START + 5000), "an expired row is not revived")
    assert_equal(sessions.len(), 1, "and it is forgotten")
    assert_true(sessions.touch(a, START + 10))
    assert_true(sessions.is_live(a, START + 198), "a touch of a past time pushes nothing back")


# Proves: the terminal's port `ApiTouch` touches the table it holds at its own time and says whether the session lives.
# Catches: a terminal that cannot keep its session from idling out.
def test_the_terminals_touch_is_the_tables_touch_at_its_time() raises:
    """Proves: a touch at +90 keeps a session of idle 100 alive at +180, a touch of an unknown session says false."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 10_000)
    var opened = sessions.open("alice", False, Optional[UInt64](), START, random)
    var port = ApiTouch(sessions^, START + 90)
    assert_true(port.touch(key_of(opened.id)))
    assert_false(port.touch("unknown"))
    assert_true(port.sessions.is_live(key_of(opened.id), START + 180))
    assert_false(port.sessions.is_live(key_of(opened.id), START + 191))


# Proves: the table of upgrades hands out distinct tickets, keeps at most `MAX_PENDING`, gives each start back once, and knows no ticket it did not make.
# Catches: a ticket that names two upgrades, one that is handed over twice, and a table that grows without bound.
def test_the_table_of_upgrades_is_bounded_and_gives_each_ticket_back_once() raises:
    """Proves: sixteen kept, none more has room, one taken makes room, a taken ticket and a console ticket of a terminal give none."""
    var table = Upgrades()
    assert_equal(table.count(), 0)
    var tickets = List[UInt64]()
    for n in range(MAX_PENDING):
        assert_true(table.has_room())
        tickets.append(table.keep_terminal(_start(n)))
    assert_false(table.has_room())
    assert_equal(table.count(), MAX_PENDING)
    for i in range(1, len(tickets)):
        assert_true(tickets[i] != tickets[i - 1])
    assert_false(Bool(table.take_console(tickets[0])), "a terminal's ticket is no console's")
    var taken = table.take_terminal(tickets[3])
    assert_equal(taken.value().session, "key-3")
    assert_false(Bool(table.take_terminal(tickets[3])), "once")
    assert_true(table.has_room())
    assert_false(Bool(table.take_terminal(9999)))


# Proves: the tick of the tunnels does nothing on a coordinator that holds no SSH state; with it, a tunnel whose host ends its connection is ended by the relay,
# its closing frame waits for the client, and the tick says it moved something.
# Catches: a tick that panics without tunnels, and a tunnel that is never run.
def test_the_tick_runs_the_relay_of_a_tunnel_whose_host_left() raises:
    """Proves: 0 steps without tunnels; with a tunnel, steps > 0 and the tunnel's frames end in a close."""
    var rig = ApiRig()
    assert_equal(ssh_tick(rig.api, 10), 0)
    var world = attach_ssh(rig, "credentials-tick")
    var signed = ssh_call(rig.api, "SignUserCert", operator_caller(), Span(encode_sign()))
    assert_equal(signed.status.code, 0)
    hear_ssh(rig.api.tunnels, String("node-07"), Optional[String]("192.0.2.7"), List[String]())
    var conn = DuplexConn(64)
    var sshd = conn.peer()
    world.dialer.push(conn^)
    var opened = ssh_tunnel_open_call(rig.api, operator_caller(), Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_true(opened.opened())
    sshd.shutdown_write()
    sshd.close()
    var moved = 0
    for _ in range(50):
        moved += ssh_tick(rig.api, 10)
    assert_true(moved > 0)
    var closed = False
    for _ in range(20):
        var frame = rig.api.tunnels.value().take(opened.id.value())
        if frame and frame.value().close:
            closed = True
    assert_true(closed)
    _ = sshd^
    _ = world^


def encode_sign() raises -> List[UInt8]:
    return encode_proto(SignUserCertRequest(String(ED25519_KEY), String(), String("node-07")))


# Proves: the drain of the tunnels: a coordinator with none is drained at once; with tunnels and none open it is over after it begins, and a tunnel is then
# refused as `draining`.
# Catches: a drain that waits for tunnels that do not exist, and a tunnel opened after the drain began.
def test_the_drain_is_over_at_once_without_tunnels_and_refuses_new_ones() raises:
    """Proves: drained without tunnels, drained with none open, and a refusal of a tunnel asked for after."""
    var rig = ApiRig()
    assert_true(ssh_drain_step(rig.api))
    ssh_drain(rig.api)
    var world = attach_ssh(rig, "credentials-drain")
    assert_false(ssh_drain_step(rig.api), "a drain that has not begun is not over")
    ssh_drain(rig.api)
    assert_true(ssh_drain_step(rig.api))
    var refused = ssh_tunnel_open_call(rig.api, operator_caller(), Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_false(refused.opened())
    assert_true(Bool(refused.status))
    _ = world^


# Proves: the timers of the tunnels follow the coordinator's monotonic clock, not the wall clock: with only the wall clock moved by a year, the drain does not
# pass its `drain` seconds and the relay does not end the tunnel at its session's end; with only the monotonic clock moved past them, both do.
# Catches: a tick that hands the tunnels the unix second, so that a step of the wall clock ends every tunnel (or never does).
def test_the_tunnel_timers_follow_the_monotonic_clock_not_the_wall_clock() raises:
    """Proves: a wall clock a year ahead leaves the drain waiting and the tunnel live; the monotonic clock past the limits stops both."""
    var rig = ApiRig()
    rig.api.tokens = OperatorTokens.single("a-token")
    var world = attach_ssh(rig, "credentials-clocks")
    var signed = ssh_call(rig.api, "SignUserCert", operator_caller(), Span(encode_sign()))
    assert_equal(signed.status.code, 0)
    hear_ssh(rig.api.tunnels, String("node-07"), Optional[String]("192.0.2.7"), List[String]())
    var conn = DuplexConn(64)
    var sshd = conn.peer()
    world.dialer.push(conn^)
    var opened = ssh_tunnel_open_call(rig.api, operator_caller(), Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_true(opened.opened())
    var id = opened.id.value()
    ssh_drain(rig.api)
    var limits = rig.api.tunnels.value().limits.copy()
    rig.unix.set(rig.api.unix_now() + 31_536_000)
    assert_false(ssh_drain_step(rig.api))
    assert_equal(rig.api.tunnels.value().drain_phase, DRAIN_WAITING)
    _ = ssh_tick(rig.api, 10)
    for _ in range(5):
        var frame = rig.api.tunnels.value().take(id)
        assert_false(Bool(frame) and frame.value().close, "a tunnel that the wall clock's step did not end has no closing frame")
    rig.time.advance_secs(Int(limits.max_session_secs + limits.drain_secs + 1))
    assert_false(ssh_drain_step(rig.api))
    assert_equal(rig.api.tunnels.value().drain_phase, DRAIN_STOPPING)
    var closed = False
    for _ in range(20):
        _ = ssh_tick(rig.api, 10)
        var frame = rig.api.tunnels.value().take(id)
        if frame and frame.value().close:
            closed = True
    assert_true(closed)
    _ = sshd^
    _ = world^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
