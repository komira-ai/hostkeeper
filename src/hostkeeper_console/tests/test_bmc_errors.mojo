# =============================================================================
# test_bmc_errors.mojo -- the errors of a BMC call: a session that does not open, is refused, or is lost (bmc.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/bmc_tests.rs): a_wrong_password_maps_to_bmc_auth_failed_without_the_tools_text,
# a_bmc_that_does_not_answer_is_unreachable, a_full_bmc_is_busy_and_a_missing_tool_fails_at_the_start,
# a_session_lost_or_unread_midway_sends_nothing_more.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_console.bmc import MAC_READ
from hostkeeper_console.bmc_types import BmcError, PowerAction, Step
from hostkeeper_console.ipmi import ShellError, ToolText
from hostkeeper_console.rig import Fixture, MAC_ANSWER, NO_SESSION, asked, opened, show
from hostkeeper_console.scripted import Answer, Seen, one, two


def _power_error(fixture: Fixture, action: PowerAction) -> BmcError:
    try:
        _ = fixture.bmc().power(action)
    except e:
        return e
    return BmcError(-1)


def _seen(a: Seen, b: Seen = Seen.closed(), c: Seen = Seen.closed(), count: Int = 2) -> List[Seen]:
    var out = List[Seen]()
    out.append(a.copy())
    if count > 1:
        out.append(b.copy())
    if count > 2:
        out.append(c.copy())
    return out^


# Proves: a session the BMC refuses for the credential is `bmc_auth_failed`, told by the one run with `-v` that sends no command,
# and the error's text is exactly its token, with nothing of the tool's text (which holds the user name).
# Catches: a wrong password told as an unreachable BMC, the tool's text in an answer or a log line, and a command sent in the
# diagnosing run.
def test_a_wrong_password_maps_to_bmc_auth_failed_without_the_tools_text() raises:
    var fixture = Fixture()
    fixture.tool.end_at_start(String(NO_SESSION))
    fixture.tool.end_at_start("RAKP 2 HMAC is invalid\nError: Unable to establish IPMI v2 / RMCP+ session\n")
    var refused = _power_error(fixture, PowerAction.STATUS)
    assert_true(refused == BmcError(BmcError.AUTH_FAILED))
    assert_equal(String(refused), "bmc_auth_failed")
    assert_true(fixture.tool.seen() == _seen(opened(False), opened(True)), show(fixture.tool.seen()))

    var refusals = List[String]()
    refusals.append("RAKP 2 message indicates an error : unauthorized name\n")
    refusals.append("RAKP 2 message indicates an error : invalid integrity check value\n")
    for i in range(len(refusals)):
        var other = Fixture()
        other.tool.end_at_start(String(NO_SESSION))
        other.tool.end_at_start(refusals[i])
        assert_true(_power_error(other, PowerAction.ON) == BmcError(BmcError.AUTH_FAILED), refusals[i])


# Proves: a session that no run can open, for no reason the tool names, is `device_unreachable`; so is a diagnosing run that opens
# one after all (it is dropped with no command) and a tool that gave no prompt in time.
# Catches: an unreachable BMC told as a refused credential, a command sent when the second run happens to open a session, and a
# tool hung forever.
def test_a_bmc_that_does_not_answer_is_unreachable() raises:
    var fixture = Fixture()
    fixture.tool.end_at_start(String(NO_SESSION))
    fixture.tool.end_at_start(String(NO_SESSION))
    assert_true(_power_error(fixture, PowerAction.STATUS) == BmcError(BmcError.UNREACHABLE))
    assert_true(fixture.tool.seen() == _seen(opened(False), opened(True)), show(fixture.tool.seen()))

    var second = Fixture()
    second.tool.end_at_start(String(NO_SESSION))
    second.tool.session(List[String]())
    assert_true(_power_error(second, PowerAction.OFF) == BmcError(BmcError.UNREACHABLE))
    assert_true(
        second.tool.seen() == _seen(opened(False), opened(True), Seen.closed(), 3), show(second.tool.seen())
    )

    var third = Fixture()
    third.tool.refuse(ShellError.deadline())
    assert_true(_power_error(third, PowerAction.OFF) == BmcError(BmcError.UNREACHABLE))
    assert_true(third.tool.seen() == _seen(opened(False), opened(False), opened(False), 1), show(third.tool.seen()))

    var fourth = Fixture()
    fourth.tool.end_at_start(String(NO_SESSION))
    fourth.tool.refuse(ShellError.deadline())
    assert_true(_power_error(fourth, PowerAction.OFF) == BmcError(BmcError.UNREACHABLE))


