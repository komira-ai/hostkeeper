# =============================================================================
# test_probe.mojo -- `Console/Probe` on a scripted ipmitool: a serial console read for a window and classified, the payload
# deactivated and the session closed after it, the refusals of a probe that reads nothing, and the window's bounds (probe.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/probe_tests.rs): a_login_prompt_is_found_without_typing_and_the_session_is_cleaned_up,
# a_host_that_says_nothing_is_silent, a_boot_read_whole_shows_the_firmware_the_kernel_and_the_prompt, the_read_ends_at_its_byte_count,
# the_read_ends_at_its_wait, a_failed_read_still_closes_and_deactivates, a_device_not_reached_is_refused_and_its_session_closed,
# a_device_that_fails_before_any_byte_is_refused_not_silent, only_a_devices_own_causes_are_its_failure,
# an_operators_close_ends_the_probe, a_refused_probe_is_refused_and_audited_as_open_is, a_window_out_of_its_bounds_is_invalid,
# a_device_not_reached_is_the_refusal_of_its_cause, a_session_that_cannot_be_attached_ends_at_once.
#
# Not ported: the_runtimes_timer_passes_at_its_duration_and_not_before tests the Rust runtime's sleep; there is no timer here, the
# probe reads the coordinator's clock (seconds), so the wait and the quiet time are counted by the tests' clock. The Rust tests that
# read the armed durations (`timers.durations()`) are replaced by the clock: the quiet time is at its second and not before.
#
# Differences from the Rust: the probe is stepped (`ProbeRun.step`), not awaited, and a test moves the clock with `at` of `rig`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.close import Close
from hostkeeper_console.scripted import SolHost, Seen, one, three, two
from hostkeeper_console.sol import SOL_DEACTIVATE
from hostkeeper_proto.console import (
    CloseConsoleRequest,
    ConsoleProbeClass,
    ConsoleProbeEnd,
    ConsoleRefusal,
    ListConsoleSessionsRequest,
    OpenConsoleRequest,
    ProbeConsoleRequest,
    ProbeConsoleResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_console.console import ConsoleRefused
from hostkeeper_coordinator_console.probe import (
    DEFAULT_MAX_BYTES,
    MAX_WAIT_SECS,
    MOST_BYTES,
    ProbeRun,
    Window,
    device_failure,
    probe_begin,
    unreached,
)
from hostkeeper_coordinator_console.sessions import console_close, console_list, console_open
from hostkeeper_coordinator_console.testing import (
    Fixture,
    MAC,
    NODE,
    NODE_BMC_ANSWER,
    caller,
    line,
    session_id,
)

comptime BANNER = "[SOL Session operational.  Use \xff? for help]\n"
comptime INFO = "Volatile Bit Rate (kbps)        : 115.2\nNon-Volatile Bit Rate (kbps)    : 115.2\n"
comptime NO_SESSION = "Error: Unable to establish IPMI v2 / RMCP+ session\n"
comptime BASE = 2000
comptime _LOGIN = ConsoleProbeClass.CONSOLE_PROBE_CLASS_LOGIN_PROMPT
comptime _SILENT = ConsoleProbeClass.CONSOLE_PROBE_CLASS_SILENT
comptime _KERNEL = ConsoleProbeClass.CONSOLE_PROBE_CLASS_KERNEL_OUTPUT
comptime _FIRMWARE = ConsoleProbeClass.CONSOLE_PROBE_CLASS_FIRMWARE_OUTPUT
comptime _OTHER = ConsoleProbeClass.CONSOLE_PROBE_CLASS_OTHER_OUTPUT


def _request(host: String) -> ProbeConsoleRequest:
    return ProbeConsoleRequest(host, "probe it", 60, 5, 0)


def _serial(f: Fixture) -> SolHost:
    var host = f.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", INFO))
    f.tool.session(two(String(NODE_BMC_ANSWER), ""))
    return host^


def _asked(f: Fixture) -> List[String]:
    var out = List[String]()
    var seen = f.tool.seen()
    for i in range(len(seen)):
        if seen[i].kind == Seen.OPEN:
            out.append(String("open escape=", "some" if seen[i].escape else "none"))
        elif seen[i].kind == Seen.ASK:
            out.append(seen[i].command)
        else:
            out.append("closed")
    return out^


def _deactivated(f: Fixture) -> Bool:
    for item in _asked(f):
        if item == String(SOL_DEACTIVATE):
            return True
    return False


def _activated_then_deactivated(f: Fixture) -> Bool:
    """Whether the tool was opened to activate, then opened again to deactivate, with nothing between that the Rust test's list
    of commands does not have (twelve entries, the second open with the escape)."""
    var asked = _asked(f)
    return len(asked) == 11 and asked[5] == "open escape=some" and asked[9] == String(SOL_DEACTIVATE)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _begin(mut f: Fixture, who: String, request: ProbeConsoleRequest) raises ConsoleRefused -> ProbeRun:
    return probe_begin(f.console, f.rig.c, f.enrolled, f.random, caller(who), request)


def _steps(mut f: Fixture, mut p: ProbeRun, rounds: Int = 6) -> Bool:
    for _ in range(rounds):
        if p.step(f.console, f.rig.c, f.enrolled):
            return True
    return False


def _refusal(mut f: Fixture, who: String, request: ProbeConsoleRequest) -> Int:
    """The refusal of a whole probe (begun and stepped to its end), or -1."""
    try:
        var p = _begin(f, who, request)
        _ = _steps(f, p, 60)
        _ = p.response()
        return -1
    except why:
        return why.number


def _listed_none(mut f: Fixture) raises -> Bool:
    return len(console_list(f.console, f.rig.c, caller("alice"), ListConsoleSessionsRequest()).sessions) == 0


def _finding(answer: ProbeConsoleResponse, at: Int, class_value: Int, evidence: String) raises:
    assert_equal(answer.findings[at].class_.value, class_value)
    assert_equal(answer.findings[at].evidence, evidence)


def _last(f: Fixture) raises -> String:
    var lines = f.lines()
    return lines[len(lines) - 1]


def _reason(cause: String, to_client: Int, secs: Int = 0) -> String:
    return String(
        "session=", session_id(1), "; kind=serial; opened_by=alice; cause=", cause, "; secs=", secs, "; to_device=0; to_client=", to_client
    )


def _without_ended(text: String) -> String:
    var kept = List[String]()
    var parts = text.split("; ")
    for i in range(len(parts)):
        if not String(parts[i]).startswith("ended_unix="):
            kept.append(String(parts[i]))
    return String("; ").join(kept)


def _reason_of(text: String) -> String:
    var parts = text.split(" | ")
    return String(parts[3])


# Proves: a probe of a host at its login prompt answers `login_prompt` with the prompt's line as its evidence (the banner not a
# finding), the bytes read without the banner, its end `quiet` at the second it was asked for and not before, its cause `client_left`;
# the host was sent no byte; the payload was activated then deactivated, the session is gone from the list, and the two lines are
# `console_open` with the reason and `console_close` by the operator with no byte to the device.
# Catches: a probe that presses Enter to wake the prompt, one that leaves the payload active or the session listed, a quiet time
# that ends a second early, and a close line that is not the operator's.
def test_a_login_prompt_is_found_without_typing_and_the_session_is_cleaned_up() raises:
    var f = Fixture("probe-login")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    var said = "\r\nUbuntu 24.04.1 LTS node-02 ttyS1\r\n\r\nnode-02 login: "
    _ = host.say(_bytes(String(BANNER, said)))
    assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 4)
    assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 5)
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(len(answer.findings), 1)
    _finding(answer, 0, _LOGIN, "node-02 login:")
    assert_false(answer.from_boot)
    assert_equal(Int(answer.bytes_read), len(said.as_bytes()))
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_QUIET)
    assert_equal(answer.cause, "client_left")
    assert_false(Bool(host.take_typed()))
    assert_true(_activated_then_deactivated(f))
    assert_true(_listed_none(f))
    var lines = f.lines()
    assert_equal(len(lines), 2)
    assert_true(lines[0].startswith("alice | console_open | node-02 |"))
    assert_true(lines[1].startswith("alice | console_close | node-02 |"))
    assert_equal(_reason_of(lines[0]), String("probe it; session=", session_id(1), "; kind=serial"))
    assert_equal(_without_ended(_reason_of(lines[1])), _reason("client_left", len(said.as_bytes()), 5))


