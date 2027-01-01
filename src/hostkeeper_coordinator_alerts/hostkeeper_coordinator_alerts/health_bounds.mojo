# =============================================================================
# health_bounds.mojo -- the bounds of a host's hardware health and of a service's health facts, and the checks that refuse a
# message that breaks one.
# =============================================================================
#
# Ports crates/hostkeeper-proto/src/health.rs: the bounds of `hostkeeper.agent.v1.HostHealth` (the `health` of a heartbeat) and of
# the health facts of a service (`ServiceBeat.health_reason`, `health_body` and `restarts`), field by field; `HealthError`, whose
# texts are the Rust's word for word; `check_health` and `check_service`; the sources every Linux host and every Mac is expected
# to have; and `MAX_PROBE_STEPS`, `MAX_PROBE_ARGS` and `MAX_PROBE_TEXT` of crates/hostkeeper-proto/src/lib.rs, the bounds of a
# `RemoteLoginProbe`.
#
# A `HostHealth` is also at most `MAX_HEALTH_BYTES` encoded, whatever its fields hold.
#
# Differences from the Rust:
# - The bound constants are also those of hostkeeper_daemon_health's `health_bounds.mojo` (which the daemon keeps its records
#   within); they are written again here because the coordinator does not build on a daemon package. The two must agree.
# - The encoded length is measured with komira's `proto_codec` (`encode_proto`), where the Rust measures with prost's
#   `encoded_len`. The two encoders write the same fields but not the same bytes when a field holds its default (proto_codec writes
#   it, prost leaves it out; hostkeeper_proto's README), so a health is refused for its size at a length a few bytes under prost's.
#   An encoding that fails, which nothing makes fail, counts as past the bound.
# - A field's name in a `HealthError` is a `String` where the Rust holds a `&'static str`.
#
# Not here (step H11's): the heartbeat that calls `check_health`.
# =============================================================================

from proto_codec import encode_proto

from hostkeeper_proto.agent import ServiceBeat
from hostkeeper_proto.host_health import HostHealth

comptime MAX_HEALTH_BYTES: Int = 4096
"""The most bytes a `HostHealth` encodes to."""
comptime MAX_EVENTS: Int = 6
"""The most records of `events`."""
comptime MAX_SOURCES: Int = 12
"""The most entries of `sources`."""
comptime MAX_MEMORY_DEVICES: Int = 32
"""The most devices of `baseline.memory_devices`."""
comptime MAX_DISKS: Int = 16
"""The most disks of `baseline.disks`."""
comptime MAX_NICS: Int = 8
"""The most interfaces of `baseline.nics`."""
comptime MAX_FILESYSTEMS: Int = 8
"""The most entries of `filesystems`."""

comptime MAX_EVENT_ID: Int = 64
"""The most bytes of a record's `event_id` and of its `about`; a record's `event_id` is at least one byte."""
comptime MAX_SUBJECT: Int = 32
"""The most bytes of a record's `subject`."""
comptime MAX_SOURCE: Int = 16
"""The most bytes of a record's `source`, and of a source state's `source`."""
comptime MAX_CODE: Int = 32
"""The most bytes of a record's `code`."""
comptime MAX_MESSAGE: Int = 120
"""The most bytes of a record's `message`."""
comptime MAX_RAW: Int = 256
"""The most bytes of a record's `raw`."""
comptime MAX_BOOT_ID: Int = 64
"""The most bytes of `boot_id`."""
comptime MAX_LOCATOR: Int = 32
"""The most bytes of a memory device's `locator`."""
comptime MAX_SMT: Int = 16
"""The most bytes of `baseline.smt`."""
comptime MAX_DISK_NAME: Int = 32
"""The most bytes of a disk's `name`."""
comptime MAX_NIC_NAME: Int = 16
"""The most bytes of an interface's `name`."""
comptime MAX_SOURCE_REASON: Int = 64
"""The most bytes of a source state's `reason`."""
comptime MAX_MOUNT: Int = 32
"""The most bytes of a filesystem's `mount`."""

comptime MAX_HEALTH_REASON: Int = 64
"""The most bytes of a service's `health_reason`."""
comptime MAX_HEALTH_BODY: Int = 160
"""The most bytes of a service's `health_body`."""
comptime MAX_LAST_RESULT: Int = 32
"""The most bytes of a service's `restarts.last_result`."""

