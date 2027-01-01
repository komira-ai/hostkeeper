"""The coordinator's console: the state it holds (`Console`), the refusal of a call (`ConsoleRefused`), and what every call of the
console starts with (who may call, the host's device, the audit line); the port of the module `console` of the coordinator crate
(its `mod.rs`).

There are no threads: the calls are functions of the state and the coordinator, taking `mut console` (see the README)."""

from std.memory import ArcPointer

from log import ArgStr, Field, error, warn
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.console import ConsoleRefusal
from hostkeeper_wire import HostId

from hostkeeper_console.bridge import Moved
from hostkeeper_console.bmc_types import BmcError
from hostkeeper_console.close import Close
from hostkeeper_console.ipmi import Settings
from hostkeeper_console.operators import Denied as ConsoleDenied, Need
from hostkeeper_console.reason import MAX_REASON_BYTES, audit_reason
from hostkeeper_console.session import Bounds, Kind, SessionId, Sessions
from hostkeeper_console.targets import Targets

from hostkeeper_coordinator_fleet.caller import Caller, Denied, Operator
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_match import InventoryMatch, match_claims
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts
from hostkeeper_coordinator_store.audit import AuditBy
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.address import Found, Neighbors, Source, bmc_addresses
from hostkeeper_coordinator_console.dial import DEFAULT_CONNECT_TIMEOUT_MS, Dial, SCREEN_SHARING_PORT
from hostkeeper_coordinator_console.files import ConsoleFiles, Grant
from hostkeeper_coordinator_console.tool import AnyTool

comptime NANOS: Int = 1_000_000_000
"""Nanoseconds in a second: the session table reads time in nanoseconds, the coordinator in seconds."""

comptime DEFAULT_MAX_SESSIONS: Int = 8
"""The most console sessions open at once (`--console-max-sessions`)."""
comptime DEFAULT_ATTACH_SECS: Int = 30
"""How long an opened session waits for its stream (`--console-attach-s`)."""
comptime DEFAULT_IDLE_SECS: Int = 30 * 60
"""How long an attached session may go without a byte either way (`--console-idle-s`)."""
comptime DEFAULT_TOTAL_SECS: Int = 8 * 60 * 60
"""How long a stream may stay open (`--console-total-s`)."""
comptime DEFAULT_QUIET_SECS: Int = 10
"""The quiet a probe of a serial console ends at (`--console-quiet-s`)."""
comptime SWEEP_EVERY_SECS: Int = 5
"""How often the lane calls `console_sweep`."""
comptime DRAIN_GRACE_SECS: Int = 40
"""How long the drain waits for the streams to clean up before the stop goes on."""

comptime _REFUSAL_NAMES: StaticString = (
    "unspecified unauthorized forbidden invalid_request reason_required reason_too_long no_console_access power_not_permitted "
    "host_not_found no_address no_bmc_mac ambiguous_record address_mismatch console_busy too_many_sessions device_unreachable "
    "bmc_busy bmc_auth_failed no_session audit_unavailable bmc_failed store_failed bmc_sol_busy"
)
"""The names of `ConsoleRefusal`, in the order of its numbers, as the `cause` of an audit line spells them."""


def default_bounds() -> Bounds:
    """The bounds of a console started with no flag."""
    return Bounds(
        DEFAULT_MAX_SESSIONS, DEFAULT_ATTACH_SECS * NANOS, DEFAULT_IDLE_SECS * NANOS, DEFAULT_TOTAL_SECS * NANOS
    )


struct ConsoleRefused(Copyable, Movable, Writable):
    """A call refused: `number` is the value of `ConsoleRefusal`."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def token(self) -> String:
        """The refusal's name as the audit line says it (`power_not_permitted`)."""
        var names = String(_REFUSAL_NAMES).split(" ")
        if self.number < 0 or self.number >= len(names):
            return String("unspecified")
        return String(names[self.number])

    def write_to(self, mut writer: Some[Writer]):
        writer.write("refused ", self.token())


def refused(number: Int) -> ConsoleRefused:
    """The refusal `number` (a `ConsoleRefusal` value)."""
    return ConsoleRefused(number)


struct By(AuditBy, Copyable, Movable):
    """Who an audit line is written for: a name and the API token the call was made with, if any."""

    var name: String
    var api_token: Optional[String]

    def __init__(out self, name: String, api_token: Optional[String]):
        self.name = name.copy()
        self.api_token = api_token.copy()

    @staticmethod
    def of[A: AuditBy](by: A) -> Self:
        return Self(by.by_name(), by.by_token())

    def by_name(self) -> String:
        return self.name.copy()

    def by_token(self) -> Optional[String]:
        return self.api_token.copy()