# Proves: a host that says nothing is `silent` with no evidence and no byte read, the read ends at its quiet time, and the payload
# is still deactivated and the session gone.
# Catches: a probe that calls a host with no output anything but silent, or that skips the clean-up when it read nothing.
def test_a_host_that_says_nothing_is_silent() raises:
    var f = Fixture("probe-silent")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 5)
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(len(answer.findings), 1)
    _finding(answer, 0, _SILENT, "")
    assert_equal(Int(answer.bytes_read), 0)
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_QUIET)
    assert_false(Bool(host.take_typed()))
    assert_true(_activated_then_deactivated(f))
    assert_true(_listed_none(f))


# Proves: a read in pieces shows the firmware, the kernel and the prompt, in that order, `from_boot`, with every byte counted.
# Catches: a piece lost or split by the bridge, and a boot not recognised across pieces.
def test_a_boot_read_whole_shows_the_firmware_the_kernel_and_the_prompt() raises:
    var f = Fixture("probe-boot")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    var pieces = List[String]()
    pieces.append("\x1b[2J\x1b[1;1HPress <DEL> to run setup\r\n")
    pieces.append("[    0.000000] Linux version 6.8.0-49-generic\r\n[    1.204211] ata1: SATA link up\r\n")
    pieces.append("node-02 login: ")
    var total = 0
    for i in range(len(pieces)):
        _ = host.say(_bytes(pieces[i]))
        total += len(pieces[i].as_bytes())
        assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 5)
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(len(answer.findings), 3)
    _finding(answer, 0, _FIRMWARE, "Press <DEL> to run setup")
    _finding(answer, 1, _KERNEL, "[    0.000000] Linux version 6.8.0-49-generic")
    _finding(answer, 2, _LOGIN, "node-02 login:")
    assert_true(answer.from_boot)
    assert_equal(Int(answer.bytes_read), total)


