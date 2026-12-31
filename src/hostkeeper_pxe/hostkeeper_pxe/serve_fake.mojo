# =============================================================================
# serve_fake.mojo -- the fake coordinator of the tests: the operator API's `Enrollment` service, over TLS on a loopback port
# the kernel chooses, answering from lists the test sets and changes, a page at a time when the test asks for small pages,
# and refusing every call with a status the test sets. Every other call is unimplemented.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/fake.rs, over komira's `HttpServer` with a gRPC dispatcher. The server
# is stepped on a thread of its own until the fake is dropped.
#
# Where this differs from the Rust:
#   * The certificates are komira's `http_core` test fixtures, staged by the BUCK's `test_data` (`tls/leaf_cert.pem`,
#     `tls/leaf_key.pem`, `tls/root_ca.pem`, and the `other_*` pair for "another CA"), where Rust makes a PKI with rcgen. The
#     certificate names `localhost` and `127.0.0.1`.
#   * komira's gRPC dispatch gives the handler no request headers, so the fake cannot record `authorization`; it records
#     the page token of every call (`tokens`) and nothing of the bearer. `bearers` is the count of calls.
# =============================================================================

from atomic_alias import AtomicI64
from connect.codec_grpc import GRPC_CONTENT_TYPE_PROTO, grpc_decode_stream, grpc_encode_unary, grpc_percent_encode_message
from connect.status import GRPC_STATUS_OK
from http_core.tls import TlsConfig
from http_core.transport.grpc_emit import (
    GRPC_KIND_UNARY,
    GrpcDispatch,
    GrpcResponse,
    GrpcStreamDispatch,
    GrpcStreamResponse,
)
from http_core.transport.grpc_metadata import GrpcMetadata
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig
from proto_codec import decode_proto, encode_proto
from std.memory import ArcPointer
from std.pathlib import Path
from sync import SpinMutex

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import (
    HostHeld,
    InventoryMatch,
    InventoryRecord,
    ListPendingRequest,
    ListPendingResponse,
    ListRecordsRequest,
    ListRecordsResponse,
    PendingEnrollment,
    EnrollmentRequestState,
    RecordState,
)

comptime _LIST_RECORDS_PATH = "/hostkeeper.operator.v1.Enrollment/ListRecords"
comptime _LIST_PENDING_PATH = "/hostkeeper.operator.v1.Enrollment/List"
comptime _UNIMPLEMENTED: UInt8 = 12
comptime _SERVE_POLL_US: Int32 = 5000


struct Pki(Copyable, Movable):
    """A CA and a server certificate for `127.0.0.1` it signed, as PEM."""

    var ca: String
    var cert: String
    var key: String

    def __init__(out self, ca: String, cert: String, key: String):
        self.ca = ca.copy()
        self.cert = cert.copy()
        self.key = key.copy()


def pki() raises -> Pki:
    """The PKI the coordinator serves with and a client trusts."""
    return Pki(
        Path("tls/root_ca.pem").read_text(), Path("tls/leaf_cert.pem").read_text(), Path("tls/leaf_key.pem").read_text()
    )


def other_pki() raises -> Pki:
    """A second PKI, unrelated to `pki()`: its CA does not sign what `pki()` serves."""
    return Pki(
        Path("tls/other_ca.pem").read_text(),
        Path("tls/other_leaf_cert.pem").read_text(),
        Path("tls/other_leaf_key.pem").read_text(),
    )


struct _State(Movable):
    var lock: SpinMutex
    var records: List[InventoryRecord]
    var pending: List[PendingEnrollment]
    var refuse_code: Int
    """The status every call is refused with; -1 when none."""
    var refuse_message: String
    var page: Int
    """The entries of one page; every entry on one page when 0."""
    var endless: Bool
    """Every page names a next page, so the list never ends."""
    var tokens: List[String]
    """The page token of every call, in order."""
    var stop: AtomicI64

    def __init__(out self):
        self.lock = SpinMutex()
        self.records = List[InventoryRecord]()
        self.pending = List[PendingEnrollment]()
        self.refuse_code = -1
        self.refuse_message = String()
        self.page = 0
        self.endless = False
        self.tokens = List[String]()
        self.stop = AtomicI64(Int64(0))


