# =============================================================================
# test_bmc_power.mojo -- power through the BMC, over the scripted double of the `ipmitool` port (bmc.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/bmc_tests.rs): power_cycle_builds_exactly_the_typed_command,
# every_power_action_sends_its_command_and_needs_its_acknowledgement, cycle_on_an_off_host_sends_on,
# a_mac_that_differs_from_the_records_sends_nothing, the_mac_read_runs_in_the_commands_session,
# a_check_reads_the_mac_and_sends_nothing_else. The other tests of that file are test_bmc_boot (boot device),
# test_bmc_errors (the errors of a session that does not open or is lost) and test_bmc_parse (the readers of the tool's text).
#
# Differences from the Rust: the fixture is the module `rig`; a `Seen` list is compared with `==` and shown with `show` of `rig`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ, POWER_STATUS
from hostkeeper_console.bmc_types import BmcError, BootDevice, BootRequest, PowerAction, PowerAnswer, PowerState, Step
from hostkeeper_console.rig import Fixture, MAC_ANSWER, OTHER_MAC_ANSWER, NO_SESSION, asked, opened, show
from hostkeeper_console.scripted import Scripted, Seen, one, three, two


def _power_error(fixture: Fixture, action: PowerAction) -> BmcError:
    try:
        _ = fixture.bmc().power(action)
    except e:
        return e
    return BmcError(-1)


def _seen_is(tool: Scripted, want: List[Seen]) -> Bool:
    return tool.seen() == want


# Proves: a cycle of a host that is on is one session that reads the BMC's MAC, then the power state, then sends exactly
# `chassis power cycle`, and answers the state before and the command sent; the session's arguments are exactly the design's, the
# password not among them.
# Catches: a command sent before the MAC check or in a second session, a command other than the one asked, a state read after the
# command, and a changed argument list.
def test_power_cycle_builds_exactly_the_typed_command() raises:
    var fixture = Fixture()
    fixture.tool.session(three(MAC_ANSWER, "Chassis Power is on\n", "Chassis Power Control: Cycle\n"))
    var answer = fixture.bmc().power(PowerAction.CYCLE)
    assert_true(answer == PowerAnswer(PowerState.ON, PowerAction.CYCLE))
    var want = List[Seen]()
    want.append(opened(False))
    want.append(asked(MAC_READ))
    want.append(asked(POWER_STATUS))
    want.append(asked("chassis power cycle"))
    want.append(Seen.closed())
    assert_true(_seen_is(fixture.tool, want), show(fixture.tool.seen()))
    assert_equal(fixture.tool.unused(), 0)


# Proves: each action is sent as its own `chassis power` command and is taken only with its own acknowledgement, to a host that is
# on or off alike (but `cycle` to one that is off), and `status` sends nothing after the state.
# Catches: two actions swapped (off sent for soft, or reset for cycle), an acknowledgement of another action taken as this one's,
# and a status that sends a command.
def test_every_power_action_sends_its_command_and_needs_its_acknowledgement() raises:
    var actions = List[PowerAction]()
    var states = List[String]()
    var acknowledgements = List[String]()
    actions.append(PowerAction.ON)
    states.append("off")
    acknowledgements.append("Up/On")
    actions.append(PowerAction.OFF)
    states.append("on")
    acknowledgements.append("Down/Off")
    actions.append(PowerAction.OFF)
    states.append("off")
    acknowledgements.append("Down/Off")
    actions.append(PowerAction.SOFT)
    states.append("on")
    acknowledgements.append("Soft")
    actions.append(PowerAction.RESET)
    states.append("on")
    acknowledgements.append("Reset")
    for i in range(len(actions)):
        var status = String("Chassis Power is ", states[i], "\n")
        var taken = String("Chassis Power Control: ", acknowledgements[i], "\n")
        var fixture = Fixture()
        fixture.tool.session(three(MAC_ANSWER, status, taken))
        var before = PowerState.ON if states[i] == "on" else PowerState.OFF
        var answer = fixture.bmc().power(actions[i])
        assert_true(answer == PowerAnswer(before, actions[i]), String(actions[i]))
        var want = List[Seen]()
        want.append(opened(False))
        want.append(asked(MAC_READ))
        want.append(asked(POWER_STATUS))
        want.append(asked(String("chassis power ", actions[i].as_str())))
        want.append(Seen.closed())
        assert_true(_seen_is(fixture.tool, want), show(fixture.tool.seen()))

        var other = Fixture()
        other.tool.session(three(MAC_ANSWER, status, "Chassis Power Control: Diag\n"))
        assert_true(_power_error(other, actions[i]) == BmcError.failed(Step.POWER_COMMAND), String(actions[i]))

    var fixture = Fixture()
    fixture.tool.session(two(MAC_ANSWER, "Chassis Power is off\n"))
    var status = fixture.bmc().power(PowerAction.STATUS)
    assert_true(status == PowerAnswer(PowerState.OFF, PowerAction.STATUS))
    var want = List[Seen]()
    want.append(opened(False))
    want.append(asked(MAC_READ))
    want.append(asked(POWER_STATUS))
    want.append(Seen.closed())
    assert_true(_seen_is(fixture.tool, want), show(fixture.tool.seen()))


