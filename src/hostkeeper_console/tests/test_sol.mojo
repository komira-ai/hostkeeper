# =============================================================================
# test_sol.mojo -- a serial console through the BMC, over the scripted double of the `ipmitool` port (sol.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/sol_tests.rs): sol_activates_in_the_checked_session_with_the_escape_byte,
# a_foreign_sol_holder_is_bmc_sol_busy_and_is_not_deactivated, a_wrong_bit_rate_is_set_to_115_2_before_the_activation,
# the_activation_refuses_before_its_checks_pass, sol_deactivates_after_the_mac_read, an_ended_stream_names_its_cause.
#
# Differences from the Rust: the streams are the `Activation` port's `write_some` and `read_some`, and the host's end is the
# `SolHost` of the scripted double, whose queues never wait (see scripted.mojo); a write the tool's queue has no room for is taken
# as 0 bytes, and a read with nothing said is `NOTHING_YET`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ
from hostkeeper_console.bmc_types import BmcError, Step
from hostkeeper_console.ipmi import Activation, DeviceError, NOTHING_YET, ShellError, ToolText
from hostkeeper_console.rig import (
    Fixture,
    MAC_ANSWER,
    NO_SESSION,
    OTHER_MAC_ANSWER,
    activation,
    asked,
    opened,
    show,
)
from hostkeeper_console.scripted import Answer, Scripted, Seen, one, three, two
from hostkeeper_console.sol import (
    BIT_RATE,
    PAYLOAD_STATUS,
    SOL_DEACTIVATE,
    SOL_INFO,
    activate_sol,
    bit_rate_repairs,
    deactivate_sol,
    ended,
    payload_active,
    taken,
)


def info(volatile: String, stored: String) -> String:
    """`sol info` with the two bit rates `volatile` and `stored`."""
    return String(
        "Set in progress                 : set-complete\nEnabled                         : true\n",
        "Volatile Bit Rate (kbps)        : ",
        volatile,
        "\nNon-Volatile Bit Rate (kbps)    : ",
        stored,
        "\nPayload Port                    : 623\n",
    )


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _sol_error(fixture: Fixture) -> BmcError:
    try:
        var streams = activate_sol(fixture.bmc())
        _ = streams^
    except e:
        return e
    return BmcError(-1)


# Proves: the checks are one shell session that reads the MAC, then the payload's status, then `sol info`, and ends; then the
# activation is a run of its own, `sol activate` and not `shell`, with the escape byte 0xff, handed over as its streams: what the
# host says is read from it and what is written reaches the host; ending it answers the tool's standard error; nothing is set
# when both rates are 115.2.
# Catches: a payload taken without its status read first, an activation inside a shell (whose prompt would take a client's bytes
# as commands once the SOL ended), an activation without the escape byte (the default `~.` would let any client end the
# session), and a rate set that was not needed.
def test_sol_activates_in_the_checked_session_with_the_escape_byte() raises:
    var fixture = Fixture()
    var host = fixture.tool.sol_session(three(MAC_ANSWER, " 01 00 00\n", info(BIT_RATE, BIT_RATE)))
    var streams = activate_sol(fixture.bmc())
    var want = List[Seen]()
    want.append(opened(False))
    want.append(asked(MAC_READ))
    want.append(asked(PAYLOAD_STATUS))
    want.append(asked(SOL_INFO))
    want.append(Seen.closed())
    want.append(activation())
    assert_true(fixture.tool.seen() == want, show(fixture.tool.seen()))

    assert_equal(streams.write_some(_bytes("root\r")), 5)
    var typed = host.take_typed()
    assert_true(Bool(typed))
    assert_equal(String(unsafe_from_utf8=Span(typed.value())), "root\r")
    assert_true(host.say(_bytes("login: ")))
    var got = List[UInt8]()
    assert_equal(streams.read_some(got, 4), 4)
    assert_equal(String(unsafe_from_utf8=Span(got)), "logi")
    var rest = List[UInt8]()
    assert_equal(streams.read_some(rest, 4), 3)
    assert_equal(String(unsafe_from_utf8=Span(rest)), "n: ")
    assert_equal(streams.read_some(rest, 4), NOTHING_YET)
    host.exit("SOL session closed by BMC\n")
    assert_true(host.say(_bytes("after the end")))
    assert_equal(streams.read_some(rest, 4), 0)
    assert_equal(streams.end().as_str(), "SOL session closed by BMC\n")
    var seen = fixture.tool.seen()
    assert_true(seen[len(seen) - 1] == Seen.closed())
    var refused = False
    try:
        _ = streams.write_some(_bytes("x"))
    except e:
        refused = True
    assert_true(refused)


