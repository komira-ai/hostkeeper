# =============================================================================
# test_pg_error.mojo -- how an error of komira's Postgres client is read: the
# server's severity, SQLSTATE and message out of its text, what ends a session,
# what is a wait that ran out, what is a server not up yet.
# =============================================================================
#
# The port of the classification of crates/hostkeeper-coordinator/src/store/
# postgres/session.rs (`describe`, `ends_session`, `waited_out`, `not_up`, `Fail`),
# which the Rust crate checks only through the tests that run it against a
# server (the lost-session and waited-out tests of the Postgres store, ported in
# the `test_pg_*` files). Here each classification is checked on the texts komira
# writes: `PgError[<SEVERITY> <SQLSTATE>]: <message>[ (detail: <detail>)]`,
# `PgError[transport]: <message>`, `TcpStream.connect: connect failed (errno=N)`
# and the other free texts of its connection. Texts that differ from the Rust
# `describe` (no table, no constraint) are named in pg_error.mojo's header.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.pg_error import (
    Fail,
    FailKind,
    ServerError,
    describe,
    ends_session,
    not_up,
    server_error,
    waited_out,
)


def _parts(text: String) raises -> ServerError:
    """The parts of a server's error `text`; raises when it is not one."""
    var parsed = server_error(text)
    if not parsed:
        raise Error("not a server's error: " + text)
    return parsed.take()


def _server(severity: String, code: String, message: String) -> String:
    return "PgError[" + severity + " " + code + "]: " + message


def test_a_servers_error_is_read_into_its_parts() raises:
    # Proves: the text komira writes for an ErrorResponse reads into severity,
    # SQLSTATE, message and detail (the detail only when the text ends in one),
    # and a text that is not one reads as none: a transport failure, a free text,
    # an empty text, a prefix with no close, no colon after it, a code-less or
    # severity-less tag.
    # Catches: a message cut at a bracket in it, a detail left in the message,
    # and a free text taken for a server's.
    var plain = server_error(_server("ERROR", "23505", "duplicate key value violates unique constraint"))
    assert_true(Bool(plain))
    var got = plain.take()
    assert_equal(got.severity, "ERROR")
    assert_equal(got.code, "23505")
    assert_equal(got.message, "duplicate key value violates unique constraint")
    assert_equal(got.detail, "")
    var detailed = _parts(
        "PgError[ERROR 23505]: duplicate key value (a] b) (detail: Key (id)=(1) already exists.)"
    )
    assert_equal(detailed.message, "duplicate key value (a] b)")
    assert_equal(detailed.detail, "Key (id)=(1) already exists.")
    var open_paren = _parts("PgError[ERROR 22P02]: bad input (detail: no end")
    assert_equal(open_paren.message, "bad input (detail: no end")
    assert_equal(open_paren.detail, "")
    assert_true(got == plain_again())
    assert_true(got != detailed)
    assert_equal(String(got), "ERROR: duplicate key value violates unique constraint (SQLSTATE 23505)")
    var none: List[String] = [
        "PgError[transport]: connection closed by peer (EOF)",
        "TcpStream.connect: connect failed (errno=111)",
        "",
        "PgError[ERROR 23505",
        "PgError[ERROR 23505] no colon",
        "PgError[ERROR 23505]",
        "PgError[ERROR]: no code",
        "PgError[ERROR ]: empty code",
        "PgError[ 23505]: empty severity",
    ]
    for i in range(len(none)):
        assert_false(Bool(server_error(none[i])), none[i])
    var empty_message = _parts("PgError[FATAL 57P03]: ")
    assert_equal(empty_message.message, "")


def plain_again() -> ServerError:
    return ServerError(
        "ERROR", "23505", "duplicate key value violates unique constraint", ""
    )


def test_a_client_error_is_described_as_the_server_said_it() raises:
    # Proves: a server's error is told as `SEVERITY: message (SQLSTATE code)`
    # without its detail, and any other error as its own text, so a message never
    # holds more than the client wrote.
    # Catches: a detail or the `PgError[...]` wrapping in a log line, and a
    # transport text altered.
    assert_equal(
        describe("PgError[FATAL 57P03]: the database system is starting up"),
        "FATAL: the database system is starting up (SQLSTATE 57P03)",
    )
    assert_equal(
        describe("PgError[ERROR 23505]: duplicate key (detail: Key (id)=(1) already exists.)"),
        "ERROR: duplicate key (SQLSTATE 23505)",
    )
    assert_equal(describe("connection closed by peer (EOF)"), "connection closed by peer (EOF)")
    assert_equal(
        describe("PgError[transport]: socket closed"), "PgError[transport]: socket closed"
    )


def test_a_closed_connection_or_a_fatal_error_ends_the_session() raises:
    # Proves: an error ends the session when the connection is closed, when its
    # text is not a server's (a lost transport), when the severity is FATAL,
    # PANIC or none the client knows, and when the SQLSTATE is a transaction idle
    # past its timeout (25P03), an administrator's shutdown (57P01) or a crash
    # shutdown (57P02) at any severity.
    # Catches: a session kept after the server hung up on it.
    assert_true(ends_session(_server("ERROR", "23505", "x"), True))
    assert_true(ends_session("connection closed by peer (EOF)", False))
    assert_true(ends_session("PgError[transport]: reset", False))
    assert_true(ends_session("PgConnection.execute: connection is closed", False))
    assert_true(ends_session(_server("FATAL", "28P01", "password authentication failed"), False))
    assert_true(ends_session(_server("PANIC", "XX000", "x"), False))
    assert_true(ends_session(_server("SCHWERER", "XX000", "x"), False))
    assert_true(ends_session(_server("ERROR", "25P03", "terminating connection due to idle-in-transaction timeout"), False))
    assert_true(ends_session(_server("ERROR", "57P01", "terminating connection due to administrator command"), False))
    assert_true(ends_session(_server("ERROR", "57P02", "crash of another server process"), False))


