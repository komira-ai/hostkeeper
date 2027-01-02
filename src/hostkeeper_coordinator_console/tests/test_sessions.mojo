# =============================================================================
# test_sessions.mojo -- the console's session cases on a scripted ipmitool: `Console/Open`, `Console/List` and `Console/Close`, the
# one session per host, its audit lines and its window, with no device contacted (sessions.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/sessions_tests.rs):
# open_tells_a_serial_page_how_long_to_wait_for_a_first_byte_and_a_screen_zero,
# an_open_session_is_listed_and_audited_without_contacting_the_device,
# a_second_session_for_a_host_is_busy_and_names_the_holder, an_unattached_session_ends_at_its_window,
# closing_a_host_without_a_session_is_no_session, an_open_is_checked_like_a_power_call,
# console_open_is_not_made_when_the_audit_line_cannot_be_appended.
#
# Differences from the Rust: the clock is the coordinator's manual clock (`at` of `rig`); session ids come from a counter the test
# gives the call (`CounterRandom`), which can be made to fail.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.console import (
    CloseConsoleRequest,
    ConsoleAddressSource,
    ConsoleKind,
    ConsoleRefusal,
    ListConsoleSessionsRequest,
    OpenConsoleRequest,
    OpenConsoleResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_coordinator_console.console import ConsoleRefused
from hostkeeper_coordinator_console.sessions import console_close, console_list, console_open
from hostkeeper_coordinator_console.testing import Fixture, MAC, NODE, caller, line, session_id


def _open(mut f: Fixture, who: Caller, host: String, reason: String) raises -> OpenConsoleResponse:
    return console_open(f.console, f.rig.c, f.enrolled, f.random, who, OpenConsoleRequest(host, reason))


def _refusal_of_open(mut f: Fixture, who: Caller, host: String, reason: String) -> Int:
    """The number of the refusal, -1 when the call was answered."""
    try:
        _ = console_open(f.console, f.rig.c, f.enrolled, f.random, who, OpenConsoleRequest(host, reason))
        return -1
    except why:
        return why.number


def _close_refusal(mut f: Fixture, who: Caller, host: String) -> Int:
    try:
        _ = console_close(f.console, f.rig.c, who, CloseConsoleRequest(host))
        return -1
    except why:
        return why.number


def _list_refusal(mut f: Fixture, who: Caller) -> Int:
    try:
        _ = console_list(f.console, f.rig.c, who, ListConsoleSessionsRequest())
        return -1
    except why:
        return why.number


def _hosts(mut f: Fixture, who: String) raises -> List[String]:
    var listed = console_list(f.console, f.rig.c, caller(who), ListConsoleSessionsRequest())
    var out = List[String]()
    for i in range(len(listed.sessions)):
        out.append(listed.sessions[i].host_id)
    return out^


def _quiet(mut f: Fixture, host: String) raises -> Int:
    var answer = _open(f, caller("alice"), host, "look")
    _ = console_close(f.console, f.rig.c, caller("alice"), CloseConsoleRequest(host))
    return Int(answer.quiet_secs)


# Proves: an open of a serial console tells the page how long to wait for a first byte (the quiet the coordinator is set to) and an
# open of a Mac's screen says 0.
# Catches: a screen page told to wait for a byte that never comes, and a quiet that ignores the flag.
def test_open_tells_a_serial_page_how_long_to_wait_for_a_first_byte_and_a_screen_zero() raises:
    var f = Fixture("console-open-quiet")
    assert_equal(_quiet(f, String(NODE)), 10)
    assert_equal(_quiet(f, String(MAC)), 0)
    f.console.quiet_secs = 45
    assert_equal(_quiet(f, String(NODE)), 45)
    assert_equal(_quiet(f, String(MAC)), 0)