# Proves: a cycle of a host that is off sends `chassis power on`, and the answer says so.
# Catches: a cycle sent to an off host, which some BMCs ignore, leaving the host off while the operator is told it cycled.
def test_cycle_on_an_off_host_sends_on() raises:
    var fixture = Fixture()
    fixture.tool.session(three(MAC_ANSWER, "Chassis Power is off\n", "Chassis Power Control: Up/On\n"))
    var answer = fixture.bmc().power(PowerAction.CYCLE)
    assert_true(answer == PowerAnswer(PowerState.OFF, PowerAction.ON))
    assert_true(fixture.tool.seen()[3] == asked("chassis power on"), show(fixture.tool.seen()))


# Proves: when the BMC at the address reports another MAC, the call answers `address_mismatch` and the session sends nothing after
# the MAC read, for power and for the boot device.
# Catches: a power command sent to the wrong server's BMC because a lease moved.
def test_a_mac_that_differs_from_the_records_sends_nothing() raises:
    var fixture = Fixture()
    fixture.tool.session(one(OTHER_MAC_ANSWER))
    assert_true(_power_error(fixture, PowerAction.OFF) == BmcError(BmcError.ADDRESS_MISMATCH))
    fixture.tool.session(one(OTHER_MAC_ANSWER))
    var mismatch = BmcError(-1)
    try:
        _ = fixture.bmc().set_boot_device(BootRequest(BootDevice.PXE, False, False))
    except e:
        mismatch = e
    assert_true(mismatch == BmcError(BmcError.ADDRESS_MISMATCH))
    var want = List[Seen]()
    for _ in range(2):
        want.append(opened(False))
        want.append(asked(MAC_READ))
        want.append(Seen.closed())
    assert_true(_seen_is(fixture.tool, want), show(fixture.tool.seen()))


# Proves: the MAC read and the command are in one session: one open, then every command, then the session's end, with no second
# open.
# Catches: the check made in a session of its own, which leaves a window in which the address can change between the check and the
# command (decision D8).
def test_the_mac_read_runs_in_the_commands_session() raises:
    var fixture = Fixture()
    fixture.tool.session(three(MAC_ANSWER, "Chassis Power is on\n", "Chassis Power Control: Reset\n"))
    _ = fixture.bmc().power(PowerAction.RESET)
    var seen = fixture.tool.seen()
    var opens = 0
    for i in range(len(seen)):
        if seen[i].kind == Seen.OPEN:
            opens += 1
    assert_equal(opens, 1, show(seen))
    assert_true(seen[0] == opened(False))
    assert_true(seen[len(seen) - 1] == Seen.closed())


# Proves: a check opens one session, reads the MAC and sends nothing else, and says whether the BMC there has the record's MAC:
# another MAC is `address_mismatch`, no session the error that names why.
# Catches: a check that sends a command after the MAC read (the coordinator checks every address of a BMC before it calls one),
# and one that passes a BMC with another MAC.
def test_a_check_reads_the_mac_and_sends_nothing_else() raises:
    var fixture = Fixture()
    fixture.tool.session(one(MAC_ANSWER))
    fixture.bmc().check()
    var asks = List[Seen]()
    var seen = fixture.tool.seen()
    for i in range(len(seen)):
        if seen[i].kind == Seen.ASK:
            asks.append(seen[i].copy())
    assert_equal(len(asks), 1)
    assert_true(asks[0] == asked(MAC_READ))
    fixture.tool.session(one(OTHER_MAC_ANSWER))
    var mismatch = BmcError(-1)
    try:
        fixture.bmc().check()
    except e:
        mismatch = e
    assert_true(mismatch == BmcError(BmcError.ADDRESS_MISMATCH))
    fixture.tool.end_at_start(String(NO_SESSION))
    fixture.tool.end_at_start(String(NO_SESSION))
    var unreachable = BmcError(-1)
    try:
        fixture.bmc().check()
    except e:
        unreachable = e
    assert_true(unreachable == BmcError(BmcError.UNREACHABLE))
    assert_equal(fixture.tool.unused(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
