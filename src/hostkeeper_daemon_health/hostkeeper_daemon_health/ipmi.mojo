# =============================================================================
# ipmi.mojo -- the requests the health look may send the BMC, and how a connection to a BMC is asked.
# =============================================================================
#
# The port of the part of crates/hostkeeper-daemon/src/ipmi.rs that does not touch the device (docs/design/
# host-health-alerts.md section 4.5): `BmcRequest`, the one closed table of what the health look sends (`Get Device ID`,
# `Get SEL Info`, `Get SEL Entry`, `Get SDR Repository Info` and `Get SDR`, each with reservation 0 and nothing else, so
# `Reserve SEL`, which can cancel another tool's reservation, `Clear SEL` and `Delete SEL Entry`, which destroy evidence,
# cannot be sent), the `BmcPort` the health look asks through, the `IpmiConnection` a request is sent over and its answer
# received from (the Rust's `IpmiConnection` of ipmi-rs), and the functions that ask one question of a connection: `exchange`
# for a request of the table, `ask_lan` for `Get LAN Configuration Parameters`. The device itself, its lock and its wait
# are in `ipmi_device`; the bytes it takes are in `ipmi_frame`.
#
# Deviations from the Rust:
#   * `io::Result` is `raises IoError`; the traits are generic bounds, not trait objects.
#   * `BmcRequest` is a struct of a `kind` and a record id, its `write_to` the Rust `Debug` text (`SelEntry(420)`).
#   * `BmcRequest.command` gives the network function and the command as a tuple, `data` the bytes (as the Rust).
#   * The request to the BMC itself is an `IpmiRequest` (ipmi-rs's `Request` aimed at `Bmc(LogicalUnit::Zero)`, the only
#     target there is here); the answer to a send is received by a separate call, as the Rust's `send` and `recv`.
# =============================================================================

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi_frame import IpmiRequest, IpmiResponse

comptime IPMI_DEVICE = "/dev/ipmi0"
"""The Linux kernel's IPMI device of the host's first BMC interface."""

comptime ANSWER_TIMEOUT_MS: UInt64 = 1000
"""How long one question waits for the BMC's answer. A BMC answers a LAN parameter in milliseconds, and a channel it does
not have with a completion code, not with silence; one that has not answered after this is taken as one that cannot be asked.
The claims ask at most eleven channels, so a BMC that answers nothing holds a first enrollment step at most eleven times
this."""

comptime GET_LAN_CONFIGURATION_PARAMETERS: UInt8 = 0x02
"""The command `Get LAN Configuration Parameters` of the network function Transport (0x0C)."""

comptime NETFN_APP: UInt8 = 0x06
"""The network function App (IPMI 2.0 section 5.1)."""

comptime NETFN_STORAGE: UInt8 = 0x0A
"""The network function Storage (IPMI 2.0 section 5.1)."""

comptime NETFN_TRANSPORT: UInt8 = 0x0C
"""The network function Transport (IPMI 2.0 section 5.1)."""

comptime WHOLE_RECORD_OFFSET: UInt8 = 0x00
"""What a whole record is read with in `Get SEL Entry` and `Get SDR`: offset 0 ..."""

comptime WHOLE_RECORD_LENGTH: UInt8 = 0xFF
"""... and "the whole record" (0xFF), which need no reservation, so the reservation id sent is 0."""


