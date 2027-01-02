# =============================================================================
# test_power.mojo -- `Console/Power` and `Console/SetBootDevice` over the scripted BMC tool: who may call, what is checked before
# the BMC is reached, what is audited, and what the BMC's answers become (power.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/power_tests.rs): power_writes_one_audit_line_with_actor_host_and_action,
# cycle_on_an_off_host_answers_on, the_boot_flags_are_read_back_into_the_answer, every_power_action_reaches_the_bmc_as_itself,
# every_power_and_boot_device_call_needs_a_reason, a_reason_over_256_bytes_is_refused, a_ci_token_is_forbidden,
# power_calls_need_the_power_flag, an_unnamed_action_device_or_host_is_an_invalid_request,
# a_host_without_one_known_bmc_is_refused_by_name, a_bmc_failure_is_its_refusal_and_is_audited,
# no_audit_line_means_no_power_action, power_follows_the_operators_file_in_use.
#
# Not ported: commands_to_one_bmc_are_serialized. It runs two calls on two threads and waits for the second to block on the
# BMC's lock; the Mojo console has no locks and no threads (the lane that calls it runs one call at a time), so there is no wait
# to observe.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ, POWER_STATUS
from hostkeeper_console.ipmi import ShellError
from hostkeeper_console.scripted import Seen, one, three, two
from hostkeeper_proto.console import (
    BootDevice,
    ConsoleAddress,
    ConsoleAddressSource,
    ConsolePowerRequest,
    ConsoleRefusal,
    PowerAction,
    PowerState,
    SetBootDeviceRequest,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_coordinator_console.console import ConsoleRefused
from hostkeeper_coordinator_console.power import console_power, console_set_boot_device
from hostkeeper_coordinator_console.testing import Fixture, MAC, NODE, NODE_BMC_ANSWER, PASSWORD, caller, line, write_files, OPERATORS


def _power(host: String, action: Int, reason: String) -> ConsolePowerRequest:
    return ConsolePowerRequest(host, PowerAction(action), reason)


def _boot(device: Int, persistent: Bool, efi: Bool) -> SetBootDeviceRequest:
    return SetBootDeviceRequest(String(NODE), BootDevice(device), persistent, efi, String("boot order"))


def _macs(*texts: String) -> List[String]:
    var out = List[String]()
    for t in texts:
        out.append(t)
    return out^


def _bmc_args() -> List[String]:
    var out = List[String]()
    for a in (
        "-I lanplus -H 192.0.2.12 -U ADMIN -E -C 3 -L ADMINISTRATOR -N 1 -R 2 shell".split(" ")
    ):
        out.append(String(a))
    return out^


def _refusal_of_power(f: Fixture, who: Caller, request: ConsolePowerRequest) -> Int:
    """The refusal of the call, -1 when it was answered."""
    try:
        _ = console_power(f.console, f.rig.c, f.enrolled, who, request)
        return -1
    except why:
        return why.number


def _refusal_of_boot(f: Fixture, who: Caller, request: SetBootDeviceRequest) -> Int:
    try:
        _ = console_set_boot_device(f.console, f.rig.c, f.enrolled, who, request)
        return -1
    except why:
        return why.number


def _lines(f: Fixture, *expected: String) raises:
    var got = f.lines()
    assert_equal(len(got), len(expected))
    var i = 0
    for e in expected:
        assert_equal(got[i], e)
        i += 1


def _is_file_address(address: Optional[ConsoleAddress], text: String) raises:
    assert_true(Bool(address))
    assert_equal(address.value().address, text)
    assert_equal(address.value().source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_TARGETS_FILE)
    assert_false(address.value().stale)
    assert_equal(Int(address.value().reported_unix), 0)


# Proves: a power call writes one audit line before the BMC is reached, by the operator, of the host, with the trimmed reason and
# the action; the answer has the state read, the action sent and the address from the targets file; the tool was asked the MAC,
# the power status and the command, and closed.
# Catches: a power action with no audit line, a reason kept untrimmed, and a command sent without the check of the BMC's MAC.
def test_power_writes_one_audit_line_with_actor_host_and_action() raises:
    var f = Fixture("console-power-audit")
    f.tool.session(three(String(NODE_BMC_ANSWER), "Chassis Power is on\n", "Chassis Power Control: Cycle\n"))
    var answer = console_power(
        f.console, f.rig.c, f.enrolled, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_CYCLE, "  stuck at the PXE menu  ")
    )
    assert_equal(answer.state.value, PowerState.POWER_STATE_ON)
    assert_equal(answer.sent.value, PowerAction.POWER_ACTION_CYCLE)
    _is_file_address(answer.address, "192.0.2.12")
    _lines(f, line("alice", "power_action", NODE, "stuck at the PXE menu; action=cycle"))
    var seen = f.tool.seen()
    assert_equal(len(seen), 5)
    assert_true(seen[0] == Seen.open(_bmc_args(), Optional[UInt8](), String(PASSWORD)))
    assert_true(seen[1] == Seen.ask(String(MAC_READ)))
    assert_true(seen[2] == Seen.ask(String(POWER_STATUS)))
    assert_true(seen[3] == Seen.ask("chassis power cycle"))
    assert_true(seen[4] == Seen.closed())


