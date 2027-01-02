# =============================================================================
# test_session.mojo -- the console sessions' table, on a time the test passes (session.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/session_tests.rs): a_second_session_for_a_host_is_busy_and_names_the_holder,
# an_unattached_session_ends_at_its_window, a_session_id_is_64_lower_case_hex_digits,
# a_websocket_attaches_once_by_its_opener_within_the_window, idle_and_total_timers_close_a_session,
# a_stream_removes_its_own_session_and_no_later_one, a_session_id_parses_only_64_lower_case_hex_digits.
#
# Differences from the Rust: a time is an `Int` of nanoseconds (`secs(n)`), and `DURATION_MAX` is the Rust `Duration::MAX`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.session import (
    AttachRefused,
    Attachment,
    BadSessionId,
    Bounds,
    DURATION_MAX,
    Kind,
    Limit,
    Refused,
    SESSION_ID_BYTES,
    Session,
    SessionId,
    Sessions,
    saturating_add,
)

comptime SECOND = 1_000_000_000
comptime WINDOW = 30 * SECOND
comptime IDLE = 1_800 * SECOND
comptime TOTAL = 28_800 * SECOND


def secs(n: Int) -> Int:
    return n * SECOND


def table(max: Int, window: Int) -> Sessions:
    """A table of at most `max` sessions, attached within `window`, with the default limits."""
    return Sessions(Bounds(max, window, IDLE, TOTAL))


def session(host_id: String, at: Int) -> Session:
    return Session(
        SessionId.filled(UInt8(at)), host_id, Kind.SERIAL, "alice", UInt64(1000 + at), secs(at), "boot order"
    )


def hosts(sessions: Sessions) -> List[String]:
    var out = List[String]()
    for i in range(len(sessions)):
        out.append(sessions.at(i).host_id)
    return out^


def admit(sessions: Sessions, host: String) -> Optional[Refused]:
    try:
        sessions.admit(host)
    except e:
        return Optional[Refused](e)
    return Optional[Refused]()


def attach(mut sessions: Sessions, id: SessionId, by: String, now: Int) -> Optional[AttachRefused]:
    try:
        _ = sessions.attach(id, by, now)
    except e:
        return Optional[AttachRefused](e)
    return Optional[AttachRefused]()


def refused(r: Optional[Refused], want: Refused) -> Bool:
    return Bool(r) and r.value() == want


def attach_refused(r: Optional[AttachRefused], want: AttachRefused) -> Bool:
    return Bool(r) and r.value() == want


def _hosts_are(sessions: Sessions, a: String, b: String = "", c: String = "") -> Bool:
    var want = List[String]()
    want.append(a)
    if len(b.as_bytes()) > 0:
        want.append(b)
    if len(c.as_bytes()) > 0:
        want.append(c)
    return hosts(sessions) == want


def _is_due(due: List[Tuple[String, Limit]], host: String, limit: Limit) -> Bool:
    return len(due) == 1 and due[0][0] == host and due[0][1] == limit


# Proves: a second session of a host is refused busy while the first stands, and a session of another host is refused when the
# table holds its most; once the first is closed, both admit again.
# Catches: two operators given one host's serial port (a BMC has one payload, D11), and a table that grows past
# `--console-max-sessions`.
def test_a_second_session_for_a_host_is_busy_and_names_the_holder() raises:
    var sessions = table(1, WINDOW)
    assert_false(Bool(admit(sessions, "node-02")))
    sessions.insert(session("node-02", 0))
    assert_true(refused(admit(sessions, "node-02"), Refused.BUSY))
    assert_true(refused(admit(sessions, "node-03"), Refused.FULL))
    assert_equal(sessions.at(0).opened_by, "alice")
    assert_equal(len(sessions), 1)
    var closed = sessions.close("node-02")
    assert_true(Bool(closed) and closed.value() == session("node-02", 0))
    assert_false(Bool(sessions.close("node-02")))
    assert_false(Bool(admit(sessions, "node-02")))
    assert_false(Bool(admit(sessions, "node-03")))
    assert_equal(Refused.BUSY.token(), "console_busy")
    assert_equal(Refused.FULL.token(), "too_many_sessions")


