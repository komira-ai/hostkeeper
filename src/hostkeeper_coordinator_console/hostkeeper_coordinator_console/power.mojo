"""`Console/Power` and `Console/SetBootDevice`: who may call, what is checked before the BMC is reached, what is audited, and what
the BMC's answers become (`power.rs` of the Rust module)."""

from std.memory import ArcPointer

from log import ArgStr, Field, warn
from hostkeeper_wire import HostId
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.console import (
    BootDevice as ProtoBootDevice,
    ConsoleAddress,
    ConsolePowerRequest,
    ConsolePowerResponse,
    ConsoleRefusal,
    PowerAction as ProtoPowerAction,
    PowerState as ProtoPowerState,
    SetBootDeviceRequest,
    SetBootDeviceResponse,
)

from hostkeeper_console.address import Address
from hostkeeper_console.bmc import Bmc
from hostkeeper_console.bmc_types import BmcError, BootDevice, BootFlags, BootRequest, PowerAction, PowerAnswer, PowerState
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import Settings
from hostkeeper_console.operators import Need
from hostkeeper_console.reason import audit_reason

from hostkeeper_coordinator_fleet.caller import Caller, Operator
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.address import AtAddress, Found, through_addresses
from hostkeeper_coordinator_console.console import (
    Console,
    Device,
    ConsoleRefused,
    console_audit,
    console_denied,
    console_device,
    console_grant_of,
    console_operator,
    denied,
    host_id,
    refused,
    required_reason,
)
from hostkeeper_coordinator_console.files import Grant
from hostkeeper_coordinator_console.tool import AnyTool


trait BmcAction(AtAddress):
    """One call of the BMC that `through_bmc` runs: it is given the BMC's tool, credential, settings and MAC, and makes its call
    at the address `through_addresses` chooses."""

    def bind(mut self, tool: AnyTool, credential: ArcPointer[BmcCredential], settings: Settings, mac: MacAddress):
        ...


struct _PowerAt(BmcAction):
    var action: PowerAction
    var answer: Optional[PowerAnswer]
    var _tool: Optional[AnyTool]
    var _credential: Optional[ArcPointer[BmcCredential]]
    var _settings: Settings
    var _mac: Optional[MacAddress]

    def __init__(out self, action: PowerAction):
        self.action = action
        self.answer = Optional[PowerAnswer]()
        self._tool = Optional[AnyTool]()
        self._credential = Optional[ArcPointer[BmcCredential]]()
        self._settings = Settings.default()
        self._mac = Optional[MacAddress]()

    def bind(mut self, tool: AnyTool, credential: ArcPointer[BmcCredential], settings: Settings, mac: MacAddress):
        self._tool = Optional[AnyTool](tool.copy())
        self._credential = Optional[ArcPointer[BmcCredential]](credential)
        self._settings = settings
        self._mac = Optional[MacAddress](mac.copy())

    def _at(self, address: Address) -> Bmc[AnyTool]:
        return Bmc[AnyTool](self._tool.value().copy(), address, self._credential.value(), self._settings, self._mac.value())

    def check(mut self, address: Address) raises BmcError:
        self._at(address).check()

    def call(mut self, address: Address) raises BmcError:
        self.answer = Optional[PowerAnswer](self._at(address).power(self.action))


struct _BootAt(BmcAction):
    var wanted: BootRequest
    var flags: Optional[BootFlags]
    var _tool: Optional[AnyTool]
    var _credential: Optional[ArcPointer[BmcCredential]]
    var _settings: Settings
    var _mac: Optional[MacAddress]

    def __init__(out self, wanted: BootRequest):
        self.wanted = wanted
        self.flags = Optional[BootFlags]()
        self._tool = Optional[AnyTool]()
        self._credential = Optional[ArcPointer[BmcCredential]]()
        self._settings = Settings.default()
        self._mac = Optional[MacAddress]()

    def bind(mut self, tool: AnyTool, credential: ArcPointer[BmcCredential], settings: Settings, mac: MacAddress):
        self._tool = Optional[AnyTool](tool.copy())
        self._credential = Optional[ArcPointer[BmcCredential]](credential)
        self._settings = settings
        self._mac = Optional[MacAddress](mac.copy())

    def _at(self, address: Address) -> Bmc[AnyTool]:
        return Bmc[AnyTool](self._tool.value().copy(), address, self._credential.value(), self._settings, self._mac.value())

    def check(mut self, address: Address) raises BmcError:
        self._at(address).check()

    def call(mut self, address: Address) raises BmcError:
        self.flags = Optional[BootFlags](self._at(address).set_boot_device(self.wanted))


struct _Failure(Copyable, Movable, Writable):
    """Why `through_bmc` did not answer: the refusal, and whether it was the audit line that failed (then the refusal is final and
    no `console_denied` line is tried)."""

    var refusal: ConsoleRefused
    var logged: Bool

    def __init__(out self, refusal: ConsoleRefused, logged: Bool):
        self.refusal = ConsoleRefused(refusal.number)
        self.logged = logged

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.refusal)