# Proves: a cycle of a host that is off answers the state read before (off) and that the command sent was `on`.
# Catches: a state answered from the command instead of the read, and an action answered as the one asked.
def test_cycle_on_an_off_host_answers_on() raises:
    var f = Fixture("console-power-off-cycle")
    f.tool.session(three(String(NODE_BMC_ANSWER), "Chassis Power is off\n", "Chassis Power Control: Up/On\n"))
    var answer = console_power(
        f.console, f.rig.c, f.enrolled, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_CYCLE, "boot order")
    )
    assert_equal(answer.state.value, PowerState.POWER_STATE_OFF)
    assert_equal(answer.sent.value, PowerAction.POWER_ACTION_ON)
    _is_file_address(answer.address, "192.0.2.12")


# Proves: the boot flags the BMC reports are read back into the answer (device, persistence, EFI), and the audit line says what
# was asked; a device the BMC reports as another is answered as reported.
# Catches: an answer that echoes the request, which would hide a BMC that ignored it.
def test_the_boot_flags_are_read_back_into_the_answer() raises:
    var f = Fixture("console-boot-read-back")
    f.tool.session(three(String(NODE_BMC_ANSWER), "Set Boot Device to disk\n", "Boot parameter data: a008000000\n"))
    f.tool.session(three(String(NODE_BMC_ANSWER), "Set Boot Device to pxe\n", "Boot parameter data: 0000000000\n"))
    var disk = console_set_boot_device(f.console, f.rig.c, f.enrolled, caller("alice"), _boot(BootDevice.BOOT_DEVICE_DISK, True, True))
    assert_equal(disk.device.value, BootDevice.BOOT_DEVICE_DISK)
    assert_false(disk.persistent)
    assert_true(disk.efi)
    _is_file_address(disk.address, "192.0.2.12")
    var pxe = console_set_boot_device(f.console, f.rig.c, f.enrolled, caller("alice"), _boot(BootDevice.BOOT_DEVICE_PXE, False, False))
    assert_equal(pxe.device.value, BootDevice.BOOT_DEVICE_UNSPECIFIED)
    assert_false(pxe.persistent)
    assert_false(pxe.efi)
    assert_true(f.tool.seen()[2] == Seen.ask("chassis bootdev disk options=persistent,efiboot"))
    _lines(
        f,
        line("alice", "boot_device_set", NODE, "boot order; device=disk; persistent=true; efi=true"),
        line("alice", "boot_device_set", NODE, "boot order; device=pxe; persistent=false; efi=false"),
    )
    f.tool.session(three(String(NODE_BMC_ANSWER), "Set Boot Device to pxe\n", "Boot parameter data: 8004000000\n"))
    var again = console_set_boot_device(f.console, f.rig.c, f.enrolled, caller("alice"), _boot(BootDevice.BOOT_DEVICE_PXE, False, False))
    assert_equal(again.device.value, BootDevice.BOOT_DEVICE_PXE)
    f.tool.session(three(String(NODE_BMC_ANSWER), "Set Boot Device to bios\n", "Boot parameter data: 8018000000\n"))
    var bios = console_set_boot_device(f.console, f.rig.c, f.enrolled, caller("alice"), _boot(BootDevice.BOOT_DEVICE_BIOS, False, False))
    assert_equal(bios.device.value, BootDevice.BOOT_DEVICE_BIOS)