# Proves: an open writes its audit line (reason trimmed, session id, kind) and lists the session with its opener, reason and
# attachment, answers the kind, the id, the window and the address from the targets file, and reaches no device.
# Catches: a session opened without its line, and an open that dials or runs the tool before anything is attached.
def test_an_open_session_is_listed_and_audited_without_contacting_the_device() raises:
    var f = Fixture("console-open")
    f.rig.at(2010)
    var serial = _open(f, caller("bob"), String(NODE), " boot order ")
    assert_equal(serial.kind.value, ConsoleKind.CONSOLE_KIND_SERIAL)
    assert_equal(serial.session, session_id(1))
    assert_equal(Int(serial.expires_in_secs), 30)
    assert_equal(Int(serial.quiet_secs), 10)
    assert_equal(serial.address.value().address, "192.0.2.12")
    assert_equal(serial.address.value().source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_TARGETS_FILE)
    var screen = _open(f, caller("alice"), String(MAC), "login stuck")
    assert_equal(screen.kind.value, ConsoleKind.CONSOLE_KIND_SCREEN)
    var listed = console_list(f.console, f.rig.c, caller("bob"), ListConsoleSessionsRequest())
    assert_equal(len(listed.sessions), 2)
    assert_equal(listed.sessions[0].host_id, MAC)
    assert_equal(listed.sessions[0].kind.value, ConsoleKind.CONSOLE_KIND_SCREEN)
    assert_equal(listed.sessions[0].opened_by, "alice")
    assert_false(listed.sessions[0].attached)
    assert_equal(listed.sessions[0].reason, "login stuck")
    assert_equal(listed.sessions[1].host_id, NODE)
    assert_equal(listed.sessions[1].kind.value, ConsoleKind.CONSOLE_KIND_SERIAL)
    assert_equal(listed.sessions[1].opened_by, "bob")
    assert_equal(listed.sessions[1].reason, "boot order")
    assert_true(listed.sessions[0].opened_unix > 0 and listed.sessions[1].opened_unix > 0)
    var lines = f.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], line("bob", "console_open", NODE, String("boot order; session=", session_id(1), "; kind=serial")))
    assert_equal(lines[1], line("alice", "console_open", MAC, String("login stuck; session=", session_id(2), "; kind=screen")))
    assert_equal(len(f.tool.seen()), 0)
    assert_equal(len(f.console.dial.dialled()), 0)


# Proves: a second session for a host is `console_busy`, and one past the cap is `too_many_sessions`, each audited as a denial
# with its cause; the list names the holder; a close of the host's session writes its `console_close` line under the closer's name
# and lets the next open in.
# Catches: two holders of one console, a cap that does not count, and a close that leaves the host taken.
def test_a_second_session_for_a_host_is_busy_and_names_the_holder() raises:
    var f = Fixture("console-open-busy", 1, 30)
    _ = _open(f, caller("alice"), String(NODE), "first")
    assert_equal(_refusal_of_open(f, caller("bob"), String(NODE), "second"), ConsoleRefusal.CONSOLE_REFUSAL_CONSOLE_BUSY)
    assert_equal(_refusal_of_open(f, caller("bob"), String(MAC), "third"), ConsoleRefusal.CONSOLE_REFUSAL_TOO_MANY_SESSIONS)
    var listed = console_list(f.console, f.rig.c, caller("bob"), ListConsoleSessionsRequest())
    assert_equal(len(listed.sessions), 1)
    assert_equal(listed.sessions[0].opened_by, "alice")
    _ = console_close(f.console, f.rig.c, caller("bob"), CloseConsoleRequest(String(NODE)))
    _ = _open(f, caller("bob"), String(NODE), "again")
    var lines = f.lines()
    assert_equal(lines[1], line("bob", "console_denied", NODE, "second; call=open; cause=console_busy"))
    assert_equal(lines[2], line("bob", "console_denied", MAC, "third; call=open; cause=too_many_sessions"))
    assert_equal(
        lines[3],
        line(
            "bob",
            "console_close",
            NODE,
            String("session=", session_id(1), "; kind=serial; opened_by=alice; cause=closed; ended_unix=", f.rig.c.core.ops.unix_now()),
        ),
    )


# Proves: a session that is not attached ends at its window (still listed one second before, gone at it) with a
# `console_close` line of the coordinator whose end time is the open time plus the window; closing it then is `no_session`.
# Catches: a window that is off by one, an unattached session that holds its host for ever, and a line under the wrong name.
def test_an_unattached_session_ends_at_its_window() raises:
    var f = Fixture("console-open-window", 8, 30)
    _ = _open(f, caller("alice"), String(NODE), "watch the boot")
    var opened_unix = console_list(f.console, f.rig.c, caller("alice"), ListConsoleSessionsRequest()).sessions[0].opened_unix
    f.rig.at(2029)
    assert_equal(len(_hosts(f, "alice")), 1)
    f.rig.at(2030)
    assert_equal(len(_hosts(f, "alice")), 0)
    assert_equal(
        f.lines()[1],
        line(
            "coordinator",
            "console_close",
            NODE,
            String("session=", session_id(1), "; kind=serial; opened_by=alice; cause=not_attached; ended_unix=", opened_unix + 30),
        ),
    )
    assert_equal(_close_refusal(f, caller("alice"), String(NODE)), ConsoleRefusal.CONSOLE_REFUSAL_NO_SESSION)