# Proves: a session not attached ends exactly at the end of its window, not a moment before; an attached one does not; the ended
# ones are answered and the rest kept, by host id.
# Catches: an unattached session that holds its host for ever, one ended early, and an attached session cut by the attach window.
def test_an_unattached_session_ends_at_its_window() raises:
    var sessions = table(8, WINDOW)
    assert_equal(sessions.window(), WINDOW)
    sessions.insert(session("node-03", 10))
    sessions.insert(session("node-01", 0))
    var attached = session("node-02", 0)
    attached.attachment = Optional[Attachment](Attachment(secs(1), secs(1), 0))
    sessions.insert(attached^)
    assert_equal(len(sessions.expire(WINDOW - 1)), 0)
    assert_true(_hosts_are(sessions, "node-01", "node-02", "node-03"))
    var ended = sessions.expire(WINDOW)
    assert_equal(len(ended), 1)
    assert_true(ended[0] == session("node-01", 0))
    assert_true(_hosts_are(sessions, "node-02", "node-03"))
    var late = secs(3_600)
    var ended_late = sessions.expire(late)
    assert_equal(len(ended_late), 1)
    assert_true(ended_late[0] == session("node-03", 10))
    assert_true(_hosts_are(sessions, "node-02"))
    var far = table(8, DURATION_MAX)
    far.insert(session("node-04", 5))
    assert_equal(len(far.expire(late)), 0)
    assert_equal(len(far.expire(DURATION_MAX - 1)), 0)


# Proves: a session of a host that has one is replaced by `insert`, and the table keeps its order by host id as sessions come.
# Catches: a table that holds a host twice, or lists its hosts in the order they were opened.
def test_insert_replaces_a_hosts_session_and_keeps_the_order() raises:
    var sessions = table(8, WINDOW)
    sessions.insert(session("node-02", 1))
    sessions.insert(session("node-01", 2))
    sessions.insert(session("node-03", 3))
    sessions.insert(session("node-02", 4))
    assert_true(_hosts_are(sessions, "node-01", "node-02", "node-03"))
    assert_true(sessions.get("node-02").value() == session("node-02", 4))
    assert_false(Bool(sessions.get("node-09")))
    assert_equal(sessions.bounds().max, 8)


# Proves: a session's id is written as 64 lower-case hex digits, and printed the same; each kind has its audit name.
# Catches: an id shortened or in upper case, which the WebSocket's path would not match.
def test_a_session_id_is_64_lower_case_hex_digits() raises:
    var bytes = List[UInt8]()
    for i in range(SESSION_ID_BYTES):
        bytes.append(0)
    bytes[0] = 0xAB
    bytes[31] = 0x0F
    var id = SessionId(bytes)
    var text = String(id)
    assert_equal(len(text.as_bytes()), 64)
    var zeros = String()
    for _ in range(60):
        zeros += "0"
    assert_equal(text, String("ab", zeros, "0f"))
    assert_equal(id.debug(), String("SessionId(", text, ")"))
    assert_equal(Kind.SERIAL.as_str(), "serial")
    assert_equal(Kind.SCREEN.as_str(), "screen")
    assert_equal(String(Kind.SERIAL), "Serial")
    assert_equal(len(id.bytes()), 32)
    assert_equal(len(SessionId(List[UInt8]()).bytes()), 32)


# Proves: the operator who opened a session attaches to it once, inside its window: a second attach is refused `ATTACHED`,
# another operator's `NOT_OPENER` before and after the attach (it learns nothing of the session's state), an id no session has and
# a window that has passed (even before the expiry ends it) `NO_SESSION`; an attached session is kept past its window and counts
# against the most sessions.
# Catches: a session id replayed for a second stream, another operator's token on a session, an attach after the window, and an
# attached session that frees its slot.
def test_a_websocket_attaches_once_by_its_opener_within_the_window() raises:
    var sessions = table(1, WINDOW)
    var first = session("node-02", 0)
    var id = first.id.copy()
    sessions.insert(first^)
    var unknown = SessionId.filled(0xEE)
    assert_true(attach_refused(attach(sessions, unknown, "alice", secs(1)), AttachRefused.NO_SESSION))
    assert_true(attach_refused(attach(sessions, id, "bob", secs(1)), AttachRefused.NOT_OPENER))
    assert_true(attach_refused(attach(sessions, id, "alice", WINDOW), AttachRefused.NO_SESSION))
    var attached = sessions.attach(id, "alice", secs(29))
    assert_true(Bool(attached.attachment))
    assert_true(attached.attachment.value() == Attachment(secs(29), secs(29), 0))
    assert_true(attach_refused(attach(sessions, id, "alice", secs(29)), AttachRefused.ATTACHED))
    assert_true(attach_refused(attach(sessions, id, "bob", secs(29)), AttachRefused.NOT_OPENER))
    assert_equal(len(sessions.expire(secs(3_600))), 0)
    assert_true(refused(admit(sessions, "node-03"), Refused.FULL))