def refusal_of_bmc(host: HostId, why: BmcError) -> ConsoleRefused:
    """The refusal a BMC error is answered with."""
    if why.kind == BmcError.UNREACHABLE:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)
    if why.kind == BmcError.BUSY or why.kind == BmcError.SOL_BUSY:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY)
    if why.kind == BmcError.AUTH_FAILED:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED)
    if why.kind == BmcError.ADDRESS_MISMATCH:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH)
    warn["the BMC tool failed or its answer was not read", "hostkeeper_coordinator_console.power"](
        Field("host_id", ArgStr(String(host))), Field("step", ArgStr(String(why.step)))
    )
    return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED)


def _through_bmc[
    B: Backend, E: EnrolledHosts, A: BmcAction
](
    console: Console,
    c: Coordinator[B],
    enrolled: E,
    by: Operator,
    host: HostId,
    action: AuditOnly,
    reason: String,
    details: List[Tuple[String, String]],
    mut call: A,
) raises _Failure -> ConsoleAddress:
    """Runs `call` at the BMC of `host`: the files must grant power, the audit line of `action` is written before the BMC is
    reached, and the call is made once at the first address whose BMC answers with the host's MAC. Answers the address used."""
    var grant: Grant
    try:
        grant = console.files.grant(by.name(), Need.POWER)
    except why:
        raise _Failure(denied(why), False)
    var device: Device
    try:
        device = console_device(console, c, enrolled, host, grant.targets, True)
    except why:
        raise _Failure(why^, False)
    try:
        console_audit(c, action, by, Optional[String](String(host)), audit_reason(reason, details))
    except why:
        raise _Failure(why^, True)
    call.bind(console.tool, grant.credential, console.settings, device.mac)
    var addresses = device.addresses()
    try:
        var used = through_addresses(String(host), addresses, call)
        return addresses[used].to_proto()
    except why:
        raise _Failure(refusal_of_bmc(host, why), False)


def _proto_action(action: PowerAction) -> ProtoPowerAction:
    return ProtoPowerAction(action.index + 1)


def _power_action(value: Int) raises ConsoleRefused -> PowerAction:
    if value < 1 or value > 6:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    return PowerAction(value - 1)


def _boot_device(value: Int) raises ConsoleRefused -> BootDevice:
    if value < 1 or value > 3:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    return BootDevice(value - 1)


def console_power[
    B: Backend, E: EnrolledHosts
](
    console: Console, c: Coordinator[B], enrolled: E, caller: Caller, request: ConsolePowerRequest
) raises ConsoleRefused -> ConsolePowerResponse:
    """`Console/Power`: sends `request.action` to the BMC of the host and answers the power state and the action sent."""
    var by = console_operator(console, caller, Need.CONSOLE)
    var host = host_id(request.host_id)
    var action = _power_action(request.action.value)
    var reason = required_reason(request.reason)
    var details = List[Tuple[String, String]]()
    details.append((String("action"), action.as_str()))
    var call = _PowerAt(action)
    var address: ConsoleAddress
    try:
        address = _through_bmc(console, c, enrolled, by, host, AuditOnly.POWER_ACTION, reason, details, call)
    except why:
        if why.logged:
            raise ConsoleRefused(why.refusal.number)
        raise console_denied(c, by, host, String("power"), reason, why.refusal)
    var answer = call.answer.value()
    var state = ProtoPowerState.POWER_STATE_ON if answer.state == PowerState.ON else ProtoPowerState.POWER_STATE_OFF
    return ConsolePowerResponse(ProtoPowerState(state), _proto_action(answer.sent), Optional[ConsoleAddress](address^))


def console_set_boot_device[
    B: Backend, E: EnrolledHosts
](
    console: Console, c: Coordinator[B], enrolled: E, caller: Caller, request: SetBootDeviceRequest
) raises ConsoleRefused -> SetBootDeviceResponse:
    """`Console/SetBootDevice`: sets the boot device on the BMC of the host and answers the flags read back."""
    var by = console_operator(console, caller, Need.CONSOLE)
    var host = host_id(request.host_id)
    var device = _boot_device(request.device.value)
    var reason = required_reason(request.reason)
    var wanted = BootRequest(device, request.persistent, request.efi)
    var details = List[Tuple[String, String]]()
    details.append((String("device"), device.as_str()))
    details.append((String("persistent"), String("true") if wanted.persistent else String("false")))
    details.append((String("efi"), String("true") if wanted.efi else String("false")))
    var call = _BootAt(wanted)
    var address: ConsoleAddress
    try:
        address = _through_bmc(console, c, enrolled, by, host, AuditOnly.BOOT_DEVICE_SET, reason, details, call)
    except why:
        if why.logged:
            raise ConsoleRefused(why.refusal.number)
        raise console_denied(c, by, host, String("set_boot_device"), reason, why.refusal)
    var flags = call.flags.value().copy()
    var shown = ProtoBootDevice.BOOT_DEVICE_UNSPECIFIED
    if flags.device:
        shown = flags.device.value().index + 1
    return SetBootDeviceResponse(
        ProtoBootDevice(shown), flags.persistent, flags.efi, Optional[ConsoleAddress](address^)
    )