struct Stop(Copyable, Movable):
    """Why a stream was told to stop, and for whom."""

    var close: Close
    var by: By

    def __init__(out self, close: Close, by: By):
        self.close = close
        self.by = by.copy()


struct StopCell(Movable):
    """The stop of a stream, shared by the table and the stream: the first one wins."""

    var stop: Optional[Stop]

    def __init__(out self):
        self.stop = Optional[Stop]()


struct Live(Copyable, Movable):
    """A session that has a stream: what the sweep and the calls that end it reach."""

    var id: SessionId
    var stop: ArcPointer[StopCell]
    var moved: Moved
    var credential: Credential
    var used_at: UInt64
    """The count of bytes moved at the last sweep."""

    def __init__(out self, id: SessionId, moved: Moved, credential: Credential):
        self.id = id.copy()
        self.stop = ArcPointer[StopCell](StopCell())
        self.moved = moved.copy()
        self.credential = credential.copy()
        self.used_at = 0

    def request_stop[A: AuditBy](self, close: Close, by: A):
        """Tells the stream to stop with `close`; the first stop is the one it honours."""
        if not self.stop[].stop:
            self.stop[].stop = Optional[Stop](Stop(close, By.of(by)))

    def stopped(self) -> Optional[Stop]:
        return self.stop[].stop.copy() if self.stop[].stop else Optional[Stop]()


struct Table(Movable):
    """The sessions, and the live ones (those with a stream) by host."""

    var sessions: Sessions
    var hosts: List[String]
    var live: List[Live]

    def __init__(out self, var sessions: Sessions):
        self.sessions = sessions^
        self.hosts = List[String]()
        self.live = List[Live]()

    def index_of(self, host: String) -> Int:
        for i in range(len(self.hosts)):
            if self.hosts[i] == host:
                return i
        return -1

    def add(mut self, host: String, var live: Live):
        self.hosts.append(host.copy())
        self.live.append(live^)

    def remove(mut self, host: String):
        var at = self.index_of(host)
        if at >= 0:
            _ = self.hosts.pop(at)
            _ = self.live.pop(at)


struct Console(Movable):
    """What the coordinator holds of the console: its files, its tool, its sessions and the dial of a Mac. `ended` counts the
    sessions that ended, for whoever waits for one (the drain)."""

    var files: ConsoleFiles
    var tool: AnyTool
    var settings: Settings
    var table: Table
    var ended: Int
    var dial: Dial
    var neighbors: Neighbors
    var quiet_secs: Int

    def __init__(out self, var files: ConsoleFiles, var tool: AnyTool, settings: Settings, var sessions: Sessions):
        self.files = files^
        self.tool = tool^
        self.settings = settings
        self.table = Table(sessions^)
        self.ended = 0
        self.dial = Dial.tcp(SCREEN_SHARING_PORT, DEFAULT_CONNECT_TIMEOUT_MS)
        self.neighbors = Neighbors.arp(String("/proc/net/arp"))
        self.quiet_secs = DEFAULT_QUIET_SECS


struct Device(Copyable, Movable):
    """The device of a host: what kind of console it has, the MAC the device is known by and its addresses in the order to try."""

    var kind: Kind
    var mac: MacAddress
    var first: Found
    var more: List[Found]

    def __init__(out self, kind: Kind, mac: MacAddress, first: Found, var more: List[Found]):
        self.kind = kind
        self.mac = mac.copy()
        self.first = first.copy()
        self.more = more^

    def addresses(self) -> List[Found]:
        var out = List[Found]()
        out.append(self.first.copy())
        for i in range(len(self.more)):
            out.append(self.more[i].copy())
        return out^


def denied(why: ConsoleDenied) -> ConsoleRefused:
    """The refusal of a caller the operators file does not let."""
    if why == ConsoleDenied.NO_CONSOLE_ACCESS:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    return refused(ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED)


def host_id(text: String) raises ConsoleRefused -> HostId:
    """The host id `text` spells; `invalid_request` when it spells none."""
    try:
        return HostId.parse(text)
    except:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)


def _is_control(text: String) -> Bool:
    for cp in text.codepoints():
        var value = Int(cp)
        if value < 0x20 or (value >= 0x7F and value <= 0x9F):
            return True
    return False