struct BmcRequest(Copyable, Equatable, Movable, Writable):
    """Every request the health look may send the BMC (docs/design/host-health-alerts.md section 4.5). Each reads; none
    reserves, clears, deletes or sets anything."""

    comptime DEVICE_ID: Int = 0
    """`Get Device ID` (App, 0x01): whether a BMC answers at all."""
    comptime SEL_INFO: Int = 1
    """`Get SEL Info` (Storage, 0x40): the event log's count, last addition and last erase."""
    comptime SEL_ENTRY: Int = 2
    """`Get SEL Entry` (Storage, 0x43) of the record id, whole, reservation 0."""
    comptime SDR_INFO: Int = 3
    """`Get SDR Repository Info` (Storage, 0x20): the sensor records' last addition and erase."""
    comptime SDR: Int = 4
    """`Get SDR` (Storage, 0x23) of the record id, whole, reservation 0."""

    var kind: Int
    """Which request: `DEVICE_ID`, `SEL_INFO`, `SEL_ENTRY`, `SDR_INFO` or `SDR`."""
    var id: UInt16
    """The record id of `SEL_ENTRY` and `SDR`; 0 for the others."""

    def __init__(out self, kind: Int, id: UInt16 = 0):
        self.kind = kind
        self.id = id

    @staticmethod
    def device_id() -> Self:
        """`Get Device ID`."""
        return Self(Self.DEVICE_ID)

    @staticmethod
    def sel_info() -> Self:
        """`Get SEL Info`."""
        return Self(Self.SEL_INFO)

    @staticmethod
    def sel_entry(id: UInt16) -> Self:
        """`Get SEL Entry` of the record `id`."""
        return Self(Self.SEL_ENTRY, id)

    @staticmethod
    def sdr_info() -> Self:
        """`Get SDR Repository Info`."""
        return Self(Self.SDR_INFO)

    @staticmethod
    def sdr(id: UInt16) -> Self:
        """`Get SDR` of the record `id`."""
        return Self(Self.SDR, id)

    def command(self) -> Tuple[UInt8, UInt8]:
        """Its network function and command."""
        if self.kind == Self.DEVICE_ID:
            return (NETFN_APP, UInt8(0x01))
        if self.kind == Self.SEL_INFO:
            return (NETFN_STORAGE, UInt8(0x40))
        if self.kind == Self.SEL_ENTRY:
            return (NETFN_STORAGE, UInt8(0x43))
        if self.kind == Self.SDR_INFO:
            return (NETFN_STORAGE, UInt8(0x20))
        return (NETFN_STORAGE, UInt8(0x23))

    def data(self) -> List[UInt8]:
        """Its request data: none, or reservation 0, the record id (least significant byte first), offset 0 and the whole
        record."""
        var out = List[UInt8]()
        if self.kind == Self.SEL_ENTRY or self.kind == Self.SDR:
            out.append(UInt8(0))
            out.append(UInt8(0))
            out.append(UInt8(self.id & 0xFF))
            out.append(UInt8(self.id >> 8))
            out.append(WHOLE_RECORD_OFFSET)
            out.append(WHOLE_RECORD_LENGTH)
        return out^

    def message(self) -> IpmiRequest:
        """The request to the BMC itself that carries it."""
        var command = self.command()
        return IpmiRequest(command[0], command[1], self.data())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `DeviceId`, `SelInfo`, `SelEntry(420)`, `SdrInfo`, `Sdr(258)`."""
        if self.kind == Self.DEVICE_ID:
            writer.write("DeviceId")
        elif self.kind == Self.SEL_INFO:
            writer.write("SelInfo")
        elif self.kind == Self.SEL_ENTRY:
            writer.write("SelEntry(", Int(self.id), ")")
        elif self.kind == Self.SDR_INFO:
            writer.write("SdrInfo")
        else:
            writer.write("Sdr(", Int(self.id), ")")


trait BmcPort(Copyable, Movable, Deinitable):
    """The BMC as the health look asks it: one `BmcRequest`, answered with the completion code, then the response data. An
    error when it cannot be asked: no device (`NOT_FOUND`), a daemon that may not open it (`PERMISSION_DENIED`), or no answer
    in time."""

    def ask(self, request: BmcRequest) raises IoError -> List[UInt8]:
        """The BMC's answer to `request`."""
        ...


trait IpmiConnection(Movable, Deinitable):
    """A connection to a BMC: a request is sent, and its answer received."""

    def send(mut self, request: IpmiRequest) raises IoError:
        """Sends `request` to the BMC itself, on logical unit 0."""
        ...

    def recv(mut self) raises IoError -> IpmiResponse:
        """Receives the answer to the request sent last."""
        ...


def send_recv[C: IpmiConnection](mut connection: C, request: IpmiRequest) raises IoError -> IpmiResponse:
    """The answer of the BMC behind `connection` to `request`: it is sent, then received."""
    connection.send(request)
    return connection.recv()


def answer(response: IpmiResponse) -> List[UInt8]:
    """The answer as the port gives it: the completion code, then the response data."""
    return response.data.copy()


def exchange[C: IpmiConnection](mut connection: C, request: BmcRequest) raises IoError -> List[UInt8]:
    """The answer of the BMC behind `connection` to `request`: the completion code, then the data."""
    return answer(send_recv(connection, request.message()))


def lan_request(channel: UInt8, parameter: UInt8) -> IpmiRequest:
    """`Get LAN Configuration Parameters` for `parameter` on `channel`, set and block selectors 0, to the BMC itself."""
    var data = List[UInt8]()
    data.append(channel)
    data.append(parameter)
    data.append(UInt8(0))
    data.append(UInt8(0))
    return IpmiRequest(NETFN_TRANSPORT, GET_LAN_CONFIGURATION_PARAMETERS, data^)


def ask_lan[C: IpmiConnection](mut connection: C, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
    """The answer of the BMC behind `connection` to `Get LAN Configuration Parameters` for `parameter` on `channel`: the
    completion code, then the response data."""
    return answer(send_recv(connection, lan_request(channel, parameter)))
