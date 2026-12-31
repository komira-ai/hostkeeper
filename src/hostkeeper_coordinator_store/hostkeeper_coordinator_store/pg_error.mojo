# =============================================================================
# pg_error.mojo -- how an error of the Postgres client is read and told.
# =============================================================================
#
# The port of `Fail`, `describe`, `ends_session`, `waited_out` and `not_up` of
# crates/hostkeeper-coordinator/src/store/postgres/session.rs.
#
# komira's client raises a plain `Error` whose text is the whole error: a
# server's ErrorResponse reads `PgError[<SEVERITY> <SQLSTATE>]: <message>` (with
# ` (detail: <detail>)` after the message when the server sent one), a failure of
# the transport reads `PgError[transport]: <message>` or is free text
# (`TcpStream.connect: connect failed (errno=111)`, `connection closed by peer
# (EOF)`). So each function here takes that text, as jobscheduler's `fail.mojo`
# does, and reads the SQLSTATE and severity out of it where the Rust code asks the
# typed error. Rust also asks the client's `is_closed()`: the caller passes
# whether komira's connection is now closed (`PgConnection.closed()`).
#
# Differences from the Rust code:
# - `describe` of a server's error is `SEVERITY: message (SQLSTATE code)`: komira's
#   text carries no table, no constraint and no `where` context, so the Rust
#   `, table T, constraint C` and the lock a waited-out statement names are not
#   there. The detail komira appends is dropped, as the Rust text has no detail.
# - `describe` of any other error is its text as komira wrote it: Rust's
#   `{error}: {cause}` has no counterpart (the text is the whole error).
# - `not_up` reads the errno komira writes in a text (`(errno=N)`) and decides it as
#   Rust decides the `io::ErrorKind` of that errno (refused, reset, aborted, not
#   found, timed out); a connect that ran past its deadline is `connect timed out`.
# - The severity of the Rust `parsed_severity` is the server's non-localized
#   severity; komira writes the severity the server sent first (the localized one
#   unless the server sent none). A server that localizes it makes `ends_session`
#   take the error as the end of the session (the safe answer).
# =============================================================================

from hostkeeper_wire.secret import error_kind_text

comptime _PREFIX: StaticString = "PgError["

comptime SQLSTATE_LOCK_NOT_AVAILABLE: StaticString = "55P03"
comptime SQLSTATE_QUERY_CANCELED: StaticString = "57014"
comptime SQLSTATE_CANNOT_CONNECT_NOW: StaticString = "57P03"
comptime SQLSTATE_IDLE_IN_TRANSACTION_SESSION_TIMEOUT: StaticString = "25P03"
comptime SQLSTATE_ADMIN_SHUTDOWN: StaticString = "57P01"
comptime SQLSTATE_CRASH_SHUTDOWN: StaticString = "57P02"