comptime MAX_PROBE_STEPS: Int = 24
"""The most steps of a `RemoteLoginProbe`."""
comptime MAX_PROBE_ARGS: Int = 8
"""The most arguments of a `ProbeStep`."""
comptime MAX_PROBE_TEXT: Int = 4096
"""The most bytes of each text of a `ProbeStep` (an argument, its output, its error)."""


def expected_linux_sources() -> List[String]:
    """The sources of hardware events every Linux host is expected to have, as `SourceState.source` names them: the BMC's event
    log (`sel`), rasdaemon's database, SMART through smartmontools, and the persistent journal. One of them reported unsupported
    or unreadable is `host_not_monitored`."""
    return ["sel", "rasdaemon", "smart", "journal"]


def expected_mac_sources() -> List[String]:
    """The sources of hardware events every Mac is expected to have, as `SourceState.source` names them: its panic reports, its
    disk's SMART verdict through `diskutil`, its thermal pressure and its `system_profiler` capacity."""
    return ["panic", "diskutil", "thermal", "system_profiler"]


struct HealthError(Copyable, Equatable, Movable, Writable):
    """The bound a `HostHealth` or a service's health facts break. A field is named by its path in the message, a list's entries
    all by the list's name (`events.raw`)."""

    comptime TOO_MANY: UInt8 = 0
    """A list holds more entries than its bound."""
    comptime TOO_LONG: UInt8 = 1
    """A text is longer than its bound."""
    comptime EMPTY: UInt8 = 2
    """A text that must be given is empty."""
    comptime TOO_LARGE: UInt8 = 3
    """The whole message encodes to more bytes than `MAX_HEALTH_BYTES`."""

    var kind: UInt8
    var field: String
    """The list or the text (`TOO_MANY`, `TOO_LONG`, `EMPTY`)."""
    var count: Int
    """How many entries the list holds (`TOO_MANY`), the text's length in bytes (`TOO_LONG`), or the encoded length (`TOO_LARGE`)."""
    var max: Int
    """The bound (`TOO_MANY`, `TOO_LONG`)."""

    def __init__(out self, kind: UInt8, field: String, count: Int, max: Int):
        self.kind = kind
        self.field = field.copy()
        self.count = count
        self.max = max

    @staticmethod
    def too_many(field: String, count: Int, max: Int) -> Self:
        """The list `field` holds `count` entries, more than `max`."""
        return Self(Self.TOO_MANY, field, count, max)

    @staticmethod
    def too_long(field: String, len: Int, max: Int) -> Self:
        """The text `field` is `len` bytes, more than `max`."""
        return Self(Self.TOO_LONG, field, len, max)

    @staticmethod
    def empty(field: String) -> Self:
        """The text `field` is empty."""
        return Self(Self.EMPTY, field, 0, 0)

    @staticmethod
    def too_large(len: Int) -> Self:
        """The whole encodes to `len` bytes, more than `MAX_HEALTH_BYTES`."""
        return Self(Self.TOO_LARGE, String(), len, MAX_HEALTH_BYTES)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.field == other.field
            and self.count == other.count
            and self.max == other.max
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write(self.field, " holds ", self.count, " entries, more than ", self.max)
        elif self.kind == Self.TOO_LONG:
            writer.write(self.field, " is ", self.count, " bytes, more than ", self.max)
        elif self.kind == Self.EMPTY:
            writer.write(self.field, " is empty")
        else:
            writer.write("it encodes to ", self.count, " bytes, more than ", MAX_HEALTH_BYTES)


struct _Bound(Copyable, Movable):
    """A list's or a text's size against its bound."""

    var field: String
    var size: Int
    var max: Int

    def __init__(out self, field: String, size: Int, max: Int):
        self.field = field.copy()
        self.size = size
        self.max = max


def _first_over(bounds: List[_Bound]) -> Optional[Int]:
    """The place of the first of `bounds` whose size is past its bound."""
    for i in range(len(bounds)):
        if bounds[i].size > bounds[i].max:
            return Optional[Int](i)
    return Optional[Int]()


def _encoded_len(health: HostHealth) -> Int:
    """The bytes `health` encodes to; the bound and one more when it cannot be encoded."""
    try:
        return len(encode_proto(health))
    except:
        return MAX_HEALTH_BYTES + 1


