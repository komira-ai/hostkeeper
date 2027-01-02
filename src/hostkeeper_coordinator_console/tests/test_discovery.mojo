# =============================================================================
# test_discovery.mojo -- how the console finds a Linux server's BMC with no targets file (address.mojo): at the address its daemon
# last reported, moved by a heartbeat that reports another, marked stale while the host is not heartbeating, then at the one the
# neighbour table holds; and the targets file as an override. The MAC check at every address still decides what is sent.
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/discovery_tests.rs): a_heartbeat_carrying_a_new_address_moves_the_target,
# a_mac_mismatch_at_the_reported_address_still_refuses, a_host_not_heartbeating_has_a_stale_address_then_the_neighbor_table,
# a_coordinator_that_never_heard_the_host_finds_its_address_as_stale,
# the_neighbor_table_alone_finds_a_bmc_and_nothing_known_is_no_address,
# a_report_of_another_mac_than_the_records_is_not_used, the_targets_file_overrides_every_other_source, a_mac_needs_the_targets_file.
#
# Not ported: a_duplicate_hosts_report_is_not_kept. It asserts that the heartbeat of a host two machines claim keeps no BMC, which
# is the heartbeat's own rule (the enrollment store's `report_live` and `note_bmc`), not the console's; this package reads the BMC
# the seam `EnrolledHost.bmc` says is kept, and the seam's tests hold the rule. Here `report_bmc` is a heartbeat of the host
# followed by the seam keeping what it carried.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ, POWER_STATUS
from hostkeeper_console.scripted import Seen, one, three, two
from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.console import (
    CloseConsoleRequest,
    ConsoleAddress,
    ConsoleAddressSource,
    ConsolePowerRequest,
    BootDevice,
    SetBootDeviceRequest,
    ConsoleRefusal,
    OpenConsoleRequest,
    PowerAction,
)

from hostkeeper_coordinator_console.console import ConsoleRefused
from hostkeeper_coordinator_console.power import console_power, console_set_boot_device
from hostkeeper_coordinator_console.sessions import console_close, console_open
from hostkeeper_coordinator_console.testing_stream import attach_id, masked, open_id, run
from hostkeeper_coordinator_console.testing import (
    Fixture,
    MAC,
    NODE,
    NODE_BMC,
    NODE_BMC_ADDRESS,
    NODE_BMC_ANSWER,
    caller,
    line,
    report_bmc,
)

comptime _NO_SESSION = "Error: Unable to establish IPMI v2 / RMCP+ session\n"


def _status_on() -> List[String]:
    return two(String(NODE_BMC_ANSWER), "Chassis Power is on\n")


def _status(mut f: Fixture) raises ConsoleRefused -> ConsoleAddress:
    """The address a status call of the node answers with."""
    return console_power(
        f.console, f.rig.c, f.enrolled, caller("alice"), ConsolePowerRequest(String(NODE), PowerAction(PowerAction.POWER_ACTION_STATUS), "is it up")
    ).address.value().copy()


def _status_refusal(mut f: Fixture) -> Int:
    try:
        _ = _status(f)
        return -1
    except why:
        return why.number


def _dialled(f: Fixture) -> List[String]:
    """The addresses the tool was opened at, in order."""
    var out = List[String]()
    var seen = f.tool.seen()
    for i in range(len(seen)):
        if seen[i].kind == Seen.OPEN:
            for j in range(len(seen[i].args) - 1):
                if seen[i].args[j] == "-H":
                    out.append(seen[i].args[j + 1])
    return out^


def _asked(f: Fixture) -> List[String]:
    var out = List[String]()
    var seen = f.tool.seen()
    for i in range(len(seen)):
        if seen[i].kind == Seen.ASK:
            out.append(seen[i].command)
    return out^


def _is_reported(address: ConsoleAddress, text: String, stale: Bool, unix: UInt64) raises:
    assert_equal(address.address, text)
    assert_equal(address.source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_HEARTBEAT)
    assert_equal(address.stale, stale)
    assert_equal(Int(address.reported_unix), Int(unix))


def _is_neighbor(address: ConsoleAddress, text: String) raises:
    assert_equal(address.address, text)
    assert_equal(address.source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_NEIGHBOR_TABLE)
    assert_false(address.stale)
    assert_equal(Int(address.reported_unix), 0)


def _same(got: List[String], *expected: String) raises:
    assert_equal(len(got), len(expected))
    var i = 0
    for e in expected:
        assert_equal(got[i], e)
        i += 1


