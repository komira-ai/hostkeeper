"""Reaching a session's device and carrying its bytes (`device.rs` of the Rust module): a serial console is the BMC tool's
activation, a Mac's screen a connection dialled at its Screen Sharing port. `DeviceRun` is the device's end of the bridge's queues,
moved a step at a time."""

from std.memory import ArcPointer

from log import ArgStr, Field, info, warn
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_wire import HostId

from hostkeeper_console.bmc import Bmc
from hostkeeper_console.bmc_types import BmcError
from hostkeeper_console.bridge import Pipe
from hostkeeper_console.channel import Receiver, Sender, RECV_OK, SEND_OK, channel
from hostkeeper_console.close import Close
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import NOTHING_YET, Settings, ToolText
from hostkeeper_console.operators import Need
from hostkeeper_console.session import Kind, Session
from hostkeeper_console.sol import activate_sol, deactivate_sol
from hostkeeper_console.targets import Address

from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.address import AtAddress, through_addresses
from hostkeeper_coordinator_console.console import Console, Device, console_device
from hostkeeper_coordinator_console.files import Grant
from hostkeeper_coordinator_console.dial import DialError, DialedConn
from hostkeeper_coordinator_console.tool import AnyActivation, AnyTool

comptime READ_BYTES: Int = 16 * 1024
"""The most bytes one read of the device takes."""


struct DeviceRun(Movable):
    """The device's end of a stream: its activation (serial) or connection (screen), and the queues to the bridge."""

    var activation: Optional[AnyActivation]
    var conn: Optional[DialedConn]
    var said: Sender
    """What the device said, to the bridge."""
    var heard: Receiver
    """What the bridge sends the device."""
    var pending_out: List[UInt8]
    """Bytes of the bridge that the device took only in part."""
    var over: Bool
    """The device's stream ended or failed."""

    def __init__(
        out self,
        var activation: Optional[AnyActivation],
        var conn: Optional[DialedConn],
        said: Sender,
        heard: Receiver,
    ):
        self.activation = activation^
        self.conn = conn^
        self.said = said.copy()
        self.heard = heard.copy()
        self.pending_out = List[UInt8]()
        self.over = False

    def is_serial(self) -> Bool:
        return Bool(self.activation)

    def step(mut self):
        """Moves what can move now: the bridge's bytes to the device, the device's to the bridge. An end of the device's stream
        closes the queue to the bridge, which is how the bridge learns it."""
        if self.over:
            return
        self._write()
        if not self.over:
            self._read()

    def _write(mut self):
        if len(self.pending_out) == 0:
            var message = List[UInt8]()
            if self.heard.try_recv(message) == RECV_OK:
                self.pending_out = message^
        if len(self.pending_out) == 0:
            return
        var count = 0
        try:
            if self.activation:
                count = self.activation.value().write_some(Span(self.pending_out))
            else:
                count = self.conn.value().try_write(Span(self.pending_out))
        except:
            self._end()
            return
        if count > 0:
            var rest = List[UInt8]()
            for i in range(count, len(self.pending_out)):
                rest.append(self.pending_out[i])
            self.pending_out = rest^

    def _read(mut self):
        if not self.said.has_room():
            return
        var got = List[UInt8]()
        var count = 0
        try:
            if self.activation:
                count = self.activation.value().read_some(got, READ_BYTES)
            else:
                count = self.conn.value().try_read(got, READ_BYTES)
        except:
            self._end()
            return
        if count == NOTHING_YET:
            return
        if count == 0:
            self._end()
            return
        if self.said.try_send(got^) != SEND_OK:
            # Room was seen just above and nothing else sends, so the queue is refusing because the bridge is gone: the device's end
            # is over (the Rust's `send` of a closed channel fails in the same way).
            self._end()

    def _end(mut self):
        self.over = True
        self.said.close()

    def stop(mut self) -> Optional[ToolText]:
        """Stops the device's end: the tool is ended and what it wrote to its standard error is answered; a connection is closed."""
        self.over = True
        if self.activation:
            return Optional[ToolText](self.activation.value().end())
        if self.conn:
            self.conn.value().close()
        return Optional[ToolText]()


struct Reached(Movable):
    """A device reached: its run and the bridge's pipe to it."""

    var run: Optional[DeviceRun]
    var pipe: Pipe

    def __init__(out self, var run: DeviceRun, pipe: Pipe):
        self.run = Optional[DeviceRun](run^)
        self.pipe = pipe.copy()

    def take_run(mut self) -> DeviceRun:
        return self.run.take()