def _count_bounds(health: HostHealth) -> List[_Bound]:
    """The lists of `health` against their bounds, in the order of the fields."""
    var devices = 0
    var disks = 0
    var nics = 0
    if health.baseline:
        devices = len(health.baseline.value().memory_devices)
        disks = len(health.baseline.value().disks)
        nics = len(health.baseline.value().nics)
    var out = List[_Bound]()
    out.append(_Bound("events", len(health.events), MAX_EVENTS))
    out.append(_Bound("baseline.memory_devices", devices, MAX_MEMORY_DEVICES))
    out.append(_Bound("baseline.disks", disks, MAX_DISKS))
    out.append(_Bound("baseline.nics", nics, MAX_NICS))
    out.append(_Bound("sources", len(health.sources), MAX_SOURCES))
    out.append(_Bound("filesystems", len(health.filesystems), MAX_FILESYSTEMS))
    return out^


def _text_bounds(health: HostHealth) -> List[_Bound]:
    """The texts of `health` against their bounds: the records', the baseline's, the boot's, the sources' and the filesystems'."""
    var out = List[_Bound]()
    for i in range(len(health.events)):
        ref e = health.events[i]
        out.append(_Bound("events.event_id", e.event_id.byte_length(), MAX_EVENT_ID))
        out.append(_Bound("events.subject", e.subject.byte_length(), MAX_SUBJECT))
        out.append(_Bound("events.source", e.source.byte_length(), MAX_SOURCE))
        out.append(_Bound("events.code", e.code.byte_length(), MAX_CODE))
        out.append(_Bound("events.message", e.message.byte_length(), MAX_MESSAGE))
        out.append(_Bound("events.raw", e.raw.byte_length(), MAX_RAW))
        out.append(_Bound("events.about", e.about.byte_length(), MAX_EVENT_ID))
    if health.baseline:
        ref b = health.baseline.value()
        for i in range(len(b.memory_devices)):
            out.append(_Bound("baseline.memory_devices.locator", b.memory_devices[i].locator.byte_length(), MAX_LOCATOR))
        out.append(_Bound("baseline.smt", b.smt.byte_length(), MAX_SMT))
        for i in range(len(b.disks)):
            out.append(_Bound("baseline.disks.name", b.disks[i].name.byte_length(), MAX_DISK_NAME))
        for i in range(len(b.nics)):
            out.append(_Bound("baseline.nics.name", b.nics[i].name.byte_length(), MAX_NIC_NAME))
    out.append(_Bound("boot_id", health.boot_id.byte_length(), MAX_BOOT_ID))
    for i in range(len(health.sources)):
        out.append(_Bound("sources.source", health.sources[i].source.byte_length(), MAX_SOURCE))
        out.append(_Bound("sources.reason", health.sources[i].reason.byte_length(), MAX_SOURCE_REASON))
    for i in range(len(health.filesystems)):
        out.append(_Bound("filesystems.mount", health.filesystems[i].mount.byte_length(), MAX_MOUNT))
    return out^


def check_health(health: HostHealth) raises HealthError:
    """Whether `health` keeps every bound: first each list's count, in the order of the fields, then each text, in the same
    order, then whether every record has an `event_id`, then its encoded length.

    Raises `HealthError`: the first bound it breaks."""
    var counts = _count_bounds(health)
    var over = _first_over(counts)
    if over:
        ref bound = counts[over.value()]
        raise HealthError.too_many(bound.field, bound.size, bound.max)
    var texts = _text_bounds(health)
    over = _first_over(texts)
    if over:
        ref bound = texts[over.value()]
        raise HealthError.too_long(bound.field, bound.size, bound.max)
    for i in range(len(health.events)):
        if health.events[i].event_id.byte_length() == 0:
            raise HealthError.empty("events.event_id")
    var len = _encoded_len(health)
    if len > MAX_HEALTH_BYTES:
        raise HealthError.too_large(len)


def check_service(service: ServiceBeat) raises HealthError:
    """Whether the health facts of `service` keep their bounds: `health_reason`, `health_body`, then `restarts.last_result`. The
    rest of the entry is not looked at.

    Raises `HealthError.TOO_LONG`: the first text over its bound."""
    var texts = List[_Bound]()
    var reason = String()
    if service.health_reason:
        reason = service.health_reason.value().copy()
    var body = String()
    if service.health_body:
        body = service.health_body.value().copy()
    var last = String()
    if service.restarts:
        last = service.restarts.value().last_result.copy()
    texts.append(_Bound("health_reason", reason.byte_length(), MAX_HEALTH_REASON))
    texts.append(_Bound("health_body", body.byte_length(), MAX_HEALTH_BODY))
    texts.append(_Bound("restarts.last_result", last.byte_length(), MAX_LAST_RESULT))
    var over = _first_over(texts)
    if over:
        ref bound = texts[over.value()]
        raise HealthError.too_long(bound.field, bound.size, bound.max)
