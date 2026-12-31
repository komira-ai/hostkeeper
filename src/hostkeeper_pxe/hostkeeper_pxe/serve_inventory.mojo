# =============================================================================
# serve_inventory.mojo -- what `serve` reads from the coordinator for each answer.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/inventory.rs (docs/design/network-install.md, section 3, "Which machines may
# be installed: the answer set"): through the operator API on the private listener, with the operator token, the inventory
# (`Enrollment.ListRecords`, each record with its `host_held`, what the coordinator's durable enrollment store holds for its
# host id, and its `state`, where its approval window stands) and the pending requests (`Enrollment.List`), every page of
# each. `Hosts.List` is not read: it lists no denied host, so after a restart a retired host's record would look free
# (section 3, "`host_held` is the rule").
#
# `Coordinator.snapshot` reads both and gives a `Snapshot`, or a `ReadError` when any call fails: the listener does not
# answer, the token is refused (any status the call ends with), or an answer does not parse (a status of its own from the
# client, or a host id, role or MAC that is not one). A read that fails gives no snapshot at all, so the caller can only
# answer with the empty answer set. Nothing is kept from one read to the next.
#
# The TLS of every call trusts the coordinator's CA (`--ca-file`) alone, and names the host of `--coordinator`; each call
# carries the token as `authorization: Bearer <token>`, and is bounded by `READ_TIMEOUT_SECS`.
#
# The record's platform (item N14 of the design) is read as `InventoryRecord.platform`: `PLATFORM_UNSPECIFIED` is a
# platform that was not recorded (`Record.platform` none), and the two Linux platforms are that `LinuxPlatform`. Any other
# value (`PLATFORM_DARWIN_ARM64`, which the coordinator refuses at `AddRecord`, or a number a newer coordinator sends) is
# not a platform this server installs: the record is read as one with no platform, and its host id is kept in
# `Snapshot.not_installable` with the value, so the answer set leaves the record out and logs why. One such record never
# fails the read, and never takes any other record out of the answer set.
#
# Where this differs from the Rust:
#   * `ReadError` and `ConnectError` are structs with a `kind`, a static constructor per variant and the Rust `Display` as
#     `write_to`. A call's code is the gRPC number; `code_name` writes it as tonic's `Code` debug form.
#   * The client of komira's `grpc` over its `http_client` is made at each call (komira's client keeps a connection pool
#     that is not shared between threads), so it "connects at its first call, and again after a failed one" as the Rust
#     says of its lazy channel. A CA or an address that cannot be used fails the read, `Unavailable`, at its first call
#     where tonic refuses the CA at `new`; `new` checks the endpoint and the token only.
#   * A host id, role or MAC that does not parse, and a `host_held` or `state` this release does not know, are read as the
#     Rust does; the not-installable map is a list ordered by host id.
#   * The gRPC dispatch of komira's server hands the handler no request headers, so the fake coordinator of the tests
#     cannot see the bearer; the tests assert it on `Coordinator.authorization`, the value each call is made with.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import now_ns
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto, parse_grpc_error_message
from http_client.body import BytesBody
from http_client.client import HttpClient, HttpClientConfig
from http_client.client_tls import ClientTlsConnector, TlsTrust
from http_client.url import Url
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector
from proto_codec.wire_format import Serializable
from proto_codec import decode_proto, encode_proto

from hostkeeper_config import debug_str
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import (
    HostHeld,
    InventoryRecord,
    ListPendingRequest,
    ListPendingResponse,
    ListRecordsRequest,
    ListRecordsResponse,
    PendingEnrollment,
    RecordState,
)
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_wire import HostId, RoleName

from hostkeeper_pxe.serve_text import find_byte, is_digit, same_optional, slice, tail

comptime READ_TIMEOUT_SECS: Int = 5
"""The bound of each call, and of the connection it opens."""

comptime MAX_PAGES: Int = 1024
"""The most pages one list is read in: a coordinator whose page tokens never end is refused rather than read for ever. A page
holds up to 256 entries."""

comptime LIST_RECORDS = "Enrollment.ListRecords"
comptime LIST_PENDING = "Enrollment.List"