# Proves: a heartbeat that reports a BMC address makes it the target (answered as a heartbeat address, not stale, with the time it
# was reported), and a later heartbeat with another address moves the target there.
# Catches: an address kept from the first report for ever, and a target file's address that the report cannot replace when there is none.
def test_a_heartbeat_carrying_a_new_address_moves_the_target() raises:
    var f = Fixture("console-bmc-moved", targets=False)
    f.rig.at(2010)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC))
    f.tool.session(_status_on())
    var first = _status(f)
    _is_reported(first, String(NODE_BMC_ADDRESS), False, f.rig.c.core.ops.unix_now())
    f.rig.at(2020)
    report_bmc(f, String(NODE), "192.0.2.40", String(NODE_BMC))
    f.tool.session(_status_on())
    var second = _status(f)
    _is_reported(second, "192.0.2.40", False, f.rig.c.core.ops.unix_now())
    _same(_dialled(f), NODE_BMC_ADDRESS, "192.0.2.40")
    assert_equal(f.tool.unused(), 0)


# Proves: a BMC at the reported address that answers with another MAC than the record's is refused as `address_mismatch` after
# the MAC read alone, and both the action and the denial are audited.
# Catches: a command sent to a BMC that is not the host's.
def test_a_mac_mismatch_at_the_reported_address_still_refuses() raises:
    var f = Fixture("console-bmc-mismatch", targets=False)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC))
    f.tool.session(one(" 11 0c c4 7a 00 00 09\n"))
    assert_equal(_status_refusal(f), ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH)
    _same(_asked(f), MAC_READ)
    var lines = f.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], line("alice", "power_action", NODE, "is it up; action=status"))
    assert_equal(lines[1], line("alice", "console_denied", NODE, "is it up; call=power; cause=address_mismatch"))


# Proves: the address a host reported is live while it heartbeats (44 s after) and stale at 45 s; a call then checks the stale
# address, finds it unreachable, checks the neighbour's, and makes the call there, answering it as the neighbour table's.
# Catches: a stale address hidden from the operator, a neighbour table consulted while the host is live, and a command sent at
# the neighbour with no check.
def test_a_host_not_heartbeating_has_a_stale_address_then_the_neighbor_table() raises:
    var f = Fixture("console-bmc-stale", targets=False)
    f.rig.at(2010)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC))
    var reported_unix = f.rig.c.core.ops.unix_now()
    f.console.neighbors.put(MacAddress.parse(String(NODE_BMC)), IpAddr.v4(192, 0, 2, 77))
    f.rig.at(2010 + 44)
    var live = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(NODE), "live"))
    _is_reported(live.address.value(), String(NODE_BMC_ADDRESS), False, reported_unix)
    _ = console_close(f.console, f.rig.c, caller("alice"), CloseConsoleRequest(String(NODE)))
    f.rig.at(2010 + 45)
    var down = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(NODE), "down"))
    _is_reported(down.address.value(), String(NODE_BMC_ADDRESS), True, reported_unix)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.session(one(String(NODE_BMC_ANSWER)))
    f.tool.session(_status_on())
    _is_neighbor(_status(f), "192.0.2.77")
    _same(_dialled(f), NODE_BMC_ADDRESS, NODE_BMC_ADDRESS, "192.0.2.77", "192.0.2.77")
    _same(_asked(f), MAC_READ, MAC_READ, POWER_STATUS)


# Proves: a coordinator that never heard the host (its fleet holds no node) answers the reported address as stale.
# Catches: an address of a host no coordinator has heard shown as live.
def test_a_coordinator_that_never_heard_the_host_finds_its_address_as_stale() raises:
    var f = Fixture("console-bmc-other-coordinator", targets=False)
    f.enrolled.keep_bmc(String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC), f.rig.c.core.ops.unix_now())
    var opened = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(NODE), "down"))
    _is_reported(opened.address.value(), String(NODE_BMC_ADDRESS), True, f.rig.c.core.ops.unix_now())