# Proves: each power action reaches the BMC as itself (its command is the one before the last ask) and is answered as sent.
# Catches: two actions mapped to one command.
def test_every_power_action_reaches_the_bmc_as_itself() raises:
    var f = Fixture("console-power-actions")
    var actions = List[Int]()
    actions.append(PowerAction.POWER_ACTION_STATUS)
    actions.append(PowerAction.POWER_ACTION_ON)
    actions.append(PowerAction.POWER_ACTION_OFF)
    actions.append(PowerAction.POWER_ACTION_SOFT)
    actions.append(PowerAction.POWER_ACTION_RESET)
    var commands = String("status on off soft reset").split(" ")
    var acks = String("- Up/On Down/Off Soft Reset").split(" ")
    for i in range(len(actions)):
        var answers = List[String]()
        answers.append(String(NODE_BMC_ANSWER))
        answers.append("Chassis Power is on\n")
        if i > 0:
            answers.append(String("Chassis Power Control: ", acks[i], "\n"))
        f.tool.session(answers^)
        var answer = console_power(f.console, f.rig.c, f.enrolled, caller("alice"), _power(String(NODE), actions[i], "checking"))
        assert_equal(answer.sent.value, actions[i])
        if i > 0:
            var seen = f.tool.seen()
            assert_true(seen[len(seen) - 2] == Seen.ask(String("chassis power ", commands[i])))


# Proves: a power or boot call with no reason, a blank one or one with a line break is refused before anything is asked of the BMC
# or written to the audit.
# Catches: a reason-less change to a machine, and a reason that splits an audit line.
def test_every_power_and_boot_device_call_needs_a_reason() raises:
    var f = Fixture("console-power-reason")
    var alice = caller("alice")
    var reasons = List[String]()
    reasons.append(String(""))
    reasons.append(String(" \t "))
    reasons.append(String("line\nbreak"))
    var wanted = List[Int]()
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    for i in range(3):
        assert_equal(_refusal_of_power(f, alice, _power(String(NODE), PowerAction.POWER_ACTION_STATUS, reasons[i])), wanted[i])
        var request = _boot(BootDevice.BOOT_DEVICE_DISK, True, False)
        request.reason = reasons[i]
        assert_equal(_refusal_of_boot(f, alice, request), wanted[i])
    assert_equal(len(f.tool.seen()), 0)
    assert_equal(len(f.lines()), 0)


# Proves: a reason of 257 bytes is refused as too long and one of exactly 256 bytes (with blanks around it) is taken, trimmed.
# Catches: a cap that is off by one, and one counted before the trim.
def test_a_reason_over_256_bytes_is_refused() raises:
    var f = Fixture("console-power-reason-cap")
    var long = String("")
    for _ in range(257):
        long += "r"
    assert_equal(
        _refusal_of_power(f, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_STATUS, long)),
        ConsoleRefusal.CONSOLE_REFUSAL_REASON_TOO_LONG,
    )
    assert_equal(len(f.tool.seen()), 0)
    var exact = String(" ")
    for _ in range(256):
        exact += "r"
    exact += " "
    f.tool.session(two(String(NODE_BMC_ANSWER), "Chassis Power is on\n"))
    assert_equal(_refusal_of_power(f, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_STATUS, exact)), -1)
    var lines = f.lines()
    assert_equal(len(lines), 1)
    assert_true(" | power_action | node-02 | rrrrrrrr" in lines[0])