# Proves: a payload whose status shows an active instance is `bmc_sol_busy` and the session ends right after the status: no `sol
# info`, no `sol activate`, no `sol deactivate` (a holder outside the coordinator keeps its payload); a status that cannot be read
# fails at its step.
# Catches: a lab user's SOL session taken over (on this firmware a second activate takes the payload), or deactivated by the
# coordinator.
def test_a_foreign_sol_holder_is_bmc_sol_busy_and_is_not_deactivated() raises:
    var answers = List[String]()
    var expected = List[BmcError]()
    answers.append(" 01 01 00\n")
    expected.append(BmcError(BmcError.SOL_BUSY))
    answers.append(" 01 00 80\n")
    expected.append(BmcError(BmcError.SOL_BUSY))
    answers.append("Unable to send RAW command\n")
    expected.append(BmcError.failed(Step.PAYLOAD_STATUS))
    for i in range(len(answers)):
        var fixture = Fixture()
        fixture.tool.session(two(MAC_ANSWER, answers[i]))
        assert_true(_sol_error(fixture) == expected[i], answers[i])
        var want = List[Seen]()
        want.append(opened(False))
        want.append(asked(MAC_READ))
        want.append(asked(PAYLOAD_STATUS))
        want.append(Seen.closed())
        assert_true(fixture.tool.seen() == want, show(fixture.tool.seen()))


# Proves: each bit rate that is not 115.2 is set, the volatile and the stored one each by its own command, in the checks' session
# before the activation; a rate `sol info` does not give is left alone.
# Catches: a console at another bit rate than the host's port, which shows nothing readable.
def test_a_wrong_bit_rate_is_set_to_115_2_before_the_activation() raises:
    var fixture = Fixture()
    var answers = three(MAC_ANSWER, " 01 00 00\n", info("9.6", "19.2"))
    answers.append("")
    answers.append("")
    var host = fixture.tool.sol_session(answers)
    var streams = activate_sol(fixture.bmc())
    _ = streams^
    _ = host^
    var seen = fixture.tool.seen()
    var want = List[Seen]()
    want.append(asked(SOL_INFO))
    want.append(asked("sol set volatile-bit-rate 115.2"))
    want.append(asked("sol set non-volatile-bit-rate 115.2"))
    want.append(Seen.closed())
    want.append(activation())
    var tail = List[Seen]()
    for i in range(3, len(seen)):
        tail.append(seen[i].copy())
    assert_true(tail == want, show(seen))
    var stored = bit_rate_repairs(info(BIT_RATE, "9.6"))
    assert_equal(len(stored), 1)
    assert_equal(stored[0], "sol set non-volatile-bit-rate 115.2")
    assert_equal(len(bit_rate_repairs("Enabled : true\n")), 0)
    var noisy = bit_rate_repairs(String("a line with no colon\n", info("9.6", BIT_RATE)))
    assert_equal(len(noisy), 1)
    assert_equal(noisy[0], "sol set volatile-bit-rate 115.2")
    assert_equal(len(bit_rate_repairs(info(BIT_RATE, BIT_RATE))), 0)