struct ServerError(Copyable, Equatable, Movable, Writable):
    """What a server's ErrorResponse said, as komira's text holds it: the severity, the SQLSTATE, the message and the
    detail (empty when there is none)."""

    var severity: String
    var code: String
    var message: String
    var detail: String

    def __init__(out self, var severity: String, var code: String, var message: String, var detail: String):
        self.severity = severity^
        self.code = code^
        self.message = message^
        self.detail = detail^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.severity == other.severity
            and self.code == other.code
            and self.message == other.message
            and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SEVERITY: message (SQLSTATE code)`, the text of the Rust `describe` for a server's error."""
        writer.write(self.severity, ": ", self.message, " (SQLSTATE ", self.code, ")")


def _find(text: String, pattern: String, start: Int) -> Int:
    """The first place `pattern` occurs in `text` at or after byte `start`, -1 when it does not."""
    var b = text.as_bytes()
    var p = pattern.as_bytes()
    var i = start
    while i + len(p) <= len(b):
        var same = True
        for k in range(len(p)):
            if b[i + k] != p[k]:
                same = False
                break
        if same:
            return i
        i += 1
    return -1


def _rfind(text: String, pattern: String) -> Int:
    """The last place `pattern` occurs in `text`, -1 when it does not."""
    var b = text.as_bytes()
    var p = pattern.as_bytes()
    var i = len(b) - len(p)
    while i >= 0:
        var same = True
        for k in range(len(p)):
            if b[i + k] != p[k]:
                same = False
                break
        if same:
            return i
        i -= 1
    return -1


def server_error(text: String) -> Optional[ServerError]:
    """Reads the text of a server's ErrorResponse as komira raises it into its parts. None for a transport failure and
    for any text that is not `PgError[<SEVERITY> <SQLSTATE>]: <message>`."""
    if not text.startswith(_PREFIX):
        return None
    var n = len(text.as_bytes())
    var start = len(_PREFIX.as_bytes())
    var close = _find(text, "]", start)
    if close < 0:
        return None
    if not text[byte=close + 1 : n].startswith(": "):
        return None
    var inner = String(text[byte=start:close])
    var space = _find(inner, " ", 0)
    var inner_len = len(inner.as_bytes())
    if space <= 0 or space >= inner_len - 1:
        return None
    var message = String(text[byte = close + 3 : n])
    var detail = String()
    var at = _rfind(message, " (detail: ")
    if at >= 0 and message.endswith(")"):
        var m = len(message.as_bytes())
        detail = String(message[byte = at + 10 : m - 1])
        var kept = String(message[byte=0:at])
        message = kept^
    return Optional[ServerError](
        ServerError(String(inner[byte=0:space]), String(inner[byte = space + 1 : inner_len]), message^, detail^)
    )


def describe(text: String) -> String:
    """The text of a client error: the server's severity, message and SQLSTATE (`SEVERITY: message (SQLSTATE code)`), or
    the client's own text as it is. It never holds the connection string."""
    var parsed = server_error(text)
    if parsed:
        return String(parsed.value())
    return text.copy()


def _is_fatal(severity: String) -> Bool:
    """Whether the severity is one Rust's `parsed_severity` gives as `Fatal`, `Panic` or no known severity (a text that
    is none of `PANIC`, `FATAL`, `ERROR`, `WARNING`, `NOTICE`, `DEBUG`, `INFO`, `LOG`)."""
    if severity == "FATAL" or severity == "PANIC":
        return True
    return not (
        severity == "ERROR"
        or severity == "WARNING"
        or severity == "NOTICE"
        or severity == "DEBUG"
        or severity == "INFO"
        or severity == "LOG"
    )


def ends_session(text: String, closed: Bool) -> Bool:
    """Whether the error `text` ended the session, or must be taken as having ended it: the connection is closed or
    broke (`closed`, or no answer of the server: a text that is not a server's), or the server ended the session
    (`FATAL`, `PANIC`: a transaction left idle past its timeout, a shutdown). A refusal of a statement (`ERROR`: a
    constraint, a trigger, or a bounded wait that ran out, `waited_out`) keeps the session: the server ended the
    statement alone, and a `ROLLBACK` makes the session take the next one."""
    if closed:
        return True
    var parsed = server_error(text)
    if not parsed:
        return True
    var db = parsed.take()
    if _is_fatal(db.severity):
        return True
    return (
        db.code == SQLSTATE_IDLE_IN_TRANSACTION_SESSION_TIMEOUT
        or db.code == SQLSTATE_ADMIN_SHUTDOWN
        or db.code == SQLSTATE_CRASH_SHUTDOWN
    )


def waited_out(text: String) -> Bool:
    """Whether the error `text` is a statement's bounded wait that ran out: its wait for a lock another transaction holds
    (`lock_timeout`, `55P03`) or its run (`statement_timeout` or a cancel, `57014`). The server ended that statement,
    not the session (`ends_session`)."""
    var parsed = server_error(text)
    if not parsed:
        return False
    var db = parsed.take()
    return db.code == SQLSTATE_LOCK_NOT_AVAILABLE or db.code == SQLSTATE_QUERY_CANCELED


def _errno_of(text: String) -> Optional[Int]:
    """The number N of the last `(errno=N)` komira writes in `text`."""
    var at = _rfind(text, "(errno=")
    if at < 0:
        return None
    var b = text.as_bytes()
    var i = at + 7
    var value = 0
    var digits = 0
    while i < len(b) and b[i] >= 48 and b[i] <= 57 and digits < 9:
        value = value * 10 + Int(b[i] - 48)
        i += 1
        digits += 1
    if digits == 0 or i >= len(b) or b[i] != UInt8(ord(")")):
        return None
    return Optional[Int](value)


def not_up(text: String) -> Bool:
    """Whether the failure to connect `text` is the server not being up yet, by the typed facts of the text (SQLSTATE and
    the errno), never by its message: nothing listens, the connection was reset or aborted, a Unix socket not made
    yet, a connect that timed out, or the server starting up (`57P03`). A server's error is not up only for `57P03`."""
    var parsed = server_error(text)
    if parsed:
        var db = parsed.take()
        return db.code == SQLSTATE_CANNOT_CONNECT_NOW
    if text.find("TcpStream.connect: connect timed out").or_else(-1) >= 0:
        return True
    var errno = _errno_of(text)
    if not errno:
        return False
    var kind = error_kind_text(errno.value())
    return (
        kind == "connection refused"
        or kind == "connection reset"
        or kind == "connection aborted"
        or kind == "entity not found"
        or kind == "timed out"
    )


struct FailKind(Equatable, ImplicitlyCopyable, Movable):
    """Which a `Fail` is: `PG` (the client's error) or `REFUSED` (the store's refusal)."""

    var _kind: Int

    def __init__(out self, kind: Int):
        self._kind = kind

    comptime PG = FailKind(0)
    comptime REFUSED = FailKind(1)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct Fail(Copyable, Movable, Writable):
    """Why a session could not be made: the client's error (`Fail`'s `pg`: the text of komira's error, and whether its
    connection is now closed) or the server's answer the store refuses (`Fail.refused`: a setting, a schema)."""

    var kind: FailKind
    var text: String
    var closed: Bool

    def __init__(out self, kind: FailKind, var text: String, closed: Bool):
        self.kind = kind
        self.text = text^
        self.closed = closed

    @staticmethod
    def pg(text: String, closed: Bool) -> Fail:
        """The client's error `text`; `closed` says whether the client's connection is now closed."""
        return Fail(FailKind.PG, text.copy(), closed)

    @staticmethod
    def refused(why: String) -> Fail:
        """The server answered, with what the store refuses."""
        return Fail(FailKind.REFUSED, why.copy(), False)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `describe` of the client's error, or the store's own words."""
        if self.kind == FailKind.PG:
            writer.write(describe(self.text))
        else:
            writer.write(self.text)