# Proves: an attached session is due `IDLE` once no byte crossed for the idle limit since the last time the caller saw one cross,
# and not a moment before; bytes that cross push the idle limit out, the same count told again does not; it is due `TOTAL` at the
# total limit after its attach whatever crossed; an unattached session is never due, and telling the table of a host with no
# session changes nothing.
# Catches: a stream that idles out while in use, one that never idles out, and a busy stream held past `--console-total-s`.
def test_idle_and_total_timers_close_a_session() raises:
    var sessions = Sessions(Bounds(8, WINDOW, secs(100), secs(1_000)))
    var first = session("node-02", 0)
    var id = first.id.copy()
    sessions.insert(first^)
    sessions.insert(session("node-03", 0))
    _ = sessions.attach(id, "alice", secs(10))
    assert_equal(len(sessions.due(secs(109))), 0)
    assert_true(_is_due(sessions.due(secs(110)), "node-02", Limit.IDLE))
    sessions.observe("node-02", 5, secs(60))
    assert_equal(len(sessions.due(secs(159))), 0)
    sessions.observe("node-02", 5, secs(150))
    assert_true(_is_due(sessions.due(secs(160)), "node-02", Limit.IDLE))
    sessions.observe("node-03", 9, secs(150))
    sessions.observe("node-09", 9, secs(150))
    for step in range(16):
        var at = 200 + 50 * step
        sessions.observe("node-02", UInt64(at), secs(at))
        assert_equal(len(sessions.due(secs(at))), 0, String("at ", at))
    assert_true(_is_due(sessions.due(secs(1_010)), "node-02", Limit.TOTAL))
    assert_true(_is_due(sessions.due(secs(5_000)), "node-02", Limit.TOTAL))
    assert_false(Bool(sessions.get("node-03").value().attachment))
    assert_equal(String(Limit.TOTAL), "Total")
    assert_equal(String(Limit.IDLE), "Idle")


# Proves: removing a session by its id removes that session only: once a host's session was closed and another opened, the first's
# id removes nothing and the second stays.
# Catches: the end of an old stream removing the session an operator opened after it.
def test_a_stream_removes_its_own_session_and_no_later_one() raises:
    var sessions = table(8, WINDOW)
    var old = session("node-02", 1)
    var old_id = old.id.copy()
    sessions.insert(old.copy())
    var closed = sessions.close("node-02")
    assert_true(closed.value() == old)
    var new = session("node-02", 2)
    sessions.insert(new.copy())
    assert_false(Bool(sessions.remove(old_id)))
    assert_true(sessions.get("node-02").value() == new)
    assert_true(sessions.remove(new.id).value() == new)
    assert_false(Bool(sessions.get("node-02")))
    assert_equal(sessions.bounds().max, 8)


def _parse(text: String) -> Optional[SessionId]:
    try:
        return Optional[SessionId](SessionId.parse(text))
    except:
        return Optional[SessionId]()


# Proves: a session id parses from exactly 64 lower-case hex digits, back to the id that printed them; one digit fewer or more, an
# upper-case digit, a letter past `f` and a sign are refused, with the text of the refusal.
# Catches: a path that names a session in another spelling, which would make one session reachable by two paths.
def test_a_session_id_parses_only_64_lower_case_hex_digits() raises:
    var bytes = List[UInt8]()
    for _ in range(SESSION_ID_BYTES):
        bytes.append(0)
    bytes[0] = 0x9A
    bytes[31] = 0xF0
    var id = SessionId(bytes)
    var good = String(id)
    assert_true(_parse(good).value() == id)
    var tail = String(good[byte=1:])
    var bad = List[String]()
    bad.append(tail)
    bad.append(String(good, "0"))
    bad.append(good.upper())
    bad.append(String("g", tail))
    bad.append(String("+", tail))
    bad.append(String())
    for i in range(len(bad)):
        assert_false(Bool(_parse(bad[i])), bad[i])
    assert_equal(String(BadSessionId()), "a session id is 64 lower-case hex digits")
    assert_true(BadSessionId() == BadSessionId())


# Proves: a sum of two times saturates at `DURATION_MAX` instead of wrapping.
# Catches: a window that never passes turning negative and ending every session at once.
def test_a_sum_of_times_saturates() raises:
    assert_equal(saturating_add(1, 2), 3)
    assert_equal(saturating_add(DURATION_MAX, 1), DURATION_MAX)
    assert_equal(saturating_add(5, DURATION_MAX), DURATION_MAX)
    assert_equal(saturating_add(DURATION_MAX - 1, 1), DURATION_MAX)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