# Proves: the activation refuses as every BMC call does before its checks pass: another MAC sends nothing after the MAC read, a
# full BMC is busy, a tool that cannot be started for the activation fails at the start, and a session lost at its MAC read is
# unreachable.
# Catches: a payload read or activated at a BMC whose MAC is not the host's.
def test_the_activation_refuses_before_its_checks_pass() raises:
    var mismatch = Fixture()
    mismatch.tool.session(one(OTHER_MAC_ANSWER))
    assert_true(_sol_error(mismatch) == BmcError(BmcError.ADDRESS_MISMATCH))
    assert_equal(len(mismatch.tool.seen()), 3)

    var busy = Fixture()
    busy.tool.end_at_start("Error: insufficient resources for session\n")
    assert_true(_sol_error(busy) == BmcError(BmcError.BUSY))

    var missing = Fixture()
    missing.tool.session(three(MAC_ANSWER, " 01 00 00\n", info(BIT_RATE, BIT_RATE)))
    assert_true(_sol_error(missing) == BmcError.failed(Step.START))

    var lost = Fixture()
    var script = List[Answer]()
    script.append(Answer.said(String(MAC_ANSWER)))
    script.append(Answer.error_of(ShellError.ended(ToolText(String(NO_SESSION)))))
    lost.tool.session_with(script^)
    lost.tool.end_at_start(String(NO_SESSION))
    assert_true(_sol_error(lost) == BmcError(BmcError.UNREACHABLE))


# Proves: the deactivation is a session of its own, without the escape byte, that reads the MAC and then sends `sol deactivate`;
# at a BMC with another MAC it sends nothing.
# Catches: a payload left active after the coordinator's stream ended, which holds the host `bmc_sol_busy` until someone
# deactivates it by hand, and a deactivate sent to the wrong BMC.
def test_sol_deactivates_after_the_mac_read() raises:
    var fixture = Fixture()
    fixture.tool.session(two(MAC_ANSWER, ""))
    deactivate_sol(fixture.bmc())
    var want = List[Seen]()
    want.append(opened(False))
    want.append(asked(MAC_READ))
    want.append(asked(SOL_DEACTIVATE))
    want.append(Seen.closed())
    assert_true(fixture.tool.seen() == want, show(fixture.tool.seen()))
    var other = Fixture()
    other.tool.session(one(OTHER_MAC_ANSWER))
    var mismatch = BmcError(-1)
    try:
        deactivate_sol(other.bmc())
    except e:
        mismatch = e
    assert_true(mismatch == BmcError(BmcError.ADDRESS_MISMATCH))


# Proves: a stream that the BMC ended for another session is `bmc_sol_busy`, in any case of the tool's text; an activation whose
# session could not be opened is `bmc_busy` or `bmc_auth_failed` as its text says; any other end is `device_unreachable`. The
# payload status reads its three bytes only.
# Catches: a payload another session took reported as a dead BMC, and the coordinator then deactivating that session's payload.
def test_an_ended_stream_names_its_cause() raises:
    assert_true(
        ended(ToolText(String("Error sending SOL data: FAIL\nSOL Session closed by BMC\n")))
        == BmcError(BmcError.SOL_BUSY)
    )
    assert_true(taken(ToolText(String("SOL SESSION CLOSED BY BMC"))))
    assert_false(taken(ToolText(String("SOL session closed"))))
    assert_true(ended(ToolText(String(""))) == BmcError(BmcError.UNREACHABLE))
    assert_true(ended(ToolText(String("insufficient resources for session\n"))) == BmcError(BmcError.BUSY))
    assert_true(ended(ToolText(String("RAKP 2 HMAC is invalid\n"))) == BmcError(BmcError.AUTH_FAILED))
    assert_true(ended(ToolText(String("Error: no response\n"))) == BmcError(BmcError.UNREACHABLE))
    var idle = payload_active(" 01 00 00")
    assert_true(Bool(idle) and not idle.value())
    assert_false(Bool(payload_active(" 01 00 00 00")))
    assert_false(Bool(payload_active("")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