struct Fake(Copyable, Movable):
    """What the fake answers and what it saw, shared by every copy of the handle."""

    var _cell: ArcPointer[_State]

    def __init__(out self):
        self._cell = ArcPointer[_State](_State())

    def set_records(self, var records: List[InventoryRecord]):
        """Sets the inventory."""
        self._cell[].lock.lock()
        self._cell[].records = records^
        self._cell[].lock.unlock()

    def records(self) -> List[InventoryRecord]:
        """A copy of the inventory."""
        self._cell[].lock.lock()
        var out = self._cell[].records.copy()
        self._cell[].lock.unlock()
        return out^

    def set_pending(self, var pending: List[PendingEnrollment]):
        """Sets the pending requests."""
        self._cell[].lock.lock()
        self._cell[].pending = pending^
        self._cell[].lock.unlock()

    def set_refuse(self, code: Int, message: String):
        """Refuses every call with the status `code` and `message`; a negative `code` stops refusing."""
        self._cell[].lock.lock()
        self._cell[].refuse_code = code
        self._cell[].refuse_message = message.copy()
        self._cell[].lock.unlock()

    def set_page(self, size: Int):
        """Sets the entries of one page."""
        self._cell[].lock.lock()
        self._cell[].page = size
        self._cell[].lock.unlock()

    def set_endless(self, endless: Bool):
        """Makes every page name a next page, or not."""
        self._cell[].lock.lock()
        self._cell[].endless = endless
        self._cell[].lock.unlock()

    def tokens(self) -> List[String]:
        """The page token of every call so far, in order."""
        self._cell[].lock.lock()
        var out = self._cell[].tokens.copy()
        self._cell[].lock.unlock()
        return out^

    def calls(self) -> Int:
        """How many calls so far."""
        self._cell[].lock.lock()
        var n = len(self._cell[].tokens)
        self._cell[].lock.unlock()
        return n

    def stop(self):
        """Asks the serving thread to end."""
        _ = self._cell[].stop.fetch_add(Int64(1))

    def stopped(self) -> Bool:
        """Whether the serving thread is asked to end."""
        return self._cell[].stop.load() != Int64(0)


def _decimal(text: String) -> Int:
    var n = 0
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            return 0
        n = n * 10 + (b - 48)
    return n


def _error(status: Int, message: String) -> GrpcResponse:
    return GrpcResponse(
        List[UInt8](),
        UInt16(200),
        UInt8(status),
        grpc_percent_encode_message(message),
        String(GRPC_CONTENT_TYPE_PROTO),
        True,
    )


def _first_message(request_body: List[UInt8]) raises -> List[UInt8]:
    """The payload of the first envelope of a unary request body."""
    var envelopes = grpc_decode_stream(Span(request_body))
    var out = List[UInt8]()
    if len(envelopes) > 0:
        var view = envelopes[0].payload
        for i in range(len(view)):
            out.append(view[i])
    return out^


struct _Service(GrpcDispatch, GrpcStreamDispatch, Movable, Deinitable):
    """The `Enrollment` service of the fake: `List` and `ListRecords` from the fake's lists, the rest unimplemented."""

    var fake: Fake

    def __init__(out self, var fake: Fake):
        self.fake = fake^

    def _page(
        mut self, token: String, total: Int, mut from_at: Int, mut to_at: Int, mut next: String
    ) -> Int:
        """The bounds of the page after `token` of a list of `total` entries, and its next token, as the fake pages them;
        the status the call is refused with when it is, else -1."""
        var state = self.fake._cell
        state[].lock.lock()
        state[].tokens.append(token.copy())
        var refused = state[].refuse_code
        var size = state[].page
        var endless = state[].endless
        state[].lock.unlock()
        if refused >= 0:
            return refused
        from_at = _decimal(token)
        if size == 0:
            size = total if total > 1 else 1
        to_at = from_at + size
        if to_at > total:
            to_at = total
        if from_at > to_at:
            from_at = to_at
        next = String()
        if endless or to_at < total:
            next = String(to_at)
        return -1

    def dispatch_grpc(
        mut self, path: String, content_type: String, metadata: GrpcMetadata, request_body: List[UInt8]
    ) -> GrpcResponse:
        try:
            if path == _LIST_RECORDS_PATH:
                var request = decode_proto[ListRecordsRequest](_first_message(request_body))
                self.fake._cell[].lock.lock()
                var all = self.fake._cell[].records.copy()
                self.fake._cell[].lock.unlock()
                var from_at = 0
                var to_at = 0
                var next = String()
                var refused = self._page(request.page_token, len(all), from_at, to_at, next)
                if refused >= 0:
                    return self._refusal(refused)
                var records = List[InventoryRecord]()
                for i in range(from_at, to_at):
                    records.append(all[i].copy())
                var answer = ListRecordsResponse(records^, next^)
                return self._ok(encode_proto(answer))
            if path == _LIST_PENDING_PATH:
                var request = decode_proto[ListPendingRequest](_first_message(request_body))
                self.fake._cell[].lock.lock()
                var all = self.fake._cell[].pending.copy()
                self.fake._cell[].lock.unlock()
                var from_at = 0
                var to_at = 0
                var next = String()
                var refused = self._page(request.page_token, len(all), from_at, to_at, next)
                if refused >= 0:
                    return self._refusal(refused)
                var requests = List[PendingEnrollment]()
                for i in range(from_at, to_at):
                    requests.append(all[i].copy())
                var answer = ListPendingResponse(requests^, next^)
                return self._ok(encode_proto(answer))
            return _error(Int(_UNIMPLEMENTED), String("not in the fake"))
        except e:
            return _error(13, String(e))

    def _refusal(self, code: Int) -> GrpcResponse:
        self.fake._cell[].lock.lock()
        var message = self.fake._cell[].refuse_message.copy()
        self.fake._cell[].lock.unlock()
        return _error(code, message)

    def _ok(self, bytes: List[UInt8]) -> GrpcResponse:
        return GrpcResponse(
            grpc_encode_unary(Span(bytes)),
            UInt16(200),
            GRPC_STATUS_OK,
            String(""),
            String(GRPC_CONTENT_TYPE_PROTO),
            True,
        )

    def grpc_stream_kind(self, path: String) -> UInt8:
        return GRPC_KIND_UNARY

    def dispatch_grpc_stream(
        mut self, path: String, content_type: String, kind: UInt8, metadata: GrpcMetadata, request_body: List[UInt8]
    ) -> GrpcStreamResponse:
        return GrpcStreamResponse.unimplemented()