# Proves: a CI token is forbidden, no token is unauthorized, and an operator the file does not name has no console access, for
# both calls; none of them reaches the BMC or the audit.
# Catches: a CI token that can power a host, and a refusal that is audited as a denial of an operator.
def test_a_ci_token_is_forbidden() raises:
    var f = Fixture("console-power-ci")
    var status = _power(String(NODE), PowerAction.POWER_ACTION_STATUS, "checking")
    var disk = _boot(BootDevice.BOOT_DEVICE_DISK, False, False)
    var who = List[Caller]()
    who.append(Caller.ci())
    who.append(Caller.anonymous())
    who.append(caller("carol"))
    var wanted = List[Int]()
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_UNAUTHORIZED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    for i in range(3):
        assert_equal(_refusal_of_power(f, who[i], status), wanted[i])
        assert_equal(_refusal_of_boot(f, who[i], disk), wanted[i])
    assert_equal(len(f.tool.seen()), 0)
    assert_equal(len(f.lines()), 0)


# Proves: an operator without the power flag is refused both calls as `power_not_permitted` and the denial is audited with the
# call and the cause.
# Catches: a console-only operator that can change a host's power.
def test_power_calls_need_the_power_flag() raises:
    var f = Fixture("console-power-flag")
    var bob = caller("bob")
    assert_equal(
        _refusal_of_power(f, bob, _power(String(NODE), PowerAction.POWER_ACTION_OFF, "testing")),
        ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED,
    )
    assert_equal(
        _refusal_of_boot(f, bob, _boot(BootDevice.BOOT_DEVICE_PXE, False, False)), ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED
    )
    assert_equal(len(f.tool.seen()), 0)
    _lines(
        f,
        line("bob", "console_denied", NODE, "testing; call=power; cause=power_not_permitted"),
        line("bob", "console_denied", NODE, "boot order; call=set_boot_device; cause=power_not_permitted"),
    )


# Proves: an action, a device or a host the request does not name (or names badly) is an invalid request and touches nothing.
# Catches: an unspecified action that is taken for the first one, and a future enum value that is taken for a known one.
def test_an_unnamed_action_device_or_host_is_an_invalid_request() raises:
    var f = Fixture("console-power-invalid")
    var alice = caller("alice")
    var invalid = ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST
    assert_equal(_refusal_of_power(f, alice, _power("Not A Host!", PowerAction.POWER_ACTION_STATUS, "x")), invalid)
    assert_equal(_refusal_of_power(f, alice, _power(String(NODE), PowerAction.POWER_ACTION_UNSPECIFIED, "x")), invalid)
    assert_equal(_refusal_of_power(f, alice, _power(String(NODE), 99, "x")), invalid)
    assert_equal(_refusal_of_boot(f, alice, _boot(BootDevice.BOOT_DEVICE_UNSPECIFIED, False, False)), invalid)
    assert_equal(_refusal_of_boot(f, alice, _boot(99, False, False)), invalid)
    var host = _boot(BootDevice.BOOT_DEVICE_DISK, False, False)
    host.host_id = String()
    assert_equal(_refusal_of_boot(f, alice, host), invalid)
    assert_equal(len(f.tool.seen()), 0)
    assert_equal(len(f.lines()), 0)


