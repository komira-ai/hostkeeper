# =============================================================================
# record_key.mojo -- the keys of the store's records, the records themselves, and what a decision saw of them.
# =============================================================================
#
# The port of the types of crates/hostkeeper-enrollment/src/enroll/records/mod.rs (`Record`, `RecordKey`, `Seen`,
# `RecordsLock`) and of `MacNonceHash` of mac_nonce.rs. The `Records` trait that uses them is records.mojo.
#
# Differences from the Rust:
# - The Rust enums `Record`, `RecordKey` and `Seen` are structs with a `kind` (the `comptime` constants of the variant) and
#   the message of that kind in an `Optional` field. The generated messages (`hostkeeper_enrollment_store`) are not
#   `Equatable`, so two records are the same when their encodings by komira's `encode_proto` are (`Record.same_as`). That
#   encoder writes the fields in field order, one at its default value included (an unset `optional` is left out), so two
#   messages encode alike when their fields are equal: the Rust derive's field-by-field comparison. Its bytes are not prost's
#   (prost leaves a default-valued field out); records are compared Mojo encoding to Mojo encoding only, never to bytes the
#   Rust wrote.
# - A host and a deny record hold their key as text (`host_id`): `Record.of_host(host_id, message)` carries the parsed id.
#   `Record.of_host_message(message)` parses the message's own text, and leaves the id out when it does not parse, so that
#   `key()` refuses the record as unkeyed (`Record::key` of Rust, which parses the text); likewise `of_deny_message`.
# - `Seen` has no `of_host`: a store makes the `Seen` of a host it loaded with `Seen.of(RecordKey.host_key(id),
#   Record.of_host(id, host))`.
# - `Seen.holds` takes the record the records hold now (`Optional[Record]`), where Rust takes the records and reads; the
#   caller reads them through its own port.
# - `RecordsLock` has no file (no `flock`, no file records) and no drop: `in_process()` and `none()` say whether the store
#   takes its own mutex too; Mojo's store has no thread, so a lock is a value only.
# - `RecordKey.place()` is the place the in-memory fake gives (`memory/<what>/<hex or id>`): a Rust `Records::place` of another
#   implementation says its own.
# - `MacNonceHash` hashes with komira's `crypto.sha256` (Decision D15), and its `write_to` writes `MacNonceHash(..)`, the
#   Rust `Debug`, so a log line never shows a byte of it.
# =============================================================================

from crypto import hex_lower, sha256
from proto_codec import encode_proto

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment_store.store import Deny, Host, Issued, MacNonce, Request, SerialCounter


def _bytes_less(a: List[UInt8], b: List[UInt8]) -> Bool:
    """Whether `a` sorts before `b`, byte by byte from the first, a prefix before what extends it."""
    var common = len(a) if len(a) < len(b) else len(b)
    for i in range(common):
        if a[i] != b[i]:
            return a[i] < b[i]
    return len(a) < len(b)


# =============================================================================
# MacNonceHash.
# =============================================================================


