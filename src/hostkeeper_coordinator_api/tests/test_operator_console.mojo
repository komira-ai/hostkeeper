# =============================================================================
# test_operator_console.mojo -- `Console` of the operator API through `console_call` (operator_console.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/console.rs:
#   each_console_method_answers_what_its_handler_answers -> each_console_method_answers_what_its_handler_answers (the same calls, the same
#       answers: open, list, close, a power read, a boot device call whose tool cannot start, and a CI caller),
#   a_probe_answers_and_cleans_up_when_its_caller_leaves -> a_probe_of_a_payload_another_session_holds_is_refused_busy and
#       a_probe_that_is_never_given_a_byte_ends_at_the_step_cap_and_cleans_up. The read of a probe that finds a login prompt, and the probe
#       that is dropped with its caller, need the clock to move while the probe reads and a caller that can leave; the adapter here is a plain
#       call that steps the probe to its end, so what a probe finds is tested where it is made (hostkeeper_coordinator_console, test_probe) and
#       what this adapter adds (the refusal and the end of a probe whose window never closes) here.
#
# Differences from the Rust: the methods are functions called with the `Caller` the router admitted; a message that does not decode is
# `invalid_request`; the probe is stepped to its end on the calling thread, and a window that the run did not close ends one second past its `wait` by the coordinator's clock, and one that a standing clock never closes ends at the
# backstop `PROBE_STEPS` with
# the close `coordinator_stopping` (no counterpart: the Rust's probe ends when its caller leaves).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_console.bmc import POWER_STATUS
from hostkeeper_console.scripted import three, two
from hostkeeper_coordinator_console.testing import NODE, NODE_BMC_ANSWER, caller
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_proto.console import (
    BootDevice,
    CloseConsoleRequest,
    ConsoleKind,
    ConsolePowerRequest,
    ConsolePowerResponse,
    ConsoleProbeClass,
    ListConsoleSessionsRequest,
    ListConsoleSessionsResponse,
    OpenConsoleRequest,
    OpenConsoleResponse,
    PowerAction,
    PowerState,
    ProbeConsoleRequest,
    ProbeConsoleResponse,
    SetBootDeviceRequest,
)

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.operator_console import ProbeDrive, console_call
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.testing_attach import attach_console


def _ask[M: Serializable](mut rig: ApiRig, method: String, who: Caller, request: M) raises -> GrpcAnswer:
    return console_call(rig.api, method, who, Span(encode_proto(request)))


def _is(answer: GrpcAnswer, code: UInt8, message: String) -> Bool:
    return answer.status.code == code and answer.status.message == message


def _boot() -> SetBootDeviceRequest:
    return SetBootDeviceRequest(String(NODE), BootDevice(BootDevice.BOOT_DEVICE_DISK), True, False, String("boot order"))


def _probe() -> ProbeConsoleRequest:
    return ProbeConsoleRequest(String(NODE), String("probe it"), 60, 5, 0)


# Proves: through the adapter, an operator in the console operators file opens, lists and closes a host's session and reads its power; a boot device
# call whose tool cannot start is UNAVAILABLE `bmc_failed`; and a CI caller is PERMISSION_DENIED `forbidden`.
# Catches: an adapter that calls another handler than its method's, or loses a refusal's code.
def test_each_console_method_answers_what_its_handler_answers() raises:
    """Proves: open answers a serial session, list one row, close an answer, power status `on`, a boot call `bmc_failed`, CI `forbidden`."""
    var rig = ApiRig()
    var world = attach_console(rig, "operator-console-adapter")
    world.tool.session(two(String(NODE_BMC_ANSWER), "Chassis Power is on\n"))
    var alice = caller("alice")
    var opened = _ask(rig, "Open", alice, OpenConsoleRequest(String(NODE), String("watch")))
    assert_equal(opened.status.code, GRPC_OK)
    assert_equal(decode_proto[OpenConsoleResponse](opened.body.copy()).kind.value, ConsoleKind.CONSOLE_KIND_SERIAL)
    var listed = decode_proto[ListConsoleSessionsResponse](_ask(rig, "List", alice, ListConsoleSessionsRequest()).body.copy())
    assert_equal(len(listed.sessions), 1)
    assert_equal(_ask(rig, "Close", alice, CloseConsoleRequest(String(NODE))).status.code, GRPC_OK)
    var power = _ask(
        rig, "Power", alice, ConsolePowerRequest(String(NODE), PowerAction(PowerAction.POWER_ACTION_STATUS), String("checking"))
    )
    assert_equal(decode_proto[ConsolePowerResponse](power.body.copy()).state.value, PowerState.POWER_STATE_ON)
    assert_true(_is(_ask(rig, "SetBootDevice", alice, _boot()), GRPC_UNAVAILABLE, "bmc_failed"))
    assert_true(_is(_ask(rig, "SetBootDevice", Caller.ci(), _boot()), GRPC_PERMISSION_DENIED, "forbidden"))


