# =============================================================================
# test_owner.mojo -- the console and API tokens: a token acts as its owner, so the console operators file is read for the owner's
# name, never the token's; the audit line names the owner as `by` and the token as `api_token`; and a stream attached with a token
# ends when the token is revoked or its owner is disabled (console.mojo, sessions.mojo, attach.mojo, stream.mojo, sweep.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/owner_tests.rs): an_api_token_opens_a_console_as_its_owner_whom_the_file_must_name,
# a_stream_attached_with_an_api_token_ends_with_the_token_or_its_owner,
# a_streams_close_line_records_the_api_token_as_its_open_line_does.
#
# Differences from the Rust: the accounts store (users, their tokens, the bearer that resolves to a caller) is the api's, so the
# caller of a token is built as the api builds it (`Operator.with_token` of the owner and the token), and what the sweep asks of the
# stored tokens and enabled users is the test's `FakeCredentials` (a revoked token, a disabled owner). The last step of the first
# Rust test (a disabled owner's token is no bearer at all) is the api's resolution of a bearer and is tested with it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_proto.console import CloseConsoleRequest, ConsoleRefusal, OpenConsoleRequest

from hostkeeper_coordinator_console.sessions import console_close, console_open, open_session
from hostkeeper_coordinator_console.sweep import console_sweep
from hostkeeper_coordinator_console.testing import ALL_ACTIONS, FakeCredentials, Fixture, MAC, NODE, attach_live, caller
from hostkeeper_coordinator_console.testing_stream import attach_id, masked, run


def _by_token(owner: String, token: String) raises -> Caller:
    """The caller that the bearer of the API token `token` of the user `owner` is."""
    return Caller.of_operator(Operator.with_token(TokenName(_checked=owner), TokenName(_checked=token)))


def _said(f: Fixture) raises -> List[String]:
    """The console's audit lines as `by | action | api_token` (`-` for none), oldest first."""
    var out = List[String]()
    var all = f.rig.c.core.ops.audit_after(0)
    for i in range(len(all)):
        if all[i].action in String(ALL_ACTIONS) and all[i].action != "seed":
            out.append(String(all[i].by, " | ", all[i].action, " | ", all[i].api_token.value() if all[i].api_token else String("-")))
    return out^


def _last(f: Fixture) raises -> String:
    var said = _said(f)
    return said[len(said) - 1]


