# =============================================================================
# ssh_book.mojo -- the book of the SSH tunnels: the `Book` port, its types, the audit details and the words of a tunnel's end.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_book.rs (docs/design/ssh-through-coordinator.md, sections 7 and 8).
#
# The book holds where each host was last heard from, the host keys it reports and the ones an operator pinned, and the tunnels open
# on every coordinator instance. Like the ledger of the certificates (`ssh_ledger.mojo`), every time in it is the database's clock and
# every write that says something happened writes its audit line in the same transaction, chained with the certificates' lines: a
# tunnel whose line cannot be written is not opened. Nothing another instance needs is held in a process: an instance knows its own
# tunnels' sockets, and the book knows the rest, so one tunnel per operator per host holds across any number of instances, and a
# tunnel whose instance vanished is closed in the audit by another's reaper.
#
# The details of the audit lines are hashed into the chain, so their bytes are a stored format (decision B8): the keys in the order the
# Rust structs declare them, with serde_json's string escapes, held by the exact texts of `tests/test_ssh_book.mojo`.
#
# Differences from the Rust code:
# - `Book` is a trait the memory book and the Postgres book implement (one suite, `ssh_book_conformance.mojo`, runs on both); the
#   Rust trait is a trait object with the Postgres implementation and a test one.
# - Every error is a kind and a text, raised as a typed error; `Cause` is a value over a number, as the other closed sets of the
#   coordinator's packages are.
# =============================================================================

from hostkeeper_coordinator_ssh.ssh_ledger import json_string

comptime TUNNEL_OPEN: StaticString = "ssh_tunnel_open"
"""The `action` of the line of a tunnel that was opened."""
comptime TUNNEL_CLOSE: StaticString = "ssh_tunnel_close"
"""The `action` of the line of a tunnel that ended."""
comptime ADDRESS_CHANGED: StaticString = "ssh_address_changed"
"""The `action` of the line of a host that heartbeats from another address than before."""
comptime HOSTKEY_CHANGED: StaticString = "ssh_hostkey_changed"
"""The `action` of the line of a host that reports host keys other than its pin."""
comptime HOSTKEY_PINNED: StaticString = "ssh_hostkey_pinned"
"""The `action` of the line of host keys an operator pinned."""
comptime COORDINATOR: StaticString = "coordinator"
"""Who the lines the coordinator writes by itself are by."""


struct Cause(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a tunnel ended: the words `Close.cause` carries and the audit holds."""

    var _kind: Int

    comptime EOF = Cause(0)
    comptime IDLE = Cause(1)
    comptime MAX_SESSION = Cause(2)
    comptime TOKEN_REVOKED = Cause(3)
    comptime REVOKED = Cause(4)
    comptime NOT_PERMITTED = Cause(5)
    comptime HOST_CLOSED = Cause(6)
    comptime COORDINATOR_STOPPING = Cause(7)
    comptime INSTANCE_LOST = Cause(8)
    comptime ERROR = Cause(9)

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def as_str(self) -> String:
        """The word of the cause."""
        if self == Cause.EOF:
            return String("eof")
        if self == Cause.IDLE:
            return String("idle")
        if self == Cause.MAX_SESSION:
            return String("max_session")
        if self == Cause.TOKEN_REVOKED:
            return String("token_revoked")
        if self == Cause.REVOKED:
            return String("revoked")
        if self == Cause.NOT_PERMITTED:
            return String("not_permitted")
        if self == Cause.HOST_CLOSED:
            return String("host_closed")
        if self == Cause.COORDINATOR_STOPPING:
            return String("coordinator_stopping")
        if self == Cause.INSTANCE_LOST:
            return String("instance_lost")
        return String("error")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Opening(Copyable, Equatable, Movable, Writable):
    """What a tunnel to be opened asks of the book."""

    var operator: String
    var host_id: String
    var serial: UInt64
    """The certificate the operator holds for the host."""
    var instance: String
    """The instance that will hold the socket."""
    var live_secs: UInt64
    """How recent the host's last heartbeat must be."""
    var per_operator: UInt64
    """The most tunnels one operator holds over every instance."""

    def __init__(
        out self,
        var operator: String,
        var host_id: String,
        serial: UInt64,
        var instance: String,
        live_secs: UInt64,
        per_operator: UInt64,
    ):
        self.operator = operator^
        self.host_id = host_id^
        self.serial = serial
        self.instance = instance^
        self.live_secs = live_secs
        self.per_operator = per_operator

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operator == other.operator
            and self.host_id == other.host_id
            and self.serial == other.serial
            and self.instance == other.instance
            and self.live_secs == other.live_secs
            and self.per_operator == other.per_operator
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.operator, "@", self.host_id, "#", self.serial)