# Proves: a caller with no credential is UNAUTHENTICATED `unauthorized` and a CI caller PERMISSION_DENIED `forbidden` on each of the six methods before
# their message is read; bytes that are no message are INVALID_ARGUMENT `invalid_request` for an operator; a method that is none of the six is
# UNIMPLEMENTED with no message.
# Catches: a method that reads its message before it judges its caller, or one that a caller with no credential could call.
def test_the_caller_is_judged_before_the_message_and_a_bad_message_is_invalid_request() raises:
    """Proves: `unauthorized`, `forbidden`, `invalid_request` and UNIMPLEMENTED for each method."""
    var rig = ApiRig()
    var world = attach_console(rig, "operator-console-callers")
    var bad = List[UInt8]()
    bad.append(0x0A)
    bad.append(0xFF)
    for method in ["Open", "Power", "SetBootDevice", "List", "Close", "Probe"]:
        var name = String(method)
        assert_true(_is(console_call(rig.api, name, Caller.anonymous(), Span(bad)), GRPC_UNAUTHENTICATED, "unauthorized"), name)
        assert_true(_is(console_call(rig.api, name, Caller.ci(), Span(bad)), GRPC_PERMISSION_DENIED, "forbidden"), name)
        if name != "List":
            assert_true(_is(console_call(rig.api, name, caller("alice"), Span(bad)), GRPC_INVALID_ARGUMENT, "invalid_request"), name)
    var torn = List[UInt8]()
    torn.append(0x80)
    assert_true(_is(console_call(rig.api, "List", caller("alice"), Span(torn)), GRPC_INVALID_ARGUMENT, "invalid_request"), "a torn tag")
    var other = console_call(rig.api, "Attach", caller("alice"), Span(List[UInt8]()))
    assert_equal(other.status.code, GRPC_UNIMPLEMENTED)
    assert_equal(other.status.message, "")
    assert_equal(len(other.body), 0)
    _ = world^


# Proves: a probe of a payload another session holds is UNAVAILABLE `bmc_sol_busy`, and nothing is left attached.
# Catches: an adapter that answers a busy payload as a finding, or leaves the host's session listed.
def test_a_probe_of_a_payload_another_session_holds_is_refused_busy() raises:
    """Proves: the probe's refusal is `bmc_sol_busy` and the table lists no session after it."""
    var rig = ApiRig()
    var world = attach_console(rig, "operator-console-probe-busy")
    world.tool.session(two(String(NODE_BMC_ANSWER), " 01 01 00\n"))
    var alice = caller("alice")
    assert_true(_is(_ask(rig, "Probe", alice, _probe()), GRPC_UNAVAILABLE, "bmc_sol_busy"))
    var listed = decode_proto[ListConsoleSessionsResponse](_ask(rig, "List", alice, ListConsoleSessionsRequest()).body.copy())
    assert_equal(len(listed.sessions), 0)


# Proves: a probe whose window the clock never closes (the manual clock stands still and the host says nothing) does not hold the call for ever: it ends
# at the step cap with the session gone from the table and its close line written, and it answers what it found, which is silence.
# Catches: an adapter whose probe never returns, or one that leaves the payload active and the session listed.
def test_a_probe_that_is_never_given_a_byte_ends_at_the_step_cap_and_cleans_up() raises:
    """Proves: the probe answers a silent finding and the host has no session after it."""
    var rig = ApiRig()
    var world = attach_console(rig, "operator-console-probe-cap")
    var host = world.tool.sol_session(
        three(String(NODE_BMC_ANSWER), " 01 00 00\n", "Volatile Bit Rate (kbps)        : 115.2\n")
    )
    world.tool.session(two(String(NODE_BMC_ANSWER), ""))
    var alice = caller("alice")
    var answer = _ask(rig, "Probe", alice, _probe())
    assert_equal(answer.status.code, GRPC_OK)
    var probed = decode_proto[ProbeConsoleResponse](answer.body.copy())
    assert_equal(probed.findings[0].class_.value, ConsoleProbeClass.CONSOLE_PROBE_CLASS_SILENT)
    var listed = decode_proto[ListConsoleSessionsResponse](_ask(rig, "List", alice, ListConsoleSessionsRequest()).body.copy())
    assert_equal(len(listed.sessions), 0)
    _ = host^


# Proves: a probe whose window the coordinator's clock has not closed is not ended by the backstop, however many steps it takes (the clock moves a second between
# three steps, a cap of 5 in a row is never reached), keeps its session, and ends with the clock past its window; what it found is silence.
# Catches: a backstop that counts steps in all, so a probe on a real clock is cut short long before its wait, and a probe that is never ended by the clock.
def test_a_probe_whose_window_is_open_is_not_ended_by_the_backstop_and_ends_when_the_clock_passes_it() raises:
    """Proves: 90 steps over 30 seconds of a 60-second window leave the probe running and unstopped; the clock past the window ends it, silent."""
    var rig = ApiRig()
    var world = attach_console(rig, "operator-console-probe-window")
    var host = world.tool.sol_session(
        three(String(NODE_BMC_ANSWER), " 01 00 00\n", "Volatile Bit Rate (kbps)        : 115.2\n")
    )
    world.tool.session(two(String(NODE_BMC_ANSWER), ""))
    var alice = caller("alice")
    var drive = ProbeDrive.begin(rig.api, alice, ProbeConsoleRequest(String(NODE), String("probe it"), 60, 60, 0), 5)
    for _ in range(30):
        rig.time.advance_secs(1)
        for _ in range(3):
            assert_false(drive.step(rig.api), "the window is open")
    assert_false(Bool(drive.run.attached.stop[].stop), "the backstop did not stop it")
    var listed = decode_proto[ListConsoleSessionsResponse](_ask(rig, "List", alice, ListConsoleSessionsRequest()).body.copy())
    assert_equal(len(listed.sessions), 1)
    var over = False
    for _ in range(40):
        rig.time.advance_secs(1)
        if drive.step(rig.api):
            over = True
            break
    assert_true(over)
    var probed = drive.run.response()
    assert_equal(probed.findings[0].class_.value, ConsoleProbeClass.CONSOLE_PROBE_CLASS_SILENT)
    listed = decode_proto[ListConsoleSessionsResponse](_ask(rig, "List", alice, ListConsoleSessionsRequest()).body.copy())
    assert_equal(len(listed.sessions), 0)
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