struct MacNonceHash(Copyable, Equatable, Movable, Writable):
    """The SHA-256 of a Mac nonce: all the store keeps of one. It writes no byte of itself."""

    var _bytes: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For this module alone, with exactly 32 bytes."""
        self._bytes = _checked.copy()

    @staticmethod
    def of(nonce: Span[UInt8, _]) -> Self:
        """The SHA-256 of `nonce` (komira's `crypto`)."""
        var digest = sha256(nonce)
        var out = List[UInt8]()
        for i in range(32):
            out.append(digest[i])
        return Self(_checked=out)

    @staticmethod
    def from_bytes(bytes: Span[UInt8, _]) -> Optional[Self]:
        """The hash whose bytes are `bytes`, which must be exactly 32."""
        if len(bytes) != 32:
            return Optional[Self]()
        var out = List[UInt8]()
        for i in range(32):
            out.append(bytes[i])
        return Optional[Self](Self(_checked=out))

    def as_bytes(self) -> List[UInt8]:
        """The 32 bytes."""
        return self._bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return self._bytes != other._bytes

    def __lt__(self, other: Self) -> Bool:
        return _bytes_less(self._bytes, other._bytes)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MacNonceHash(..)")


# =============================================================================
# RecordKey.
# =============================================================================


struct RecordKey(Copyable, Equatable, Movable, Writable):
    """Which record: what a record is kept under, and what `place` of `Records` names. Keys order by kind (request, issued,
    host, deny, Mac nonce, serial), then by hash bytes, then by host id: the order of the Rust `derive(Ord)`."""

    comptime REQUEST: UInt8 = 0
    comptime ISSUED: UInt8 = 1
    comptime HOST: UInt8 = 2
    comptime DENY: UInt8 = 3
    comptime MAC_NONCE: UInt8 = 4
    comptime SERIAL: UInt8 = 5
    """The serial counter, of which there is one."""

    var kind: UInt8
    """One of the constants."""
    var hash: List[UInt8]
    """32 bytes for `REQUEST`, `ISSUED` and `MAC_NONCE`; empty otherwise."""
    var host: String
    """The host id of `HOST` and `DENY`; empty otherwise."""

    def __init__(out self, kind: UInt8, var hash: List[UInt8], var host: String):
        self.kind = kind
        self.hash = hash^
        self.host = host^

    @staticmethod
    def request(id: KeyHash) -> Self:
        """The request `id`."""
        return Self(Self.REQUEST, id.as_bytes(), String())

    @staticmethod
    def issued(id: KeyHash) -> Self:
        """The certificate of request `id`."""
        return Self(Self.ISSUED, id.as_bytes(), String())

    @staticmethod
    def host_key(host: HostId) -> Self:
        """The host `host`."""
        return Self(Self.HOST, List[UInt8](), host.as_str())

    @staticmethod
    def deny(host: HostId) -> Self:
        """The deny row of `host`."""
        return Self(Self.DENY, List[UInt8](), host.as_str())

    @staticmethod
    def mac_nonce(hash: MacNonceHash) -> Self:
        """The Mac nonce of SHA-256 `hash`."""
        return Self(Self.MAC_NONCE, hash.as_bytes(), String())

    @staticmethod
    def serial() -> Self:
        """The serial counter."""
        return Self(Self.SERIAL, List[UInt8](), String())

    def __lt__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return self.kind < other.kind
        if self.hash != other.hash:
            return _bytes_less(self.hash, other.hash)
        return self.host < other.host

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.hash == other.hash and self.host == other.host

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def place(self) -> String:
        """Where the in-memory fake keeps the record: `memory/requests/<hex>`, `memory/issued/<hex>`,
        `memory/hosts/<id>`, `memory/deny/<id>`, `memory/mac-nonces/<hex>` or `memory/serial`."""
        if self.kind == Self.REQUEST:
            return String("memory/requests/") + hex_lower(Span(self.hash))
        if self.kind == Self.ISSUED:
            return String("memory/issued/") + hex_lower(Span(self.hash))
        if self.kind == Self.HOST:
            return String("memory/hosts/") + self.host
        if self.kind == Self.DENY:
            return String("memory/deny/") + self.host
        if self.kind == Self.MAC_NONCE:
            return String("memory/mac-nonces/") + hex_lower(Span(self.hash))
        return String("memory/serial")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.place())


# =============================================================================
# Record.
# =============================================================================