# Proves: closing a host that has no session is `no_session` and is audited with no reason; a bad host id is an invalid request
# that is not audited.
# Catches: a close that is silent when it finds nothing.
def test_closing_a_host_without_a_session_is_no_session() raises:
    var f = Fixture("console-close-none")
    assert_equal(_close_refusal(f, caller("bob"), String(NODE)), ConsoleRefusal.CONSOLE_REFUSAL_NO_SESSION)
    assert_equal(_close_refusal(f, caller("bob"), String("Bad Id")), ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    var lines = f.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], line("bob", "console_denied", NODE, "call=close; cause=no_session"))


# Proves: an open is checked like a power call: a missing, long or control-character reason and a bad host id are refused with no
# audit line; an unknown host is `host_not_found`, a Mac with no data MAC address `no_address`, each audited as a denial; a CI
# token is forbidden, no token unauthorized and an operator the file does not name has no access, for open, list and close.
# Catches: a path into the console that skips the checks of the others.
def test_an_open_is_checked_like_a_power_call() raises:
    var f = Fixture("console-open-checks")
    f.add_mac_record("mac-02", "a8:5e:45:00:00:09", "C02X2")
    f.add_mac_host("mac-02", "C02X2")
    f.add_mac_record("mac-03", "", "C02X3")
    f.add_mac_host("mac-03", "C02X3")
    var alice = caller("alice")
    var long = String("")
    for _ in range(257):
        long += "r"
    assert_equal(_refusal_of_open(f, alice, String(NODE), ""), ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED)
    assert_equal(_refusal_of_open(f, alice, String(NODE), long), ConsoleRefusal.CONSOLE_REFUSAL_REASON_TOO_LONG)
    assert_equal(_refusal_of_open(f, alice, String(NODE), "a\x07b"), ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    assert_equal(_refusal_of_open(f, alice, "NOT A HOST", "x"), ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    assert_equal(len(f.lines()), 0)
    assert_equal(_refusal_of_open(f, alice, "node-99", "x"), ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND)
    assert_equal(_refusal_of_open(f, alice, "mac-02", "x"), ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    assert_equal(_refusal_of_open(f, alice, "mac-03", "x"), ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    var who = List[Caller]()
    who.append(Caller.ci())
    who.append(Caller.anonymous())
    who.append(caller("carol"))
    var wanted = List[Int]()
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_UNAUTHORIZED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    for i in range(3):
        assert_equal(_refusal_of_open(f, who[i], String(NODE), "x"), wanted[i])
        assert_equal(_list_refusal(f, who[i]), wanted[i])
        assert_equal(_close_refusal(f, who[i], String(NODE)), wanted[i])
    assert_equal(len(f.lines()), 3)


# Proves: an open is refused as `audit_unavailable` when its line cannot be appended, and as `store_failed` when no session id can
# be drawn; neither leaves a session behind.
# Catches: a session that exists with no record of who opened it, and one with no id.
def test_console_open_is_not_made_when_the_audit_line_cannot_be_appended() raises:
    var f = Fixture("console-open-no-audit")
    f.rig.fake.refuse(audit_failure())
    assert_equal(_refusal_of_open(f, caller("alice"), String(NODE), "x"), ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(len(_hosts(f, "alice")), 0)
    var g = Fixture("console-open-no-random")
    g.random.fail()
    assert_equal(_refusal_of_open(g, caller("alice"), String(NODE), "x"), ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    assert_equal(len(_hosts(g, "alice")), 0)


# Proves: an open while the enrollment store cannot be read is refused `store_failed` (not `host_not_found`) and leaves no session; a
# refusal number no refusal has is named `unspecified`.
# Catches: a lost store that is answered as an unknown host, which would send the operator to the inventory.
def test_a_host_record_that_cannot_be_read_is_store_failed() raises:
    var f = Fixture("console-open-store-lost")
    f.enrolled.break_reads()
    assert_equal(_refusal_of_open(f, caller("alice"), String(NODE), "x"), ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    assert_equal(len(_hosts(f, "alice")), 0)
    assert_equal(ConsoleRefused(-1).token(), "unspecified")
    assert_equal(ConsoleRefused(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED).token(), "store_failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