# Proves: the read ends at its byte count (4 of 15 bytes, `max_bytes`), with the cause `client_left`, and the default count is 64 KiB.
# Catches: a read that takes more than it was asked for, and a count of 0 that reads nothing.
def test_the_read_ends_at_its_byte_count() raises:
    var f = Fixture("probe-bytes")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", ProbeConsoleRequest(String(NODE), "probe it", 60, 5, 4))
    assert_false(_steps(f, p, 3))
    _ = host.say(_bytes("abcdefgh login:"))
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(len(answer.findings), 1)
    _finding(answer, 0, _OTHER, "abcd")
    assert_equal(Int(answer.bytes_read), 4)
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_MAX_BYTES)
    assert_equal(answer.cause, "client_left")
    assert_true(_activated_then_deactivated(f))
    assert_equal(DEFAULT_MAX_BYTES, 65536)


# Proves: a host that keeps talking is read until the wait (60 s): the quiet time restarts with each byte, the read ends `wait`
# at the second and not before.
# Catches: a quiet time that does not restart, and a wait that is not counted from the start of the read.
def test_the_read_ends_at_its_wait() raises:
    var f = Fixture("probe-wait")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    for at in range(BASE + 3, BASE + 60, 3):
        f.rig.at(at)
        _ = host.say(_bytes("[ 4211.000001] eth0: link up\r\n"))
        assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 59)
    assert_false(_steps(f, p, 3))
    f.rig.at(BASE + 60)
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_WAIT)
    assert_false(answer.from_boot)
    assert_equal(answer.findings[0].class_.value, _KERNEL)
    assert_true(_activated_then_deactivated(f))