struct Opened(Copyable, Equatable, Movable, Writable):
    """A tunnel the book recorded: its id, the address of the host it was heard from and the database's time."""

    var id: UInt64
    var address: String
    var opened_unix: UInt64

    def __init__(out self, id: UInt64, var address: String, opened_unix: UInt64):
        self.id = id
        self.address = address^
        self.opened_unix = opened_unix

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.address == other.address and self.opened_unix == other.opened_unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.id, "@", self.address)


struct OpenRefused(Copyable, Equatable, Movable, Writable):
    """Why the book did not open a tunnel, the first defect in the order of the kinds."""

    var kind: UInt8
    var why: String

    comptime BAD_SERIAL: UInt8 = 0
    """The operator has no such certificate for the host: none, another operator's, another host's, expired or revoked."""
    comptime NO_ADDRESS: UInt8 = 1
    """The host was never heard from."""
    comptime HOST_NOT_LIVE: UInt8 = 2
    """The host's last heartbeat is older than `live_secs`."""
    comptime TOO_MANY: UInt8 = 3
    """The operator holds `per_operator` tunnels, or one to this host already."""
    comptime UNWRITTEN: UInt8 = 4
    """The book could not be written (the database's words in `why`): nothing changed."""

    def __init__(out self, kind: UInt8, var why: String):
        self.kind = kind
        self.why = why^

    @staticmethod
    def unwritten(why: String) -> OpenRefused:
        return OpenRefused(OpenRefused.UNWRITTEN, why.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == OpenRefused.BAD_SERIAL:
            writer.write("bad_serial")
        elif self.kind == OpenRefused.NO_ADDRESS:
            writer.write("no_address")
        elif self.kind == OpenRefused.HOST_NOT_LIVE:
            writer.write("host_not_live")
        elif self.kind == OpenRefused.TOO_MANY:
            writer.write("too_many_tunnels")
        else:
            writer.write("the book could not be written: ", self.why)


struct Closing(Copyable, Equatable, Movable, Writable):
    """What a tunnel that ended tells the book: why, and the bytes each way."""

    var id: UInt64
    var cause: Cause
    var bytes_up: UInt64
    var bytes_down: UInt64

    def __init__(out self, id: UInt64, cause: Cause, bytes_up: UInt64, bytes_down: UInt64):
        self.id = id
        self.cause = cause
        self.bytes_up = bytes_up
        self.bytes_down = bytes_down

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.cause == other.cause
            and self.bytes_up == other.bytes_up
            and self.bytes_down == other.bytes_down
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.id, " ", self.cause)


struct Polled(Copyable, Equatable, Movable, Writable):
    """What a poll of the book tells an instance: the tunnels whose certificate was revoked, the ids the book does not hold, and how
    many tunnels of lost instances it closed."""

    var revoked: List[UInt64]
    var gone: List[UInt64]
    var reaped: UInt64

    def __init__(out self):
        self.revoked = List[UInt64]()
        self.gone = List[UInt64]()
        self.reaped = 0

    def __init__(out self, var revoked: List[UInt64], var gone: List[UInt64], reaped: UInt64):
        self.revoked = revoked^
        self.gone = gone^
        self.reaped = reaped

    def __eq__(self, other: Self) -> Bool:
        return self.revoked == other.revoked and self.gone == other.gone and self.reaped == other.reaped

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("revoked ", len(self.revoked), ", gone ", len(self.gone), ", reaped ", self.reaped)


struct HostKeys(Copyable, Equatable, Movable, Writable):
    """The host keys of a host: the set an operator pinned, if any, and the set the host reports."""

    var pinned: Optional[List[String]]
    var reported: List[String]

    def __init__(out self):
        self.pinned = Optional[List[String]]()
        self.reported = List[String]()

    def __init__(out self, var pinned: Optional[List[String]], var reported: List[String]):
        self.pinned = pinned^
        self.reported = reported^

    def state(self) -> String:
        """`no_pin` without a pin, `changed` for a pin and a different non-empty report, else `pinned`."""
        if not self.pinned:
            return String("no_pin")
        if len(self.reported) > 0 and not same_set(self.pinned.value(), self.reported):
            return String("changed")
        return String("pinned")

    def __eq__(self, other: Self) -> Bool:
        return self.pinned == other.pinned and self.reported == other.reported

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.state())


def _contains(list: List[String], item: String) -> Bool:
    for i in range(len(list)):
        if list[i] == item:
            return True
    return False


def same_set(a: List[String], b: List[String]) -> Bool:
    """Whether `a` and `b` hold the same fingerprints: order and repeats do not matter."""
    for i in range(len(a)):
        if not _contains(b, a[i]):
            return False
    for i in range(len(b)):
        if not _contains(a, b[i]):
            return False
    return True