# Proves: an API token owned by a user the console operators file names opens a console as that user, and the `console_open` line
# is by the owner with the token as `api_token`; a token whose own name the file names but whose owner it does not is refused
# `no_console_access` and writes no line (the file does not name its operator).
# Catches: an operators file read for the token's name (which would refuse a token named for its machine while its owner is listed,
# and let a token named like a listed operator in), and an audit that names the token as the actor or forgets it.
def test_an_api_token_opens_a_console_as_its_owner_whom_the_file_must_name() raises:
    var f = Fixture("owner-open")
    var bot = _by_token("alice", "alice-bot")
    _ = console_open(f.console, f.rig.c, f.enrolled, f.random, bot, OpenConsoleRequest(String(NODE), "watch it boot"))
    var refused = -1
    var named_bob = _by_token("zed", "bob")
    try:
        _ = console_open(f.console, f.rig.c, f.enrolled, f.random, named_bob, OpenConsoleRequest(String(MAC), "watch it boot"))
    except why:
        refused = why.number
    assert_equal(refused, ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    var said = _said(f)
    assert_equal(len(said), 1)
    assert_equal(said[0], "alice | console_open | alice-bot")


# Proves: a stream attached with an API token is held to that token on the sweep: it stays while the token is stored and its owner
# enabled, closes `token_revoked` (4008) once the token is revoked (a stream attached with the owner's other token is not touched),
# and the other closes the same once the owner is disabled.
# Catches: a console held open by a revoked token, or by the token of a person who was disabled, until it hits its time limit; and
# a sweep that looks for a token named after the owner, which would cut every stream attached with an API token at the first sweep.
def test_a_stream_attached_with_an_api_token_ends_with_the_token_or_its_owner() raises:
    var f = Fixture("owner-sweep")
    var credentials = FakeCredentials()
    _ = attach_live(f, "alice", String(NODE), Credential.api_token("alice-bot"))
    _ = attach_live(f, "alice", String(MAC), Credential.api_token("alice-ops"))
    console_sweep(f.console, f.rig.c, credentials)
    assert_true(not f.console.table.live[0].stopped())
    assert_true(not f.console.table.live[1].stopped())

    credentials.revoke_api_token("alice-ops")
    console_sweep(f.console, f.rig.c, credentials)
    var ops = f.console.table.live[f.console.table.index_of(String(MAC))].stopped()
    assert_true(Bool(ops))
    assert_equal(ops.value().close.code(), 4008)
    assert_true(not f.console.table.live[f.console.table.index_of(String(NODE))].stopped())

    credentials.revoke("alice")
    console_sweep(f.console, f.rig.c, credentials)
    var bot = f.console.table.live[f.console.table.index_of(String(NODE))].stopped()
    assert_true(Bool(bot))
    assert_equal(bot.value().close.code(), 4008)


# Proves: the `console_close` line of a stream records the API token as `api_token`, as its `console_open` does: when the client
# leaves, the token the stream attached with; when an operator's `Console/Close` ends it, the closer's token (here the owner's other
# token), and none for a closer that holds no API token; when the coordinator ends it (a revoked token), none, by `coordinator`.
# `Console/Close` of a session nothing attached records the closer's token too, so both kinds of close agree.
# Catches: a stream's close line that keeps the owner's name and drops the token, so the audit cannot tell which of a person's
# scripts (or the person's own sign-in) held or ended a console.
def test_a_streams_close_line_records_the_api_token_as_its_open_line_does() raises:
    var f = Fixture("owner-close")
    var credentials = FakeCredentials()
    var bot = Credential.api_token("alice-bot")
    var ops = _by_token("alice", "alice-ops")
    var host = String(MAC)

    # The client leaves: the close line records the token the stream attached with.
    var m1 = f.console.dial.expect_connection()
    var id = open_session(f.console, f.rig.c, f.enrolled, f.random, _by_token("alice", "alice-bot"), host, "watching", False).id.copy()
    var a = attach_id(f, id, "alice", bot)
    var payload = List[UInt8]()
    payload.append(3)
    payload.append(0xE8)
    a.client.send(masked(8, Span(payload)))
    assert_true(run(f, a))
    assert_equal(_last(f), "alice | console_close | alice-bot")

    # An operator's close: the closer's token.
    var m2 = f.console.dial.expect_connection()
    id = open_session(f.console, f.rig.c, f.enrolled, f.random, _by_token("alice", "alice-bot"), host, "watching", False).id.copy()
    var b = attach_id(f, id, "alice", bot)
    _ = console_close(f.console, f.rig.c, ops, CloseConsoleRequest(host))
    assert_true(run(f, b))
    assert_equal(_last(f), "alice | console_close | alice-ops")

    # A closer with no API token: none.
    var m3 = f.console.dial.expect_connection()
    id = open_session(f.console, f.rig.c, f.enrolled, f.random, _by_token("alice", "alice-bot"), host, "watching", False).id.copy()
    var c = attach_id(f, id, "alice", bot)
    _ = console_close(f.console, f.rig.c, caller("bob"), CloseConsoleRequest(host))
    assert_true(run(f, c))
    assert_equal(_last(f), "bob | console_close | -")

    # A session nothing attached, closed by a token: the closer's token too.
    _ = open_session(f.console, f.rig.c, f.enrolled, f.random, _by_token("alice", "alice-bot"), host, "watching", False)
    _ = console_close(f.console, f.rig.c, ops, CloseConsoleRequest(host))
    assert_equal(_last(f), "alice | console_close | alice-ops")

    # The coordinator ends a stream whose token was revoked: no token, by the coordinator.
    var m4 = f.console.dial.expect_connection()
    id = open_session(f.console, f.rig.c, f.enrolled, f.random, _by_token("alice", "alice-bot"), host, "watching", False).id.copy()
    var d = attach_id(f, id, "alice", bot)
    credentials.revoke_api_token("alice-bot")
    console_sweep(f.console, f.rig.c, credentials)
    assert_true(run(f, d))
    assert_equal(_last(f), "coordinator | console_close | -")
    var opens = 0
    var said = _said(f)
    for i in range(len(said)):
        if "console_open" in said[i]:
            opens += 1
    assert_equal(opens, 5)
    _ = m1^
    _ = m2^
    _ = m3^
    _ = m4^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