# Proves: a host the fleet does not know, a Mac (which has no BMC), a host whose record has no BMC MAC, a host with no record, a
# host whose BMC has no address and an ambiguous record are each refused by its own name and each refusal is audited with its
# cause, before the BMC is reached.
# Catches: two causes answered as one, and a refusal that is not audited.
def test_a_host_without_one_known_bmc_is_refused_by_name() raises:
    var f = Fixture("console-power-hosts")
    f.add_record("db-1", _macs("0c:c4:7a:00:00:32"), "")
    f.add_host("db-1", _macs("0c:c4:7a:00:00:32"))
    f.add_record("db-2", _macs("0c:c4:7a:00:00:42"), "0c:c4:7a:00:00:41")
    f.add_host("db-2", _macs("0c:c4:7a:00:00:42"))
    f.add_host("web-1", _macs("0c:c4:7a:00:00:52"))
    f.add_record("amb-a", _macs("0c:c4:7a:00:00:62"), "")
    f.add_record("amb-b", _macs("0c:c4:7a:00:00:72"), "")
    f.add_host("amb-1", _macs("0c:c4:7a:00:00:62", "0c:c4:7a:00:00:72"))
    var hosts = List[String]()
    hosts.append("node-99")
    hosts.append(String(MAC))
    hosts.append("db-1")
    hosts.append("web-1")
    hosts.append("db-2")
    hosts.append("amb-1")
    var wanted = List[Int]()
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_AMBIGUOUS_RECORD)
    var tokens = String("host_not_found no_bmc_mac no_bmc_mac no_bmc_mac no_address ambiguous_record").split(" ")
    var expected = List[String]()
    for i in range(len(hosts)):
        assert_equal(
            _refusal_of_power(f, caller("alice"), _power(hosts[i], PowerAction.POWER_ACTION_STATUS, "why")), wanted[i], String(hosts[i])
        )
        expected.append(line("alice", "console_denied", hosts[i], String("why; call=power; cause=", tokens[i])))
    assert_equal(len(f.tool.seen()), 0)
    var got = f.lines()
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


# Proves: each failure of the BMC is answered as its own refusal and audited (the action line first, then the denial with the
# cause); a set of the boot device at an unreachable BMC is refused the same way.
# Catches: a busy BMC answered as unreachable, a refused credential answered as a failure, and a failure the audit does not show.
def test_a_bmc_failure_is_its_refusal_and_is_audited() raises:
    var f = Fixture("console-power-bmc-failures")
    var no_session = String("Error: Unable to establish IPMI v2 / RMCP+ session\n")
    f.tool.session(one(" 11 0c c4 7a 00 00 09\n"))
    f.tool.end_at_start(no_session)
    f.tool.end_at_start(no_session)
    f.tool.end_at_start("insufficient resources for session\n")
    f.tool.end_at_start(no_session)
    f.tool.end_at_start("RAKP 2 HMAC is invalid\n")
    f.tool.session(one("garbage\n"))
    f.tool.refuse(ShellError.start())
    var wanted = List[Int]()
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED)
    wanted.append(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED)
    var tokens = String("address_mismatch device_unreachable bmc_busy bmc_auth_failed bmc_failed bmc_failed").split(" ")
    var expected = List[String]()
    for i in range(6):
        assert_equal(
            _refusal_of_power(f, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_RESET, "hung")), wanted[i], String(tokens[i])
        )
        expected.append(line("alice", "power_action", NODE, "hung; action=reset"))
        expected.append(line("alice", "console_denied", NODE, String("hung; call=power; cause=", tokens[i])))
    assert_equal(f.tool.unused(), 0)
    var got = f.lines()
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])
    f.tool.end_at_start(no_session)
    f.tool.end_at_start(no_session)
    assert_equal(
        _refusal_of_boot(f, caller("alice"), _boot(BootDevice.BOOT_DEVICE_DISK, True, False)),
        ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE,
    )


# Proves: when the audit line cannot be written the call is refused as `audit_unavailable` and the BMC is never asked.
# Catches: a power action that runs with no record of who ran it.
def test_no_audit_line_means_no_power_action() raises:
    var f = Fixture("console-power-no-audit")
    f.rig.fake.refuse(audit_failure())
    assert_equal(
        _refusal_of_power(f, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_OFF, "x")),
        ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE,
    )
    assert_equal(
        _refusal_of_boot(f, caller("alice"), _boot(BootDevice.BOOT_DEVICE_PXE, True, True)),
        ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE,
    )
    assert_equal(len(f.tool.seen()), 0)


# Proves: power follows the operators file in use: after the file is rewritten without the power flag and reloaded, alice is
# refused.
# Catches: a file read once at the start, and a reload that does not reach the calls.
def test_power_follows_the_operators_file_in_use() raises:
    var f = Fixture("console-power-file")
    _ = write_files(f.dir, String('[[operator]]\nname = "alice"\npower = false\n'))
    f.console.files.reload()
    assert_equal(
        _refusal_of_power(f, caller("alice"), _power(String(NODE), PowerAction.POWER_ACTION_ON, "x")),
        ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