def dial_failure(why: DialError) -> Close:
    """What a connection that was not made closes the stream with."""
    if why.kind == DialError.REFUSED:
        return Close.MAC_SCREEN_SHARING_OFF
    return Close.MAC_UNREACHABLE_OR_ASLEEP


struct _SolAt[activate: Bool](AtAddress):
    """The activation (or deactivation) of the payload, made at the address `through_addresses` chooses."""

    var _bmc_tool: AnyTool
    var _credential: ArcPointer[BmcCredential]
    var _settings: Settings
    var _mac: MacAddress
    var run: Optional[AnyActivation]

    def __init__(out self, tool: AnyTool, credential: ArcPointer[BmcCredential], settings: Settings, mac: MacAddress):
        self._bmc_tool = tool.copy()
        self._credential = credential
        self._settings = settings
        self._mac = mac.copy()
        self.run = Optional[AnyActivation]()

    def _at(self, address: Address) -> Bmc[AnyTool]:
        return Bmc[AnyTool](self._bmc_tool.copy(), address, self._credential, self._settings, self._mac)

    def check(mut self, address: Address) raises BmcError:
        self._at(address).check()

    def call(mut self, address: Address) raises BmcError:
        if Self.activate:
            self.run = Optional[AnyActivation](activate_sol(self._at(address)))
        else:
            deactivate_sol(self._at(address))


def reach[
    B: Backend, E: EnrolledHosts
](
    mut console: Console, c: Coordinator[B], enrolled: E, session: Session
) raises Close -> Reached:
    """Reaches the device of `session`: a Mac is dialled at the address of its data MAC, a serial console's payload is activated at
    the first address of the BMC that passes its MAC check. Raises the `Close` the stream ends with when it cannot."""
    var grant: Grant
    try:
        grant = console.files.grant(session.opened_by, Need.CONSOLE)
    except:
        raise Close.TOKEN_REVOKED
    var serial = session.kind == Kind.SERIAL
    var host: HostId
    try:
        host = HostId.parse(session.host_id)
    except:
        raise Close.DEVICE_UNREACHABLE
    var device: Device
    try:
        device = console_device(console, c, enrolled, host, grant.targets, serial)
    except why:
        warn["a console's device could not be found at its attach", "hostkeeper_coordinator_console.device"](
            Field("host_id", ArgStr(session.host_id)), Field("refusal", ArgStr(String(why)))
        )
        raise Close.DEVICE_UNREACHABLE
    var to_bridge = channel(1)
    var from_bridge = channel(1)
    var pipe = Pipe(to_bridge[1].copy(), from_bridge[0].copy())
    if not serial:
        try:
            var conn = console.dial.connect(device.first.address)
            return Reached(DeviceRun(Optional[AnyActivation](), Optional[DialedConn](conn^), to_bridge[0].copy(), from_bridge[1].copy()), pipe)
        except why:
            raise dial_failure(why)
    var at = _SolAt[True](console.tool, grant.credential, console.settings, device.mac)
    try:
        _ = through_addresses(session.host_id, device.addresses(), at)
    except why:
        info["a serial console was not activated", "hostkeeper_coordinator_console.device"](
            Field("host_id", ArgStr(session.host_id)), Field("cause", ArgStr(String(why)))
        )
        raise Close.of_bmc(why)
    return Reached(DeviceRun(at.run.take(), Optional[DialedConn](), to_bridge[0].copy(), from_bridge[1].copy()), pipe)


def deactivate[
    B: Backend, E: EnrolledHosts
](console: Console, c: Coordinator[B], enrolled: E, session: Session):
    """Ends the payload of a serial console at its BMC (best effort: a failure is a warning and the session ends all the same)."""
    var why = String()
    try:
        var grant = console.files.devices()
        if not grant:
            why = String("no console files")
        else:
            var device = console_device(console, c, enrolled, HostId.parse(session.host_id), grant.value().targets, True)
            var at = _SolAt[False](console.tool, grant.value().credential, console.settings, device.mac)
            _ = through_addresses(session.host_id, device.addresses(), at)
    except e:
        why = String("the BMC")
    if len(why.as_bytes()) > 0:
        warn["a serial console's payload was not deactivated", "hostkeeper_coordinator_console.device"](
            Field("host_id", ArgStr(session.host_id)), Field("step", ArgStr(why))
        )