# Proves: a device that is lost in the middle of the read still answers what was read (`login_prompt`), its end `stream_ended`
# and its cause `device_unreachable`, the payload is deactivated and the session closed under the coordinator's name.
# Catches: a read whose bytes are thrown away by the failure after them, and a lost device that leaves its payload active.
def test_a_failed_read_still_closes_and_deactivates() raises:
    var f = Fixture("probe-lost")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    _ = host.say(_bytes("node-02 login: "))
    assert_false(_steps(f, p, 3))
    host.exit("Error: no response from BMC\n")
    assert_true(_steps(f, p))
    var answer = p.response()
    _finding(answer, 0, _LOGIN, "node-02 login:")
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_STREAM_ENDED)
    assert_equal(answer.cause, "device_unreachable")
    assert_true(_activated_then_deactivated(f))
    assert_true(_listed_none(f))
    assert_true(_last(f).startswith("coordinator | console_close"))


# Proves: a payload another session holds is refused `bmc_sol_busy`, an unreachable BMC `device_unreachable`, each with its session
# closed (cause in the line), the second under the coordinator's name, nothing deactivated.
# Catches: a device that was never reached answered as a silent host, and a foreign session deactivated.
def test_a_device_not_reached_is_refused_and_its_session_closed() raises:
    var f = Fixture("probe-sol-busy")
    f.tool.session(two(String(NODE_BMC_ANSWER), " 01 01 00\n"))
    assert_equal(_refusal(f, "alice", _request(String(NODE))), ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY)
    assert_equal(f.tool.unused(), 0)
    assert_false(_deactivated(f))
    assert_true(_listed_none(f))
    assert_true("cause=bmc_sol_busy;" in _last(f))

    var g = Fixture("probe-unreachable")
    g.tool.end_at_start(NO_SESSION)
    g.tool.end_at_start(NO_SESSION)
    assert_equal(_refusal(g, "alice", _request(String(NODE))), ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    assert_false(_deactivated(g))
    assert_true(_listed_none(g))
    assert_true(_last(g).startswith("coordinator | console_close"))
    assert_true("cause=device_unreachable;" in _last(g))


# Proves: a device that fails before any byte came is refused (`bmc_sol_busy` when the BMC took the payload, `device_unreachable`
# when it is gone, the latter deactivated), not answered as silent.
# Catches: a probe that reads nothing because the device failed and calls the host quiet.
def test_a_device_that_fails_before_any_byte_is_refused_not_silent() raises:
    var f = Fixture("probe-taken")
    f.rig.at(BASE)
    var host = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    host.exit("Error sending SOL data: FAIL\nSOL session closed by BMC\n")
    assert_true(_steps(f, p))
    var refusal = -1
    try:
        _ = p.response()
    except why:
        refusal = why.number
    assert_equal(refusal, ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY)
    assert_false(_deactivated(f))
    assert_true(_listed_none(f))
    assert_true("cause=bmc_sol_busy;" in _last(f))

    var g = Fixture("probe-gone")
    g.rig.at(BASE)
    var gone = _serial(g)
    var q = _begin(g, "alice", _request(String(NODE)))
    assert_false(_steps(g, q, 3))
    gone.exit("Error: no response from BMC\n")
    assert_true(_steps(g, q))
    refusal = -1
    try:
        _ = q.response()
    except why:
        refusal = why.number
    assert_equal(refusal, ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    assert_true(_activated_then_deactivated(g))
    assert_true(_listed_none(g))
    assert_true(_last(g).startswith("coordinator | console_close"))


# Proves: of every close, exactly the device's own (unreachable, sol busy, bmc busy, auth failed, address mismatch, bmc failed) is a
# device failure, and a cause that is no close (client_left, device_closed, protocol_error) is none.
# Catches: an idle or operator close taken for a failure of the device.
def test_only_a_devices_own_causes_are_its_failure() raises:
    var failures = List[Int]()
    for close in Close.all():
        var got = device_failure(close.token())
        if got:
            assert_equal(got.value().index, close.index)
            failures.append(close.index)
    assert_equal(len(failures), 6)
    var expected = List[Int]()
    expected.append(Close.DEVICE_UNREACHABLE.index)
    expected.append(Close.BMC_SOL_BUSY.index)
    expected.append(Close.BMC_BUSY.index)
    expected.append(Close.BMC_AUTH_FAILED.index)
    expected.append(Close.ADDRESS_MISMATCH.index)
    expected.append(Close.BMC_FAILED.index)
    for i in range(6):
        assert_equal(failures[i], expected[i])
    for other in ["client_left", "device_closed", "protocol_error"]:
        assert_false(Bool(device_failure(String(other))))


# Proves: an operator's close ends the probe `stream_ended` with the cause `closed_by_operator`, nothing found, the payload
# deactivated, the line the closer's.
# Catches: a close that waits for the probe's window, and one written under the prober's name.
def test_an_operators_close_ends_the_probe() raises:
    var f = Fixture("probe-closed")
    f.rig.at(BASE)
    _ = _serial(f)
    var p = _begin(f, "alice", _request(String(NODE)))
    assert_false(_steps(f, p, 3))
    _ = console_close(f.console, f.rig.c, caller("bob"), CloseConsoleRequest(String(NODE)))
    assert_true(_steps(f, p))
    var answer = p.response()
    assert_equal(answer.ended.value, ConsoleProbeEnd.CONSOLE_PROBE_END_STREAM_ENDED)
    assert_equal(answer.cause, "closed_by_operator")
    _finding(answer, 0, _SILENT, "")
    assert_true(_activated_then_deactivated(f))
    assert_true(_last(f).startswith("bob | console_close"))


# Proves: a probe is refused as an open is, with the same audit lines: an operator with no console access, an unknown host, a
# Mac (a screen: `no_bmc_mac`, audited as an open call), a host with a session open (`console_busy`, nothing sent to the tool), and
# a CI token (`forbidden`).
# Catches: a probe that is judged by other rules than an open, and one that is refused without the line.
def test_a_refused_probe_is_refused_and_audited_as_open_is() raises:
    var f = Fixture("probe-denied")
    var cases = List[Tuple[String, String, Int]]()
    cases.append((String("carol"), String(NODE), ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS))
    cases.append((String("alice"), String("node-99"), ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND))
    cases.append((String("alice"), String(MAC), ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC))
    for i in range(len(cases)):
        var who = cases[i][0]
        var host = cases[i][1]
        var before = len(f.lines())
        assert_equal(_refusal(f, who, _request(host)), cases[i][2])
        var probe_lines = List[String]()
        var all = f.lines()
        for j in range(before, len(all)):
            probe_lines.append(all[j])
        if host == String(MAC):
            assert_equal(len(probe_lines), 1)
            assert_equal(probe_lines[0], line("alice", "console_denied", String(MAC), "probe it; call=open; cause=no_bmc_mac"))
            continue
        var refusal = -1
        try:
            _ = console_open(f.console, f.rig.c, f.enrolled, f.random, caller(who), OpenConsoleRequest(host, "probe it"))
        except why:
            refusal = why.number
        assert_equal(refusal, cases[i][2])
        var open_lines = List[String]()
        all = f.lines()
        for j in range(before + len(probe_lines), len(all)):
            open_lines.append(all[j])
        assert_equal(len(probe_lines), len(open_lines))
        for j in range(len(probe_lines)):
            assert_equal(probe_lines[j], open_lines[j])
    assert_true(_listed_none(f))
    assert_equal(len(f.console.dial.dialled()), 0)

    _ = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(NODE), "probe it"))
    var before = len(f.lines())
    assert_equal(_refusal(f, "alice", _request(String(NODE))), ConsoleRefusal.CONSOLE_REFUSAL_CONSOLE_BUSY)
    assert_equal(len(f.lines()), before + 1)
    assert_equal(len(f.tool.seen()), 0)

    var ci = -1
    try:
        _ = probe_begin(f.console, f.rig.c, f.enrolled, f.random, Caller.ci(), _request(String(NODE)))
    except why:
        ci = why.number
    assert_equal(ci, ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN)