struct PinRefused(Copyable, Equatable, Movable, Writable):
    """Why the book did not pin host keys."""

    var kind: UInt8
    var why: String

    comptime NOT_REPORTED: UInt8 = 0
    """The host never reported these keys (as a set): an operator's typing alone is no ground for trust."""
    comptime UNWRITTEN: UInt8 = 1
    """The book could not be written (the database's words in `why`): nothing changed."""

    def __init__(out self, kind: UInt8, var why: String):
        self.kind = kind
        self.why = why^

    @staticmethod
    def not_reported() -> PinRefused:
        return PinRefused(PinRefused.NOT_REPORTED, String())

    @staticmethod
    def unwritten(why: String) -> PinRefused:
        return PinRefused(PinRefused.UNWRITTEN, why.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == PinRefused.NOT_REPORTED:
            writer.write("not_reported")
        else:
            writer.write("the book could not be written: ", self.why)


struct BookError(Copyable, Equatable, Movable, Writable):
    """The book could not be read or written: the database's words."""

    var why: String

    def __init__(out self, var why: String):
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the book could not be read or written: ", self.why)


trait Book(Copyable, Deinitable, Movable):
    """Where the hosts' addresses and keys, the pins and the open tunnels are kept: the database's tables (`PgBook`), or, in a test,
    memory (`MemoryBook`). The Postgres book passes the same suite the memory one does."""

    def heard(self, host_id: String, address: String, reported: List[String]) raises BookError:
        """Notes that the host was heard from at `address` (an IP address, as text) reporting host keys `reported` (none when it
        reports none: the set reported before stays). Writes `ssh_address_changed` when the address differs from the last one and
        `ssh_hostkey_changed` when the report differs from the pin and from the report before; nothing changes when a line that must
        be written cannot be. Raises `BookError`."""
        ...

    def host_keys(self, host_id: String) raises BookError -> HostKeys:
        """The pin and the reported set of the host: none and empty for a host never heard from."""
        ...

    def pin(self, by: String, host_id: String, fingerprints: List[String]) raises PinRefused:
        """Pins `fingerprints` as the host's keys, with its line. Raises `PinRefused.NOT_REPORTED` unless they are, as a set, the keys
        the host reports, and `UNWRITTEN`."""
        ...

    def open(self, opening: Opening) raises OpenRefused -> Opened:
        """Records a tunnel and its line, after the checks, in the order of `OpenRefused`'s kinds."""
        ...

    def close(self, closing: Closing) raises BookError:
        """Removes the tunnel and writes its line; a tunnel the book does not hold is no error and writes nothing."""
        ...

    def poll(self, instance: String, ids: List[UInt64], stale_secs: UInt64) raises BookError -> Polled:
        """What `instance` holds (`ids`): refreshes those of its tunnels, closes as `instance_lost` every tunnel not among `ids` that
        was not refreshed for `stale_secs`, and says which of its own were revoked and which the book does not hold."""
        ...


# =============================================================================
# The details, as JSON text: their keys in the order the Rust structs declare them (the text is hashed into the chain).
# =============================================================================


def open_detail(id: UInt64, serial: UInt64, address: String, instance: String) -> String:
    """The detail of the line of a tunnel that was opened."""
    return (
        String('{"tunnel":')
        + String(id)
        + ',"serial":'
        + String(serial)
        + ',"address":'
        + json_string(address)
        + ',"instance":'
        + json_string(instance)
        + "}"
    )


def close_detail(id: UInt64, cause: Cause, counted: Bool, bytes_up: UInt64, bytes_down: UInt64, seconds_open: UInt64) -> String:
    """The detail of the line of a tunnel that ended: the byte counts are left out (`counted` false) for a tunnel whose instance was
    lost."""
    var text = String('{"tunnel":') + String(id) + ',"cause":' + json_string(cause.as_str())
    if counted:
        text += ',"bytes_up":' + String(bytes_up) + ',"bytes_down":' + String(bytes_down)
    text += ',"seconds_open":' + String(seconds_open) + "}"
    return text^


def address_detail(before: String, after: String) -> String:
    """The detail of the line of a host that came from another address."""
    return String('{"before":') + json_string(before) + ',"after":' + json_string(after) + "}"


def _strings(items: List[String]) -> String:
    var text = String("[")
    for i in range(len(items)):
        if i > 0:
            text += ","
        text += json_string(items[i])
    text += "]"
    return text^


def keys_detail(pinned: List[String], reported: List[String]) -> String:
    """The detail of the line of host keys pinned, or reported other than the pin."""
    return String('{"pinned":') + _strings(pinned) + ',"reported":' + _strings(reported) + "}"