# Proves: with no report the neighbour table alone finds the BMC and nothing known is `no_address`; a table address that also
# fails to answer is `device_unreachable` after its check and its call (three opens of the tool in all).
# Catches: a host with no address that is answered as unreachable, and one address tried once instead of by check then call.
def test_the_neighbor_table_alone_finds_a_bmc_and_nothing_known_is_no_address() raises:
    var f = Fixture("console-bmc-neighbor", targets=False)
    assert_equal(_status_refusal(f), ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    assert_equal(len(f.tool.seen()), 0)
    f.console.neighbors.put(MacAddress.parse(String(NODE_BMC)), IpAddr.v4(192, 0, 2, 77))
    f.tool.session(_status_on())
    _is_neighbor(_status(f), "192.0.2.77")
    report_bmc(f, String(NODE), "192.0.2.77", String(NODE_BMC))
    f.tool.end_at_start(_NO_SESSION)
    f.tool.end_at_start(_NO_SESSION)
    assert_equal(_status_refusal(f), ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    _same(_dialled(f), "192.0.2.77", "192.0.2.77", "192.0.2.77")


# Proves: a report of another MAC than the record's is not used: the host has no address.
# Catches: a heartbeat that makes a machine the BMC of a host it is not.
def test_a_report_of_another_mac_than_the_records_is_not_used() raises:
    var f = Fixture("console-bmc-other-mac", targets=False)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), "0c:c4:7a:00:00:09")
    assert_equal(_status_refusal(f), ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    assert_equal(len(f.tool.seen()), 0)


# Proves: the targets file's address is used whatever a heartbeat or the neighbour table says, and a BMC that does not answer there
# is not looked for elsewhere.
# Catches: an override that a heartbeat can undo.
def test_the_targets_file_overrides_every_other_source() raises:
    var f = Fixture("console-bmc-override")
    report_bmc(f, String(NODE), "192.0.2.40", String(NODE_BMC))
    f.console.neighbors.put(MacAddress.parse(String(NODE_BMC)), IpAddr.v4(192, 0, 2, 77))
    f.tool.session(_status_on())
    var address = _status(f)
    assert_equal(address.address, NODE_BMC_ADDRESS)
    assert_equal(address.source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_TARGETS_FILE)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.end_at_start(_NO_SESSION)
    assert_equal(_status_refusal(f), ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    _same(_dialled(f), NODE_BMC_ADDRESS, NODE_BMC_ADDRESS, NODE_BMC_ADDRESS)


# Proves: a Mac with no targets file has no address.
# Catches: a Mac dialled at an address nobody configured.
def test_a_mac_needs_the_targets_file() raises:
    var f = Fixture("console-bmc-mac", targets=False)
    var refusal = -1
    try:
        _ = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("alice"), OpenConsoleRequest(String(MAC), "login"))
    except why:
        refusal = why.number
    assert_equal(refusal, ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)


# Proves: a change of the boot device of a host that is not heartbeating checks the stale reported address, finds it unreachable,
# checks the neighbour's and sets the device there, answering the address as the neighbour table's.
# Catches: a boot device set at an address that was not checked, and a stale address answered for the one that was used.
def test_a_boot_device_is_set_at_the_neighbors_address_when_the_reported_one_is_stale() raises:
    var f = Fixture("console-bmc-stale-boot", targets=False)
    f.rig.at(2010)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC))
    f.console.neighbors.put(MacAddress.parse(String(NODE_BMC)), IpAddr.v4(192, 0, 2, 77))
    f.rig.at(2010 + 45)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.session(one(String(NODE_BMC_ANSWER)))
    f.tool.session(three(String(NODE_BMC_ANSWER), "Set Boot Device to disk\n", "Boot parameter data: a008000000\n"))
    var answer = console_set_boot_device(
        f.console,
        f.rig.c,
        f.enrolled,
        caller("alice"),
        SetBootDeviceRequest(String(NODE), BootDevice(BootDevice.BOOT_DEVICE_DISK), True, True, "boot order"),
    )
    _is_neighbor(answer.address.value(), "192.0.2.77")
    _same(_dialled(f), NODE_BMC_ADDRESS, NODE_BMC_ADDRESS, "192.0.2.77", "192.0.2.77")
    assert_equal(f.tool.unused(), 0)


# Proves: the serial console of a host that is not heartbeating is activated at the neighbour's address after the stale reported one
# fails its check, and the session ends when the client leaves.
# Catches: a payload activated at an address whose MAC was not read, and a stream that cannot reach a BMC that only the neighbour
# table knows.
def test_a_serial_console_is_activated_at_the_neighbors_address_when_the_reported_one_is_stale() raises:
    var f = Fixture("console-bmc-stale-sol", targets=False)
    f.rig.at(2010)
    report_bmc(f, String(NODE), String(NODE_BMC_ADDRESS), String(NODE_BMC))
    f.console.neighbors.put(MacAddress.parse(String(NODE_BMC)), IpAddr.v4(192, 0, 2, 77))
    f.rig.at(2010 + 45)
    var id = open_id(f, "alice", String(NODE))
    f.tool.end_at_start(_NO_SESSION)
    f.tool.end_at_start(_NO_SESSION)
    f.tool.session(one(String(NODE_BMC_ANSWER)))
    var host = f.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", "Volatile Bit Rate (kbps)        : 115.2\nNon-Volatile Bit Rate (kbps)    : 115.2\n"))
    var a = attach_id(f, id, "alice")
    _ = run(f, a, 5)
    assert_equal(f.tool.unused(), 0)
    var dialled = _dialled(f)
    assert_equal(dialled[len(dialled) - 1], "192.0.2.77")
    var close_payload = List[UInt8]()
    close_payload.append(3)
    close_payload.append(0xE8)
    a.client.send(masked(8, Span(close_payload)))
    assert_true(run(f, a))
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