comptime _LIST_RECORDS_PATH = "/hostkeeper.operator.v1.Enrollment/ListRecords"
comptime _LIST_PENDING_PATH = "/hostkeeper.operator.v1.Enrollment/List"
comptime _UNAVAILABLE: Int = 14
comptime _RT = BlockingRuntime[NoopSink]
comptime _Connector = ClientTlsConnector[KernelTcpConnector]


def code_name(code: Int) -> String:
    """The name of the gRPC status `code` as tonic's `Code` debug form spells it."""
    if code == 0:
        return "Ok"
    if code == 1:
        return "Cancelled"
    if code == 2:
        return "Unknown"
    if code == 3:
        return "InvalidArgument"
    if code == 4:
        return "DeadlineExceeded"
    if code == 5:
        return "NotFound"
    if code == 6:
        return "AlreadyExists"
    if code == 7:
        return "PermissionDenied"
    if code == 8:
        return "ResourceExhausted"
    if code == 9:
        return "FailedPrecondition"
    if code == 10:
        return "Aborted"
    if code == 11:
        return "OutOfRange"
    if code == 12:
        return "Unimplemented"
    if code == 13:
        return "Internal"
    if code == 14:
        return "Unavailable"
    if code == 15:
        return "DataLoss"
    if code == 16:
        return "Unauthenticated"
    return "Unknown"