struct Record(Copyable, Movable):
    """One record a commit writes: a request, an issued certificate, a host, a deny row, a Mac nonce or the serial counter,
    each kept under the key its fields give (`key`)."""

    comptime REQUEST: UInt8 = 0
    """Kept under its `request_id`."""
    comptime ISSUED: UInt8 = 1
    """Kept under its `request_id`: the certificate of the request's current round."""
    comptime HOST: UInt8 = 2
    """Kept under its `host_id`."""
    comptime DENY: UInt8 = 3
    """Kept under its `host_id`."""
    comptime MAC_NONCE: UInt8 = 4
    """Kept under its `nonce_sha256`."""
    comptime SERIAL: UInt8 = 5
    """The serial counter."""

    var kind: UInt8
    """One of the constants."""
    var request: Optional[Request]
    var issued: Optional[Issued]
    var host: Optional[Host]
    var deny: Optional[Deny]
    var mac_nonce: Optional[MacNonce]
    var serial: Optional[SerialCounter]
    var host_id: Optional[HostId]
    """The key of a `HOST` or `DENY` record, parsed; none when the message's text does not parse."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.request = Optional[Request]()
        self.issued = Optional[Issued]()
        self.host = Optional[Host]()
        self.deny = Optional[Deny]()
        self.mac_nonce = Optional[MacNonce]()
        self.serial = Optional[SerialCounter]()
        self.host_id = Optional[HostId]()

    @staticmethod
    def of_request(r: Request) -> Self:
        """The request `r`, kept under its `request_id`."""
        var out = Self(Self.REQUEST)
        out.request = Optional[Request](r.copy())
        return out^

    @staticmethod
    def of_issued(r: Issued) -> Self:
        """The certificate record `r`, kept under its `request_id`."""
        var out = Self(Self.ISSUED)
        out.issued = Optional[Issued](r.copy())
        return out^

    @staticmethod
    def of_host(host_id: HostId, h: Host) -> Self:
        """The host `h`, kept under `host_id`."""
        var out = Self(Self.HOST)
        out.host = Optional[Host](h.copy())
        out.host_id = Optional[HostId](host_id.copy())
        return out^

    @staticmethod
    def of_host_message(h: Host) -> Self:
        """The host `h`, kept under the id its own `host_id` text names; a text that is no host id leaves the record
        unkeyed (`key` refuses it)."""
        var out = Self(Self.HOST)
        out.host = Optional[Host](h.copy())
        try:
            out.host_id = Optional[HostId](HostId.parse(h.host_id))
        except:
            pass
        return out^

    @staticmethod
    def of_deny(host_id: HostId, d: Deny) -> Self:
        """The deny row `d`, kept under `host_id`."""
        var out = Self(Self.DENY)
        out.deny = Optional[Deny](d.copy())
        out.host_id = Optional[HostId](host_id.copy())
        return out^

    @staticmethod
    def of_deny_message(d: Deny) -> Self:
        """The deny row `d`, kept under the id its own `host_id` text names; a text that is no host id leaves the record
        unkeyed (`key` refuses it)."""
        var out = Self(Self.DENY)
        out.deny = Optional[Deny](d.copy())
        try:
            out.host_id = Optional[HostId](HostId.parse(d.host_id))
        except:
            pass
        return out^

    @staticmethod
    def of_mac_nonce(hash: MacNonceHash, n: MacNonce) -> Self:
        """The Mac nonce `n`, kept under `hash`. The key is read from the message's `nonce_sha256` (as Rust's `key`
        reads it), which a caller sets to `hash`: `hash` itself is not kept."""
        return Self.of_mac_nonce_message(n)

    @staticmethod
    def of_mac_nonce_message(n: MacNonce) -> Self:
        """The Mac nonce `n`, kept under its `nonce_sha256`; a field that is not 32 bytes leaves the record unkeyed."""
        var out = Self(Self.MAC_NONCE)
        out.mac_nonce = Optional[MacNonce](n.copy())
        return out^

    @staticmethod
    def of_serial(s: SerialCounter) -> Self:
        """The serial counter `s`."""
        var out = Self(Self.SERIAL)
        out.serial = Optional[SerialCounter](s.copy())
        return out^

    def key(self) raises StoreError -> RecordKey:
        """The key the record is kept under, read from its fields: `StoreError.UNKEYED` when that field does not parse (a
        request id or nonce hash that is not 32 bytes, a host id outside its grammar). No implementation keeps such a
        record."""
        if self.kind == Self.REQUEST:
            var id = KeyHash.from_bytes(Span(self.request.value().request_id))
            if not id:
                raise StoreError.unkeyed("request")
            return RecordKey.request(id.value())
        if self.kind == Self.ISSUED:
            var id = KeyHash.from_bytes(Span(self.issued.value().request_id))
            if not id:
                raise StoreError.unkeyed("issued")
            return RecordKey.issued(id.value())
        if self.kind == Self.HOST:
            if not self.host_id:
                raise StoreError.unkeyed("host")
            return RecordKey.host_key(self.host_id.value())
        if self.kind == Self.DENY:
            if not self.host_id:
                raise StoreError.unkeyed("deny")
            return RecordKey.deny(self.host_id.value())
        if self.kind == Self.MAC_NONCE:
            var hash = MacNonceHash.from_bytes(Span(self.mac_nonce.value().nonce_sha256))
            if not hash:
                raise StoreError.unkeyed("mac nonce")
            return RecordKey.mac_nonce(hash.value())
        return RecordKey.serial()

    def encoded(self) raises StoreError -> List[UInt8]:
        """The message's proto3 encoding: what two records are compared by."""
        try:
            if self.kind == Self.REQUEST:
                return encode_proto(self.request.value())
            if self.kind == Self.ISSUED:
                return encode_proto(self.issued.value())
            if self.kind == Self.HOST:
                return encode_proto(self.host.value())
            if self.kind == Self.DENY:
                return encode_proto(self.deny.value())
            if self.kind == Self.MAC_NONCE:
                return encode_proto(self.mac_nonce.value())
            return encode_proto(self.serial.value())
        except e:
            raise StoreError.corrupt(RecordKey.serial().place(), String("the record does not encode: ") + String(e))

    def same_as(self, other: Self) -> Bool:
        """Whether `other` is the same record: of the same kind, under the same host id when it has one, and of the same
        encoding."""
        if self.kind != other.kind:
            return False
        if Bool(self.host_id) != Bool(other.host_id):
            return False
        if self.host_id and self.host_id.value() != other.host_id.value():
            return False
        try:
            return self.encoded() == other.encoded()
        except:
            return False