# Proves: a BMC with no free session is `bmc_busy` at once, with no diagnosing run; and a tool that cannot be started is a failure
# at the start, by its first run or its second.
# Catches: a busy BMC asked again at once, and a missing tool told as an unreachable BMC.
def test_a_full_bmc_is_busy_and_a_missing_tool_fails_at_the_start() raises:
    var fixture = Fixture()
    fixture.tool.end_at_start("Error in open session response message : insufficient resources for session\n")
    assert_true(_power_error(fixture, PowerAction.STATUS) == BmcError(BmcError.BUSY))
    assert_true(fixture.tool.seen() == _seen(opened(False), opened(False), opened(False), 1), show(fixture.tool.seen()))

    var missing = Fixture()
    assert_true(_power_error(missing, PowerAction.STATUS) == BmcError.failed(Step.START))
    assert_equal(String(BmcError.failed(Step.START)), "bmc_failed at Start")

    var second = Fixture()
    second.tool.end_at_start(String(NO_SESSION))
    second.tool.refuse(ShellError.start())
    assert_true(_power_error(second, PowerAction.STATUS) == BmcError.failed(Step.START))


# Proves: a tool that ends or stalls in the middle of a session is named as at its start (no free session is busy, anything else
# unreachable), and an answer that cannot be read is a failure at its step, with nothing sent after it.
# Catches: a lost session answered as a power state, and a command sent after a MAC that could not be read.
def test_a_session_lost_or_unread_midway_sends_nothing_more() raises:
    var busy = Fixture()
    var script = List[Answer]()
    script.append(Answer.error_of(ShellError.ended(ToolText(String("insufficient resources for session")))))
    busy.tool.session_with(script^)
    assert_true(_power_error(busy, PowerAction.STATUS) == BmcError(BmcError.BUSY))

    var quiet = Fixture()
    var lost = List[Answer]()
    lost.append(Answer.said(String(MAC_ANSWER)))
    lost.append(Answer.error_of(ShellError.ended(ToolText(String()))))
    quiet.tool.session_with(lost^)
    assert_true(_power_error(quiet, PowerAction.STATUS) == BmcError(BmcError.UNREACHABLE))

    var stalled = Fixture()
    var deadline = List[Answer]()
    deadline.append(Answer.error_of(ShellError.deadline()))
    stalled.tool.session_with(deadline^)
    assert_true(_power_error(stalled, PowerAction.STATUS) == BmcError(BmcError.UNREACHABLE))

    # Past its script the double's program ends with nothing on its standard error.
    var past = Fixture()
    past.tool.session(one(MAC_ANSWER))
    assert_true(_power_error(past, PowerAction.STATUS) == BmcError(BmcError.UNREACHABLE))

    var unread = Fixture()
    unread.tool.session(one("Unable to send RAW command\n"))
    assert_true(_power_error(unread, PowerAction.OFF) == BmcError.failed(Step.MAC_READ))
    assert_true(
        unread.tool.seen() == _seen(opened(False), asked(MAC_READ), Seen.closed(), 3), show(unread.tool.seen())
    )

    var unknown = Fixture()
    unknown.tool.session(two(MAC_ANSWER, "Chassis Power is unknown\n"))
    assert_true(_power_error(unknown, PowerAction.OFF) == BmcError.failed(Step.POWER_STATUS))
    assert_equal(unknown.tool.unused(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
