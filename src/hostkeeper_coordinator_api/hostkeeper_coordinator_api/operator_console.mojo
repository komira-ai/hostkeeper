# =============================================================================
# operator_console.mojo -- `Console` of `hostkeeper.operator.v1` as the operator API answers it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/operator_console.rs: each method calls its handler of hostkeeper_coordinator_console
# with the caller the router admitted, over the console, the coordinator, the enrollment and the random source the `Api` holds, and a
# refusal is the status `refusals.mojo` makes of its value in `ConsoleRefusal`. The adapter has no rule of its own.
#
# `Probe` waits on the host's serial console: the handler is a run the lane steps (`probe_begin` and `ProbeRun.step`), and this adapter is
# that lane for one call: it steps the run until it is over, so the answer is what its window found, and its clean-up (the payload's
# deactivation, the close line, the session leaving the table) is the run's own end and happens whatever the caller does next. A window
# that the run did not end is stopped by the coordinator's clock one second after its `wait` with the stop the drain gives
# (`coordinator_stopping`), and a clock that does not move at all is stopped after `PROBE_STEPS` steps in a row at one reading (a clock that
# runs resets the count), so the call always answers.
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential where the Rust reads tonic's
# request extensions; bytes that are no message are `invalid_request` (operator_support); the handlers run as plain calls where the Rust runs
# them on a blocking thread and the probe as a task.
# =============================================================================

from hostkeeper_console.close import Close
from hostkeeper_proto.console import (
    CloseConsoleRequest,
    ConsolePowerRequest,
    ConsoleRefusal,
    ListConsoleSessionsRequest,
    OpenConsoleRequest,
    ProbeConsoleRequest,
    SetBootDeviceRequest,
)

from hostkeeper_coordinator_console.console import ConsoleRefused, Stop
from hostkeeper_coordinator_console.sessions import coordinator_by
from hostkeeper_coordinator_console.power import console_power, console_set_boot_device
from hostkeeper_coordinator_console.probe import ProbeRun, probe_begin
from hostkeeper_coordinator_console.sessions import console_close, console_list, console_open
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_CONSOLE

comptime PROBE_STEPS: Int = 1 << 20
"""The backstop of a probe: how many steps in a row at one reading of the coordinator's clock end it. A clock that moves resets the count, so the
backstop cannot end a probe before its window on a clock that runs; it is there for a clock that never moves."""

comptime PROBE_MARGIN_SECS: Int = 1
"""Seconds past the window's `wait` at which the adapter stops a probe its own end did not close."""


struct ProbeDrive(Movable):
    """The lane of one `Console.Probe` call: the run, stepped until it is over. The run ends itself when its window closes (its `wait`, its
    quiet or its bytes); the drive ends it by the coordinator's clock `PROBE_MARGIN_SECS` after its `wait` if it did not, and by the backstop
    `cap` when the clock stands still."""

    var run: ProbeRun
    var limit: Int
    """The coordinator's second at which the window and its margin are over."""
    var last: Int
    """The coordinator's second the last step read."""
    var stalled: Int
    """The steps in a row that read `last`."""
    var cap: Int

    def __init__(out self, var run: ProbeRun, now: Int, wait_secs: Int, cap: Int):
        self.run = run^
        self.limit = now + wait_secs + PROBE_MARGIN_SECS
        self.last = now
        self.stalled = 0
        self.cap = cap

    @staticmethod
    def begin[
        B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
    ](mut api: Api[B, E, K, S, C], caller: Caller, request: ProbeConsoleRequest, cap: Int) raises ConsoleRefused -> Self:
        """The probe of `request` begun, its window counted from the coordinator's clock now."""
        var run = probe_begin(api.console, api.coordinator, api.enrolled, api.random, caller, request)
        return Self(run^, api.coordinator.core.now(), Int(request.wait_secs), cap)

    def step[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut self, mut api: Api[B, E, K, S, C]) -> Bool:
        """One step of the run; whether the probe is over. Past the window's end by the coordinator's clock, or at the backstop, the run is
        stopped with the stop the drain gives (`coordinator_stopping`) and ends at its next step."""
        if self.run.step(api.console, api.coordinator, api.enrolled):
            return True
        var now = api.coordinator.core.now()
        if now != self.last:
            self.last = now
            self.stalled = 0
        else:
            self.stalled += 1
        if now >= self.limit or self.stalled >= self.cap:
            self.run.attached.stop[].stop = Optional[Stop](Stop(Close.COORDINATOR_STOPPING, coordinator_by()))
        return False


def _probe[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: ProbeConsoleRequest) -> GrpcAnswer:
    """`Console.Probe`: the run stepped to its end, and what it found."""
    try:
        var drive = ProbeDrive.begin(api, caller, request, PROBE_STEPS)
        while not drive.step(api):
            pass
        return answered(drive.run.response())
    except why:
        return refused(SVC_CONSOLE, why.number)


def console_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Console.<method>` of the encoded request `message` as `caller`: the response the handler answers, or the status of its refusal.
    A method that is none of the six is UNIMPLEMENTED with no message. The caller is judged before the bytes are read."""
    if (
        method != "Open"
        and method != "Power"
        and method != "SetBootDevice"
        and method != "List"
        and method != "Close"
        and method != "Probe"
    ):
        return unimplemented()
    var denied = judge_caller(SVC_CONSOLE, caller)
    if denied:
        return denied.take()
    var invalid = ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST
    if method == "Open":
        var request = read_message[OpenConsoleRequest](message)
        if not request:
            return refused(SVC_CONSOLE, invalid)
        try:
            return answered(console_open(api.console, api.coordinator, api.enrolled, api.random, caller, request.take()))
        except why:
            return refused(SVC_CONSOLE, why.number)
    if method == "Power":
        var request = read_message[ConsolePowerRequest](message)
        if not request:
            return refused(SVC_CONSOLE, invalid)
        try:
            return answered(console_power(api.console, api.coordinator, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_CONSOLE, why.number)
    if method == "SetBootDevice":
        var request = read_message[SetBootDeviceRequest](message)
        if not request:
            return refused(SVC_CONSOLE, invalid)
        try:
            return answered(console_set_boot_device(api.console, api.coordinator, api.enrolled, caller, request.take()))
        except why:
            return refused(SVC_CONSOLE, why.number)
    if method == "List":
        var request = read_message[ListConsoleSessionsRequest](message)
        if not request:
            return refused(SVC_CONSOLE, invalid)
        try:
            return answered(console_list(api.console, api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_CONSOLE, why.number)
    if method == "Close":
        var request = read_message[CloseConsoleRequest](message)
        if not request:
            return refused(SVC_CONSOLE, invalid)
        try:
            return answered(console_close(api.console, api.coordinator, caller, request.take()))
        except why:
            return refused(SVC_CONSOLE, why.number)
    var request = read_message[ProbeConsoleRequest](message)
    if not request:
        return refused(SVC_CONSOLE, invalid)
    return _probe(api, caller, request.take())