struct Record(Copyable, Equatable, Movable, Writable):
    """An inventory record, as the answer set needs it."""

    var host_id: HostId
    """Its host id."""
    var role: Optional[RoleName]
    """Its role, when it names one."""
    var data_macs: List[MacAddress]
    """Its data MACs; none for a Mac's record."""
    var enrolled: Bool
    """A host is enrolled against it."""
    var host_held: Int
    """What the enrollment store holds for its host id (`HostHeld.HOST_HELD_*`); a value this release does not know reads as
    `HOST_HELD_UNSPECIFIED`, which says nothing, so the record is left out."""
    var state: Int
    """Where its approval window stands (`RecordState.RECORD_STATE_*`); a value this release does not know reads as
    `RECORD_STATE_UNSPECIFIED`, which says nothing, so the record is left out unless it is open."""
    var platform: Optional[LinuxPlatform]
    """Its platform; none when not recorded."""

    def __init__(
        out self,
        host_id: HostId,
        role: Optional[RoleName],
        var data_macs: List[MacAddress],
        enrolled: Bool,
        host_held: Int,
        state: Int,
        platform: Optional[LinuxPlatform],
    ):
        self.host_id = host_id.copy()
        self.role = role.copy()
        self.data_macs = data_macs^
        self.enrolled = enrolled
        self.host_held = host_held
        self.state = state
        self.platform = platform

    def __eq__(self, other: Self) -> Bool:
        if len(self.data_macs) != len(other.data_macs):
            return False
        for i in range(len(self.data_macs)):
            if self.data_macs[i] != other.data_macs[i]:
                return False
        return (
            self.host_id == other.host_id
            and same_optional(self.role, other.role)
            and self.enrolled == other.enrolled
            and self.host_held == other.host_held
            and self.state == other.state
            and same_optional(self.platform, other.platform)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Record { host ", self.host_id, ", ", len(self.data_macs), " MACs, enrolled ", self.enrolled)
        writer.write(", host_held ", self.host_held, ", state ", self.state, " }")


struct Pending(Copyable, Equatable, Movable, Writable):
    """A pending request, as the answer set needs it: the host ids of the records it matches (the one of `MATCHED`, or each
    of `AMBIGUOUS`)."""

    var request_id: String
    """Its id."""
    var host_ids: List[String]
    """The host ids of the records it matches."""

    def __init__(out self, request_id: String, var host_ids: List[String]):
        self.request_id = request_id.copy()
        self.host_ids = host_ids^

    def __eq__(self, other: Self) -> Bool:
        return self.request_id == other.request_id and self.host_ids == other.host_ids

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Pending { ", self.request_id, ", ", len(self.host_ids), " hosts }")


struct NotInstallable(Copyable, Equatable, Movable, Writable):
    """A record whose platform is a value this server does not install, by host id, with the value as the coordinator sent
    it."""

    var host_id: HostId
    var value: Int

    def __init__(out self, host_id: HostId, value: Int):
        self.host_id = host_id.copy()
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.host_id, ": ", self.value)


struct Snapshot(Copyable, Equatable, Movable, Writable):
    """One read of the coordinator: every record and every pending request."""

    var records: List[Record]
    var pending: List[Pending]
    var not_installable: List[NotInstallable]
    """The records whose platform is a value this server does not install, ordered by host id."""

    def __init__(out self):
        """The empty snapshot."""
        self.records = List[Record]()
        self.pending = List[Pending]()
        self.not_installable = List[NotInstallable]()

    def __eq__(self, other: Self) -> Bool:
        if (
            len(self.records) != len(other.records)
            or len(self.pending) != len(other.pending)
            or len(self.not_installable) != len(other.not_installable)
        ):
            return False
        for i in range(len(self.records)):
            if self.records[i] != other.records[i]:
                return False
        for i in range(len(self.pending)):
            if self.pending[i] != other.pending[i]:
                return False
        for i in range(len(self.not_installable)):
            if self.not_installable[i] != other.not_installable[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Snapshot { ", len(self.records), " records, ", len(self.pending), " pending, ", len(self.not_installable)
        )
        writer.write(" not installable }")

    @staticmethod
    def of(records: List[InventoryRecord], pending: List[PendingEnrollment]) raises ReadError -> Snapshot:
        """The snapshot of the two lists as the coordinator answered them.

        Raises `ReadError.unparsable` for a record whose host id, role or a data MAC is not one."""
        var out = Snapshot()
        for i in range(len(records)):
            var read = _record_of(records[i])
            if read.what.byte_length() > 0:
                raise ReadError.unparsable(LIST_RECORDS, read.what)
            if read.other:
                _note_not_installable(out.not_installable, read.record.host_id, read.other.value())
            out.records.append(read.record.copy())
        for i in range(len(pending)):
            var host_ids = pending[i].candidate_host_ids.copy()
            if pending[i].record_host_id.byte_length() > 0:
                host_ids.append(pending[i].record_host_id.copy())
            out.pending.append(Pending(pending[i].request_id, host_ids^))
        return out^


def _note_not_installable(mut list: List[NotInstallable], host_id: HostId, value: Int):
    """Keeps `value` for `host_id` in the order of host ids; a later value for the same id replaces the first."""
    var at = 0
    while at < len(list) and list[at].host_id < host_id:
        at += 1
    if at < len(list) and list[at].host_id == host_id:
        list[at] = NotInstallable(host_id, value)
    else:
        list.insert(at, NotInstallable(host_id, value))


struct _Read(Copyable, Movable):
    var record: Record
    var other: Optional[Int]
    var what: String
    """Empty when the record is well-formed, else what is not."""

    def __init__(out self, var record: Record, other: Optional[Int], what: String):
        self.record = record^
        self.other = other
        self.what = what.copy()


def _record_of(record: InventoryRecord) -> _Read:
    """The record of `record`, with the platform value when it is not one this server installs, or what of it is not
    well-formed."""
    var blank = Record(
        HostId(_checked=String("a")), None, List[MacAddress](), False, 0, 0, None
    )
    var host_id: HostId
    try:
        host_id = HostId.parse(record.host_id)
    except:
        return _Read(blank^, None, String("the record host id ", debug(record.host_id), " is not a host id"))
    var role = Optional[RoleName]()
    if record.role.byte_length() > 0:
        try:
            role = Optional[RoleName](RoleName.parse(record.role))
        except:
            return _Read(
                blank^,
                None,
                String("the record ", host_id, " names the role ", debug(record.role), ", which is not a role"),
            )
    var macs = List[MacAddress]()
    for i in range(len(record.data_macs)):
        try:
            macs.append(MacAddress.parse(record.data_macs[i]))
        except:
            return _Read(
                blank^,
                None,
                String("the record ", host_id, " holds ", debug(record.data_macs[i]), ", which is not a MAC"),
            )
    var platform = Optional[LinuxPlatform]()
    var other = Optional[Int]()
    var value = record.platform.value
    if value == ProtoPlatform.PLATFORM_UNSPECIFIED:
        pass
    elif value == ProtoPlatform.PLATFORM_LINUX_X86_64:
        platform = Optional[LinuxPlatform](LinuxPlatform.X86_64)
    elif value == ProtoPlatform.PLATFORM_LINUX_ARM64:
        platform = Optional[LinuxPlatform](LinuxPlatform.ARM64)
    else:
        other = Optional[Int](value)
    var held = record.host_held.value
    if held < HostHeld.HOST_HELD_NONE or held > HostHeld.HOST_HELD_RETIRED:
        held = HostHeld.HOST_HELD_UNSPECIFIED
    var state = record.state.value
    if state < RecordState.RECORD_STATE_OPEN or state > RecordState.RECORD_STATE_USED:
        state = RecordState.RECORD_STATE_UNSPECIFIED
    return _Read(Record(host_id, role, macs^, record.enrolled, held, state, platform), other, String())


def debug(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with the escapes of `hostkeeper_config.debug_str`."""
    return debug_str(text)


struct ReadError(Copyable, Equatable, Movable, Writable):
    """Why a read of the coordinator failed."""

    comptime CALL: Int = 0
    """A call ended with a status: no answer, a refused token, or an answer that did not decode."""
    comptime UNPARSABLE: Int = 1
    """An answer held a value that is not one."""
    comptime TOO_MANY_PAGES: Int = 2
    """A list did not end within `MAX_PAGES` pages."""

    var kind: Int
    var rpc: String
    var code: Int
    """For `CALL`: the gRPC status number."""
    var text: String
    """For `CALL`: the status message; for `UNPARSABLE`: what is not one."""

    def __init__(out self, kind: Int, rpc: String, code: Int, text: String):
        self.kind = kind
        self.rpc = rpc.copy()
        self.code = code
        self.text = text.copy()

    @staticmethod
    def call(rpc: String, code: Int, message: String) -> Self:
        """A call that ended with the status `code` and `message`."""
        return Self(Self.CALL, rpc, code, message)

    @staticmethod
    def unparsable(rpc: String, what: String) -> Self:
        """An answer of `rpc` that held a value that is not one."""
        return Self(Self.UNPARSABLE, rpc, 0, what)

    @staticmethod
    def too_many_pages(rpc: String) -> Self:
        """A list `rpc` that did not end within `MAX_PAGES` pages."""
        return Self(Self.TOO_MANY_PAGES, rpc, 0, String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind and self.rpc == other.rpc and self.code == other.code and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`."""
        if self.kind == Self.CALL:
            writer.write(self.rpc, ": ", code_name(self.code), ": ", self.text)
        elif self.kind == Self.UNPARSABLE:
            writer.write(self.rpc, ": ", self.text)
        else:
            writer.write(self.rpc, ": no last page within ", MAX_PAGES, " pages")


struct ConnectError(Copyable, Equatable, Movable, Writable):
    """Why the coordinator client could not be made."""

    comptime ENDPOINT: Int = 0
    """`--coordinator` is not `https://<host>[:<port>]`."""
    comptime TLS: Int = 1
    """The token or the TLS configuration was refused."""

    var kind: Int
    var endpoint: String
    var why: String

    def __init__(out self, kind: Int, endpoint: String, why: String):
        self.kind = kind
        self.endpoint = endpoint.copy()
        self.why = why.copy()

    @staticmethod
    def bad_endpoint(endpoint: String) -> Self:
        """`endpoint` is not `https://<host>[:<port>]`."""
        return Self(Self.ENDPOINT, endpoint, String())

    @staticmethod
    def tls(endpoint: String, why: String) -> Self:
        """The configuration of `endpoint` was refused, for `why`."""
        return Self(Self.TLS, endpoint, why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.endpoint == other.endpoint and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`."""
        if self.kind == Self.ENDPOINT:
            writer.write("--coordinator ", debug(self.endpoint), " is not https://<host>[:<port>]")
        else:
            writer.write("--coordinator ", self.endpoint, ": ", self.why)


struct Authority(Copyable, Movable):
    """The host and port of an `https://<host>[:<port>]` endpoint."""

    var host: String
    var port: Int

    def __init__(out self, host: String, port: Int):
        self.host = host.copy()
        self.port = port


def _is_host_byte(byte: Int) -> Bool:
    """Whether `byte` may be in a host name: letters, digits and `.`, `-`, `_`, `~`."""
    return (
        is_digit(byte)
        or (byte >= 65 and byte <= 90)
        or (byte >= 97 and byte <= 122)
        or byte == 46
        or byte == 45
        or byte == 95
        or byte == 126
    )


def parse_endpoint(endpoint: String) -> Optional[Authority]:
    """The authority of `endpoint` when it is `https://<host>[:<port>]` and nothing more: no user, no path, no query, a port
    that is a number of at most 65535 when it is given, and an IPv6 host in brackets."""
    var prefix = String("https://")
    if not endpoint.startswith(prefix):
        return None
    var rest = tail(endpoint, prefix.byte_length())
    if rest.byte_length() == 0:
        return None
    var bytes = rest.as_bytes()
    var host = String()
    var port_text = String()
    var port_at = -1
    if Int(bytes[0]) == 91:
        var close = find_byte(rest, 93)
        if close < 2:
            return None
        host = slice(rest, 1, close)
        for i in range(len(host.as_bytes())):
            var b = Int(host.as_bytes()[i])
            if not (is_digit(b) or (b >= 97 and b <= 102) or (b >= 65 and b <= 70) or b == 58 or b == 46):
                return None
        if close + 1 < len(bytes):
            if Int(bytes[close + 1]) != 58:
                return None
            port_at = close + 2
    else:
        var colon = find_byte(rest, 58)
        if colon < 0:
            host = rest.copy()
        else:
            host = slice(rest, 0, colon)
            port_at = colon + 1
        for i in range(len(host.as_bytes())):
            if not _is_host_byte(Int(host.as_bytes()[i])):
                return None
    if host.byte_length() == 0:
        return None
    var port = 443
    if port_at >= 0:
        port_text = tail(rest, port_at)
        if port_text.byte_length() == 0 or port_text.byte_length() > 5:
            return None
        port = 0
        for i in range(len(port_text.as_bytes())):
            var b = Int(port_text.as_bytes()[i])
            if not is_digit(b):
                return None
            port = port * 10 + (b - 48)
        if port > 65535:
            return None
    return Optional[Authority](Authority(host, port))


def _bearer_ok(token: String) -> Bool:
    """Whether `Bearer <token>` can be sent as a header value: no control byte but tab."""
    var bytes = token.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if (b < 32 and b != 9) or b == 127:
            return False
    return True


def _now_us() -> Int:
    return Int(now_ns() // 1000)


struct Coordinator(Copyable, Movable):
    """The coordinator's operator API, as `serve` reads it."""

    var _endpoint: String
    var _host: String
    var _port: Int
    var _ca_pem: String
    var _bearer: String

    def __init__(out self, endpoint: String, host: String, port: Int, ca_pem: String, bearer: String):
        self._endpoint = endpoint.copy()
        self._host = host.copy()
        self._port = port
        self._ca_pem = ca_pem.copy()
        self._bearer = bearer.copy()

    @staticmethod
    def new(endpoint: String, ca_pem: List[UInt8], token: String) raises ConnectError -> Coordinator:
        """The client of `endpoint` (`https://<host>[:<port>]`), trusting the PEM CA `ca_pem` alone and sending `token`.
        It connects at its first call, and again after a failed one.

        Raises `ConnectError`: the endpoint is not one, the token cannot be a header, or `ca_pem` is not UTF-8."""
        var authority = parse_endpoint(endpoint)
        if not authority:
            raise ConnectError.bad_endpoint(endpoint)
        if not _bearer_ok(token):
            raise ConnectError.tls(endpoint, String("the token cannot be sent as a header"))
        var pem: String
        try:
            pem = String(from_utf8=Span(ca_pem))
        except:
            raise ConnectError.tls(endpoint, String("the CA is not UTF-8"))
        return Coordinator(
            endpoint, authority.value().host, authority.value().port, pem, String("Bearer ", token)
        )

    def authorization(self) -> String:
        """The value of the `authorization` header every call carries: `Bearer <token>`."""
        return self._bearer.copy()

    def call_options(self) raises -> CallOptions:
        """The options every call is made with: the deadline `READ_TIMEOUT_SECS` from now and the bearer token."""
        var options = CallOptions()
        options.with_relative_deadline_us(_now_us(), READ_TIMEOUT_SECS * 1_000_000)
        options.raw_metadata.set(String("authorization"), self._bearer.copy())
        return options^

    def _client(self) raises -> GrpcClient[_Connector]:
        tls_init()
        var trust = TlsTrust(pem=self._ca_pem.copy())
        var connector = _Connector(KernelTcpConnector.new(), trust^, None, True)
        connector.set_handshake_deadline_us(Int64(READ_TIMEOUT_SECS * 1_000_000))
        var config = HttpClientConfig.defaults()
        config.request_timeout_us = READ_TIMEOUT_SECS * 1_000_000
        var http = HttpClient[_Connector](config=config, connector=connector^)
        return GrpcClient[_Connector](http^, Url.https(self._host.copy(), UInt16(self._port), String("/")))

    def _unary(self, rpc: String, path: String, request: List[UInt8]) raises ReadError -> List[UInt8]:
        """The answer bytes of the call `path` of `rpc`; the status of a refused call, or `Unavailable` for a call that
        could not be made, is a `ReadError`."""
        try:
            var client = self._client()
            var rt = _RT.new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            var token = CancellationToken.new()
            var answer = client.unary_call[_RT, ProtocolGrpcProto](
                path, Span(request), self.call_options(), _now_us(), reactor, token
            )
            return answer.message_bytes.copy()
        except e:
            var text = String(e)
            if not text.startswith("[grpc:"):
                raise ReadError.call(rpc, _UNAVAILABLE, text)
            var parsed = parse_grpc_error_message(text)
            var message = parsed[1].copy()
            if message.startswith(" "):
                message = tail(message, 1)
            raise ReadError.call(rpc, Int(parsed[0]), message)

    def snapshot(self) raises ReadError -> Snapshot:
        """The records and the pending requests, read now.

        Raises `ReadError`: a call failed, or an answer does not parse."""
        var records = List[InventoryRecord]()
        var page_token = String()
        var done = False
        for _ in range(MAX_PAGES):
            var request = ListRecordsRequest(UInt32(0), page_token.copy(), None)
            var bytes = self._unary(LIST_RECORDS, String(_LIST_RECORDS_PATH), _encode(request))
            var page = _decode[ListRecordsResponse](LIST_RECORDS, bytes^)
            for i in range(len(page.records)):
                records.append(page.records[i].copy())
            if page.next_page_token.byte_length() == 0:
                done = True
                break
            page_token = page.next_page_token.copy()
        if not done:
            raise ReadError.too_many_pages(LIST_RECORDS)
        var pending = List[PendingEnrollment]()
        page_token = String()
        done = False
        for _ in range(MAX_PAGES):
            var request = ListPendingRequest(UInt32(0), page_token.copy(), False)
            var bytes = self._unary(LIST_PENDING, String(_LIST_PENDING_PATH), _encode(request))
            var page = _decode[ListPendingResponse](LIST_PENDING, bytes^)
            for i in range(len(page.requests)):
                pending.append(page.requests[i].copy())
            if page.next_page_token.byte_length() == 0:
                done = True
                break
            page_token = page.next_page_token.copy()
        if not done:
            raise ReadError.too_many_pages(LIST_PENDING)
        return Snapshot.of(records, pending)


def _encode[T: Serializable](message: T) -> List[UInt8]:
    """The bytes of `message`; encoding a message of these types does not fail, and an empty request would be refused by the
    coordinator as a status of its own."""
    try:
        return encode_proto(message)
    except:
        return List[UInt8]()


def _decode[T: Serializable](rpc: String, var bytes: List[UInt8]) raises ReadError -> T:
    """The message in `bytes`; the status `Internal` when it does not decode, as tonic reports a body that does not."""
    try:
        return decode_proto[T](bytes^)
    except e:
        raise ReadError.call(rpc, 13, String("failed to decode Protobuf message: ", e))