def required_reason(text: String) raises ConsoleRefused -> String:
    """The reason of a call, trimmed: `reason_required` when empty, `reason_too_long` over 256 bytes, `invalid_request` with a
    control character."""
    var trimmed = String(text.strip())
    if len(trimmed.as_bytes()) == 0:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED)
    if len(trimmed.as_bytes()) > MAX_REASON_BYTES:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_REASON_TOO_LONG)
    if _is_control(trimmed):
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
    return trimmed^


def console_operator(console: Console, caller: Caller, need: Need) raises ConsoleRefused -> Operator:
    """The operator `caller` is, when the operators file lets it do what `need` says."""
    var by = console_grant_of(console, caller, need)[0].copy()
    return by^


def console_grant_of(console: Console, caller: Caller, need: Need) raises ConsoleRefused -> Tuple[Operator, Grant]:
    """The operator `caller` is and what the files grant it: `forbidden` for a CI token, `unauthorized` for none."""
    var by: Operator
    try:
        by = caller.operator()
    except why:
        raise refused(why.kind)
    try:
        var grant = console.files.grant(by.name(), need)
        return (by^, grant^)
    except why:
        raise denied(why)


def console_device[
    B: Backend, E: EnrolledHosts
](
    console: Console, c: Coordinator[B], enrolled: E, host: HostId, targets: Targets, bmc: Bool
) raises ConsoleRefused -> Device:
    """The device of `host`: its BMC (`bmc`, or a serial console) or, for a Mac, the address of its data MAC in `targets`."""
    var found = Optional[EnrolledHost]()
    try:
        found = enrolled.enrolled_host(String(host))
    except why:
        error["the enrolled host could not be read", "hostkeeper_coordinator_console.console"](
            Field("host_id", ArgStr(String(host)))
        )
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    if not found:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND)
    var enrolled_host = found.take()
    var state = c.core.ops.state()
    var matched = match_claims(enrolled_host.claims, state.inventory)
    if matched.kind == InventoryMatch.AMBIGUOUS:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_AMBIGUOUS_RECORD)
    var screen = len(enrolled_host.claims.mac_serial.as_bytes()) > 0
    if screen:
        if bmc:
            raise refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
        if matched.kind == InventoryMatch.MATCHED:
            var macs = state.inventory[matched.at].data_macs.copy()
            for i in range(len(macs)):
                try:
                    var mac = MacAddress.parse(macs[i])
                    var address = targets.address_of(mac)
                    if address:
                        return Device(
                            Kind.SCREEN, mac, Found.of(address.value(), Source.TARGETS_FILE), List[Found]()
                        )
                except:
                    pass
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    var mac: MacAddress
    try:
        if matched.kind != InventoryMatch.MATCHED:
            raise refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
        mac = MacAddress.parse(state.inventory[matched.at].bmc_mac)
    except:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC)
    var addresses = bmc_addresses(c.core, console.neighbors, String(host), enrolled_host, mac, targets)
    if len(addresses) == 0:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS)
    var first = addresses[0].copy()
    var more = List[Found]()
    for i in range(1, len(addresses)):
        more.append(addresses[i].copy())
    return Device(Kind.SERIAL, mac, first, more^)


def console_audit[
    B: Backend, A: AuditBy
](c: Coordinator[B], action: AuditOnly, by: A, host: Optional[String], reason: String) raises ConsoleRefused:
    """Writes one audit line of the console; without it the call is refused as `audit_unavailable`."""
    try:
        _ = c.core.ops.append_audit_only(action, by, host, Optional[String](reason))
    except why:
        error["a console audit line was not written", "hostkeeper_coordinator_console.console"](
            Field("action", ArgStr(String(action))), Field("why", ArgStr(String(why)))
        )
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE)


def console_denied[
    B: Backend, A: AuditBy
](c: Coordinator[B], by: A, host: HostId, call: String, reason: String, cause: ConsoleRefused) -> ConsoleRefused:
    """Writes the `console_denied` line of a call that was refused for `cause` (the line is best effort) and answers `cause`."""
    var details = List[Tuple[String, String]]()
    details.append((String("call"), call))
    details.append((String("cause"), cause.token()))
    try:
        console_audit(c, AuditOnly.CONSOLE_DENIED, by, Optional[String](String(host)), audit_reason(reason, details))
    except:
        pass
    return ConsoleRefused(cause.number)