struct _Serving(ThreadBody):
    var server: HttpServer[_Service]
    var fake: Fake

    def __init__(out self, var server: HttpServer[_Service], var fake: Fake):
        self.server = server^
        self.fake = fake^

    def run(mut self) raises:
        while not self.fake.stopped():
            _ = self.server.serve_one_iteration(_SERVE_POLL_US)


struct Coordinator(Movable):
    """The fake on a loopback port with TLS; it stops when dropped."""

    var fake: Fake
    var port: Int
    var _thread: Optional[NamedThread[_Serving]]

    def __init__(out self, pki: Pki, var fake: Fake) raises:
        """The fake serving `fake` with the server certificate of `pki`, on a port the kernel chooses."""
        var config = TlsConfig()
        config.set_cipher_preferences(String("default_tls13"))
        config.load_cert(pki.cert.copy(), pki.key.copy())
        var alpn = List[String]()
        alpn.append(String("h2"))
        alpn.append(String("http/1.1"))
        config.set_alpn_protocols(alpn)
        var server = HttpServer[_Service](
            config=HttpServerConfig.default_ephemeral(), router=Router(), tls_config=config^, grpc=_Service(fake.copy())
        )
        self.port = Int(server.local_port())
        self.fake = fake.copy()
        self._thread = Optional[NamedThread[_Serving]](NamedThread[_Serving](String("fake-coord"), _Serving(server^, fake^)))

    @staticmethod
    def start(pki: Pki, var fake: Fake) raises -> Coordinator:
        """The fake serving `fake` with the server certificate of `pki`."""
        return Coordinator(pki, fake^)

    def alive(self):
        """Marks the point up to which the coordinator is needed: a value is dropped after its last use, and the fake stops
        when it is dropped, so a test calls this at its end."""
        pass

    def endpoint(self) -> String:
        """Its endpoint, as `--coordinator` names it."""
        return String("https://127.0.0.1:", self.port)

    def __deinit__(deinit self):
        self.fake.stop()
        if self._thread:
            try:
                var joined = self._thread.take()
                _ = joined.join()
            except:
                pass


def inventory_record(host_id: String, macs: List[String], enrolled: Bool) -> InventoryRecord:
    """A record of the inventory, its approval window open: one a host is enrolled against is held as approved, any other is
    held by no host."""
    var held = HostHeld.HOST_HELD_APPROVED if enrolled else HostHeld.HOST_HELD_NONE
    return InventoryRecord(
        host_id.copy(),
        String(),
        macs.copy(),
        String(),
        String(),
        String(),
        String(),
        UInt64(0),
        enrolled,
        HostHeld(held),
        UInt64(0),
        RecordState(RecordState.RECORD_STATE_OPEN),
        String(),
        UInt64(0),
        ProtoPlatform(ProtoPlatform.PLATFORM_UNSPECIFIED),
        String(),
        String(),
        UInt64(0),
        UInt32(0),
    )


def pending_request(request_id: String, host_id: String) -> PendingEnrollment:
    """A pending request matched to the record of `host_id`."""
    return PendingEnrollment(
        request_id.copy(),
        String(),
        None,
        String(),
        UInt64(0),
        String(),
        False,
        False,
        InventoryMatch(InventoryMatch.INVENTORY_MATCH_MATCHED),
        host_id.copy(),
        String(),
        List[String](),
        EnrollmentRequestState(EnrollmentRequestState.ENROLLMENT_REQUEST_STATE_UNSPECIFIED),
        String(),
        UInt64(0),
        UInt64(0),
        List[String](),
        String(),
        String(),
        RecordState(RecordState.RECORD_STATE_UNSPECIFIED),
        UInt64(0),
        String(),
    )