def test_a_refused_statement_keeps_the_session() raises:
    # Proves: an ERROR (or a lesser severity) of a statement the server refused
    # keeps the session: a constraint, a trigger, and both bounded waits that ran
    # out (a lock timeout 55P03, a statement timeout or cancel 57014).
    # Catches: a lost session where the server ended the statement alone, which
    # would make a lock timeout reconnect.
    assert_false(ends_session(_server("ERROR", "23505", "duplicate key"), False))
    assert_false(ends_session(_server("ERROR", "55P03", "canceling statement due to lock timeout"), False))
    assert_false(ends_session(_server("ERROR", "57014", "canceling statement due to statement timeout"), False))
    for severity in ["ERROR", "WARNING", "NOTICE", "DEBUG", "INFO", "LOG"]:
        assert_false(ends_session(_server(String(severity), "42601", "x"), False), String(severity))


def test_a_wait_that_ran_out_is_told_from_any_other_error() raises:
    # Proves: only a lock timeout (55P03) and a statement timeout or cancel
    # (57014) of a server's error are a wait that ran out; any other SQLSTATE and
    # any text that is not a server's is not.
    # Catches: a refused statement taken for a timeout and a timeout taken for a
    # failure the caller must not retry.
    assert_true(waited_out(_server("ERROR", "55P03", "canceling statement due to lock timeout")))
    assert_true(waited_out(_server("ERROR", "57014", "canceling statement due to statement timeout")))
    assert_false(waited_out(_server("ERROR", "23505", "duplicate key")))
    assert_false(waited_out(_server("FATAL", "57P01", "shutdown")))
    assert_false(waited_out("PgError[transport]: 57014"))
    assert_false(waited_out("canceling statement due to statement timeout"))


def test_a_server_not_up_is_told_by_the_code_or_the_errno() raises:
    # Proves: a connect failure is the server not being up yet for SQLSTATE 57P03
    # (starting up), a connection refused, reset or aborted (errno 111, 104 and
    # 103 on Linux, as komira writes them), a socket that is not there (2), a
    # timed out connect (errno 110, or the connect past its deadline); and not
    # for another server error (a wrong password, a missing database), a closed
    # connection, a failure with no errno, or an errno of another kind (EACCES).
    # Catches: the coordinator giving up at once on a database that is still
    # starting, or retrying one that refused it.
    assert_true(not_up(_server("FATAL", "57P03", "the database system is starting up")))
    assert_false(not_up(_server("FATAL", "28P01", "password authentication failed")))
    assert_false(not_up(_server("FATAL", "3D000", "database does not exist")))
    assert_true(not_up("TcpStream.connect: connect failed (errno=111)"))
    assert_true(not_up("TcpStream.connect: connect failed (errno=104)"))
    assert_true(not_up("TcpStream.connect: connect failed (errno=103)"))
    assert_true(not_up("TcpStream.connect: connect failed (errno=2)"))
    assert_true(not_up("TcpStream.connect: connect failed (errno=110)"))
    assert_true(not_up("pg_tls.try_recv_some: socket error (errno=104)"))
    assert_true(not_up("TcpStream.connect: connect timed out after 5000000us"))
    assert_false(not_up("TcpStream.connect: connect failed (errno=13)"))
    assert_false(not_up("TcpStream.connect: connect failed (errno=)"))
    assert_false(not_up("TcpStream.connect: connect failed (errno=12x)"))
    assert_false(not_up("TcpStream.connect: connect failed (errno=111"))
    assert_false(not_up("TcpStream.connect: connect failed (errno=1111111111)"))
    assert_false(not_up("connection closed by peer (EOF)"))
    assert_false(not_up("PgError[transport]: reset"))
    assert_false(not_up("PgConnection.execute: connection is closed"))


def test_a_fail_is_the_clients_error_or_the_stores_refusal() raises:
    # Proves: a `Fail` of the client's error writes as `describe` of its text and
    # keeps whether the connection is closed; a refusal of the store writes its
    # own words, whatever they look like.
    # Catches: a refusal that is read as a server's error, and a client error
    # written with its detail.
    var pg = Fail.pg(_server("ERROR", "23505", "duplicate key (detail: Key (id)=(1))"), True)
    assert_true(pg.kind == FailKind.PG)
    assert_true(pg.closed)
    assert_equal(String(pg), "ERROR: duplicate key (SQLSTATE 23505)")
    var refused = Fail.refused("the database has fsync off; PgError[ERROR 23505]: x")
    assert_true(refused.kind == FailKind.REFUSED)
    assert_true(refused.kind != FailKind.PG)
    assert_false(refused.closed)
    assert_equal(String(refused), "the database has fsync off; PgError[ERROR 23505]: x")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