# =============================================================================
# Seen.
# =============================================================================


struct Seen(Copyable, Movable):
    """A record as a decision read it, by its key: none when it was absent. A write given it lands only when the record
    still is so (`Records.commit`)."""

    var key: RecordKey
    """The key of the record seen."""
    var record: Optional[Record]
    """The record as read; none when it was seen absent."""

    def __init__(out self, var key: RecordKey, var record: Optional[Record]):
        self.key = key^
        self.record = record^

    @staticmethod
    def absent(key: RecordKey) -> Self:
        """The record of `key` seen absent."""
        return Self(key.copy(), Optional[Record]())

    @staticmethod
    def of(key: RecordKey, record: Record) -> Self:
        """The record of `key` seen as `record`."""
        return Self(key.copy(), Optional[Record](record.copy()))

    def holds(self, current: Optional[Record]) -> Bool:
        """Whether `current`, what the records hold under the key now (none: absent), is the record as it was seen: the
        same presence and the same record."""
        if Bool(self.record) != Bool(current):
            return False
        if not self.record:
            return True
        return self.record.value().same_as(current.value())


# =============================================================================
# RecordsLock.
# =============================================================================


struct RecordsLock(Copyable, Equatable, Movable):
    """The exclusion `Records.lock` gives: the store's own mutex, or none for records whose every write checks what its
    decision read (`Seen`) in the transaction that writes."""

    var exclusive: Bool
    """Whether the store takes its mutex too."""

    def __init__(out self, exclusive: Bool):
        self.exclusive = exclusive

    @staticmethod
    def in_process() -> Self:
        """The store's mutex, and no exclusion beyond it."""
        return Self(True)

    @staticmethod
    def none() -> Self:
        """No exclusion at all: decisions run side by side, and a write whose decision read a record another writer changed
        since is refused (`StoreError.RACED`)."""
        return Self(False)

    def __eq__(self, other: Self) -> Bool:
        return self.exclusive == other.exclusive

    def __ne__(self, other: Self) -> Bool:
        return self.exclusive != other.exclusive