# Proves: a wait of 0 or over 900, or more than 1 MiB, is `invalid_request` (and a stranger is told `no_console_access` first),
# nothing is audited or opened; the widest and the narrowest windows are taken as they are, with the defaults for quiet and count.
# Catches: a window with no bound, a bound that is off by one, and a request judged before the caller's rights.
def test_a_window_out_of_its_bounds_is_invalid() raises:
    var f = Fixture("probe-window")
    var bad = List[ProbeConsoleRequest]()
    bad.append(ProbeConsoleRequest(String(NODE), "probe it", 0, 5, 0))
    bad.append(ProbeConsoleRequest(String(NODE), "probe it", UInt32(MAX_WAIT_SECS + 1), 5, 0))
    bad.append(ProbeConsoleRequest(String(NODE), "probe it", 60, 5, UInt32(MOST_BYTES + 1)))
    for i in range(len(bad)):
        assert_equal(_refusal(f, "alice", bad[i]), ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
        assert_equal(_refusal(f, "carol", bad[i]), ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    assert_equal(len(f.lines()), 0)
    assert_true(_listed_none(f))

    var widest = Window.of(ProbeConsoleRequest(String(NODE), "probe it", UInt32(MAX_WAIT_SECS), 0, UInt32(MOST_BYTES)), 10)
    assert_equal(widest.wait, 900)
    assert_equal(widest.quiet, 10)
    assert_equal(widest.max_bytes, 1 << 20)
    var narrowest = Window.of(ProbeConsoleRequest(String(NODE), "probe it", 1, 1, 0), 10)
    assert_equal(narrowest.wait, 1)
    assert_equal(narrowest.quiet, 1)
    assert_equal(narrowest.max_bytes, 65536)


# Proves: each close is the refusal of its cause: the BMC's (sol busy, busy, auth failed, mismatch, failed) each its own, a
# revoked token `no_console_access`, everything else `device_unreachable`.
# Catches: a cause mapped to another's refusal.
def test_a_device_not_reached_is_the_refusal_of_its_cause() raises:
    var expected = List[Int]()
    var u = ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE
    expected.append(u)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED)
    expected.append(u)
    expected.append(u)
    expected.append(u)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH)
    expected.append(u)
    expected.append(u)
    expected.append(u)
    expected.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED)
    var all = Close.all()
    assert_equal(len(all), 13)
    for i in range(13):
        assert_equal(unreached(all[i]).number, expected[i])


# Proves: a session that cannot be attached (a window of 0 s: it is already expired) ends at once with `store_failed`, nothing is
# sent to the tool, the two lines are `console_open` and `console_close` under the coordinator's name with the cause
# `not_attached`, and the host has no session left.
# Catches: a session left in the table by a probe that could not attach to it.
def test_a_session_that_cannot_be_attached_ends_at_once() raises:
    var f = Fixture("probe-no-window", window_secs=0)
    assert_equal(_refusal(f, "alice", _request(String(NODE))), ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    assert_equal(len(f.tool.seen()), 0)
    var lines = f.lines()
    assert_equal(len(lines), 2)
    assert_true(lines[0].startswith("alice | console_open"))
    assert_true(lines[1].startswith("coordinator | console_close"))
    assert_true("cause=not_attached;" in lines[1])
    assert_false(Bool(f.console.table.sessions.get(String(NODE))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
