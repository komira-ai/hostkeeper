# =============================================================================
# sel.mojo -- the BMC's system event log, decoded.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel.rs (IPMI 2.0 section 31): the answer of `Get SEL Info` (`SelInfo`), one 16-byte
# entry of `Get SEL Entry` (`SelRecord`), and the entry normalized into the parts of a hardware event record (`Decoded`,
# docs/design/host-health-alerts.md sections 2.1 and 3.1) by the tables of `sel_tables` and the sensor names of the SDR
# (`SensorNames`). Pure: bytes in, values out; `sel_source` asks the BMC.
#
# **Normalized.** A system event entry (record type 0x02) of a sensor type and offset the tables know takes that offset's part
# of the machine, code, severity and words; a threshold entry (event type 0x01) of a temperature is a `warning`
# (`thermal_critical` past a critical or non-recoverable threshold, `thermal_threshold` past a non-critical one), a fan past any
# threshold, of any level, is a `warning` (`fan_threshold`): never `critical`, since a board's factory lower limits do not fit
# a slow fan that spins down at idle, and a cooling failure that matters is told by temperature (a processor's thermal trip);
# any other sensor's threshold is `info`; a generic discrete state, an offset or a sensor type the tables do not know, and an
# OEM entry (record types 0xC0 to 0xFF), is `info`, kept, never dropped. A deassertion (the direction bit of byte 13) is
# `info`, the end of the condition its sensor and offset began (`Decoded.condition`).
#
# **Subject.** The SDR's name of the sensor, its underscores read as spaces (`DIMM_D1` is `DIMM D1`); with no name, the sensor
# type and number (`Memory #0x53`); `board` for an OEM entry.
#
# **Raw.** The entry as `ipmitool sel list` lays it out, the SDR's name after the sensor: `01a4 | 11/26/2026 | 03:00:12 |
# Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted`, its time in UTC; a time before the BMC's clock was set ("pre-init", at
# most 0x20000000) is `Pre-Init | <seconds since the BMC's start>`, and an unspecified time (0xFFFFFFFF) `Unspecified |
# Unspecified`.
#
# Deviations from the Rust:
#   * `SelTime` is a struct of a `kind` and a value, its `write_to` the `Debug` text (`At(1795662012)`, `PreInit(4660)`,
#     `Unspecified`); `columns` is public, which the tests call (the Rust tests reach it as a private function of the module).
#   * `split_next` gives a `NextRecord` (the next id and an owned copy of the record), not a tuple of a borrowed slice.
#   * `Decoded.counted` is an `Optional[String]`, not an `Option<&'static str>`.
#   * `hex_pad` and `dec_pad` (Rust's `{:02x}`, `{:010}`) are functions here; `hex_pad` is `sel_tables`'.
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareSeverity

from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.sdr import SensorNames, le_u32
from hostkeeper_daemon_health.sel_tables import (
    Kind,
    Level,
    hex_pad,
    generic,
    sensor_offset,
    sensor_type,
    threshold as threshold_row,
)
from hostkeeper_daemon_health.sel_tables import Offset

comptime SEL_RECORD_LEN: Int = 16
"""The length of one SEL entry."""

comptime PRE_INIT_MAX: UInt32 = 0x2000_0000
"""The largest SEL timestamp that counts from the BMC's start rather than 1970 (IPMI 2.0 section 37.1)."""

comptime FIRST_RECORD: UInt16 = 0x0000
"""The record id `Get SEL Entry` and `Get SDR` take for the first record."""

comptime LAST_RECORD: UInt16 = 0xFFFF
"""The "next record id" of the last record."""


def dec_pad(value: UInt64, width: Int) -> String:
    """`value` in decimal, at least `width` digits wide, filled with zeros: Rust's `{:0width$}`."""
    var text = String(value)
    while text.byte_length() < width:
        var padded = "0" + text
        text = padded^
    return text^


struct SelInfo(Copyable, Equatable, Movable, Writable):
    """What `Get SEL Info` answered (its completion code taken off)."""

    var entries: UInt16
    """How many entries the SEL holds."""
    var added: UInt32
    """The timestamp of the most recent addition."""
    var erased: UInt32
    """The timestamp of the most recent erase."""

    def __init__(out self, entries: UInt16, added: UInt32, erased: UInt32):
        self.entries = entries
        self.added = added
        self.erased = erased

    def __eq__(self, other: Self) -> Bool:
        return self.entries == other.entries and self.added == other.added and self.erased == other.erased

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text."""
        writer.write("SelInfo { entries: ", self.entries, ", added: ", self.added, ", erased: ", self.erased, " }")


def parse_info(data: List[UInt8]) -> Optional[SelInfo]:
    """The response data of `Get SEL Info` (version, entries, free space, the most recent addition and erase, the operations
    supported) read; none when shorter than its 14 bytes."""
    if len(data) < 14:
        return Optional[SelInfo]()
    var entries = UInt16(data[1]) | (UInt16(data[2]) << 8)
    return Optional[SelInfo](SelInfo(entries, le_u32(data, 5), le_u32(data, 9)))


struct NextRecord(Copyable, Equatable, Movable, Writable):
    """The response data of `Get SEL Entry` or `Get SDR` split: the next record id and the record."""

    var next: UInt16
    var record: List[UInt8]

    def __init__(out self, next: UInt16, var record: List[UInt8]):
        self.next = next
        self.record = record^

    def __eq__(self, other: Self) -> Bool:
        return self.next == other.next and self.record == other.record

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("NextRecord { next: ", self.next, ", record: ", len(self.record), " bytes }")


def split_next(data: List[UInt8]) -> Optional[NextRecord]:
    """The response data of `Get SEL Entry` or `Get SDR`: the next record id, then the record; none when shorter than the next
    id."""
    if len(data) < 2:
        return Optional[NextRecord]()
    var record = List[UInt8]()
    for i in range(2, len(data)):
        record.append(data[i])
    return Optional[NextRecord](NextRecord(UInt16(data[0]) | (UInt16(data[1]) << 8), record^))


struct SelTime(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """When a SEL entry says it happened."""

    comptime AT: Int = 0
    """Seconds since 1970, UTC."""
    comptime PRE_INIT: Int = 1
    """Seconds since the BMC started, before its clock was set."""
    comptime UNSPECIFIED: Int = 2
    """The BMC gives none."""

    var kind: Int
    var value: UInt32

    def __init__(out self, kind: Int, value: UInt32 = 0):
        self.kind = kind
        self.value = value

    @staticmethod
    def of(raw: UInt32) -> Self:
        """The time of the timestamp `raw`."""
        if raw == UInt32.max:
            return Self(Self.UNSPECIFIED)
        if raw <= PRE_INIT_MAX:
            return Self(Self.PRE_INIT, raw)
        return Self(Self.AT, raw)

    def unix(self) -> UInt64:
        """Unix seconds; 0 when not known."""
        if self.kind == Self.AT:
            return UInt64(self.value)
        return 0

    def columns(self) -> String:
        """The date and time columns of the raw line."""
        if self.kind == Self.AT:
            return utc(UInt64(self.value))
        if self.kind == Self.PRE_INIT:
            return "Pre-Init | " + dec_pad(UInt64(self.value), 10)
        return "Unspecified | Unspecified"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `At(1795662012)`, `PreInit(4660)` or `Unspecified`."""
        if self.kind == Self.AT:
            writer.write("At(", self.value, ")")
        elif self.kind == Self.PRE_INIT:
            writer.write("PreInit(", self.value, ")")
        else:
            writer.write("Unspecified")


def utc(t: UInt64) -> String:
    """`MM/DD/YYYY | HH:MM:SS` of the Unix second `t`, UTC."""
    var days = t // 86_400
    var secs = t % 86_400
    var z = days + 719_468
    var era = z // 146_097
    var doe = z % 146_097
    var yoe = (doe - doe // 1460 + doe // 36_524 - doe // 146_096) // 365
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var day = doy - (153 * mp + 2) // 5 + 1
    var month = mp + 3 if mp < 10 else mp - 9
    var year = yoe + era * 400 + (UInt64(1) if month <= 2 else UInt64(0))
    return (
        dec_pad(month, 2)
        + "/"
        + dec_pad(day, 2)
        + "/"
        + dec_pad(year, 4)
        + " | "
        + dec_pad(secs // 3600, 2)
        + ":"
        + dec_pad(secs // 60 % 60, 2)
        + ":"
        + dec_pad(secs % 60, 2)
    )


struct SelRecord(Copyable, Equatable, Movable, Writable):
    """One SEL entry."""

    var id: UInt16
    var record_type: UInt8
    """The record type: 0x02 a system event, 0xC0 to 0xDF OEM with a timestamp, 0xE0 to 0xFF OEM without one."""
    var time: SelTime
    var generator: UInt8
    """The generator id's first byte: the IPMB slave address or software id, as the SDR's sensor owner id names it."""
    var lun: UInt8
    """The generator's logical unit (bits 1:0 of the generator id's second byte)."""
    var sensor_type: UInt8
    var sensor_number: UInt8
    var deassertion: Bool
    """The direction bit: the condition ended."""
    var event_type: UInt8
    """The event/reading type (0x01 threshold, 0x02 to 0x0C generic, 0x6F sensor-specific)."""
    var data: List[UInt8]
    """Event data 1 to 3."""
    var bytes: List[UInt8]
    """The entry's own bytes."""

    def __init__(
        out self,
        id: UInt16,
        record_type: UInt8,
        time: SelTime,
        generator: UInt8,
        lun: UInt8,
        sensor_type: UInt8,
        sensor_number: UInt8,
        deassertion: Bool,
        event_type: UInt8,
        var data: List[UInt8],
        var bytes: List[UInt8],
    ):
        self.id = id
        self.record_type = record_type
        self.time = time
        self.generator = generator
        self.lun = lun
        self.sensor_type = sensor_type
        self.sensor_number = sensor_number
        self.deassertion = deassertion
        self.event_type = event_type
        self.data = data^
        self.bytes = bytes^

    @staticmethod
    def parse(bytes: List[UInt8]) -> Optional[SelRecord]:
        """The entry of `bytes`; none when they are not 16."""
        if len(bytes) != SEL_RECORD_LEN:
            return Optional[SelRecord]()
        var record_type = bytes[2]
        var time = SelTime(SelTime.UNSPECIFIED)
        if record_type < 0xE0:
            time = SelTime.of(le_u32(bytes, 3))
        var data = List[UInt8]()
        data.append(bytes[13])
        data.append(bytes[14])
        data.append(bytes[15])
        return Optional[SelRecord](
            SelRecord(
                UInt16(bytes[0]) | (UInt16(bytes[1]) << 8),
                record_type,
                time,
                bytes[7],
                bytes[8] & 0x03,
                bytes[10],
                bytes[11],
                (bytes[12] & 0x80) != 0,
                bytes[12] & 0x7F,
                data^,
                bytes.copy(),
            )
        )

    def is_oem(self) -> Bool:
        """Whether it is an OEM entry (record types 0xC0 to 0xFF), whose bytes past the timestamp are the manufacturer's."""
        return self.record_type >= 0xC0

    def offset(self) -> UInt8:
        """The offset of its event (the low nibble of event data 1)."""
        return self.data[0] & 0x0F

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.record_type == other.record_type
            and self.time == other.time
            and self.generator == other.generator
            and self.lun == other.lun
            and self.sensor_type == other.sensor_type
            and self.sensor_number == other.sensor_number
            and self.deassertion == other.deassertion
            and self.event_type == other.event_type
            and self.data == other.data
            and self.bytes == other.bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SelRecord { id: ", self.id, ", record_type: ", self.record_type, ", time: ", self.time, " }")


struct Decoded(Copyable, Movable):
    """A SEL entry normalized: the parts of its hardware event record that come from the entry."""

    var component: HardwareComponent
    var severity: HardwareSeverity
    var kind: Kind
    var deassertion: Bool
    """The condition ended (a deassertion)."""
    var code: String
    var subject: String
    var message: String
    var raw: String
    var condition: String
    """What a condition and its deassertion share: the generator, the sensor, the event type and the offset (`20.0:53:6f:4`);
    empty for an OEM entry, which is no condition."""
    var counted: Optional[String]
    """For a corrected error, the plural its hour's count is told in."""

    def __init__(
        out self,
        component: HardwareComponent,
        severity: HardwareSeverity,
        kind: Kind,
        deassertion: Bool,
        code: String,
        subject: String,
        message: String,
        raw: String,
        condition: String,
        var counted: Optional[String],
    ):
        self.component = component.copy()
        self.severity = severity.copy()
        self.kind = kind
        self.deassertion = deassertion
        self.code = code.copy()
        self.subject = subject.copy()
        self.message = message.copy()
        self.raw = raw.copy()
        self.condition = condition.copy()
        self.counted = counted^


struct _Meaning(Copyable, Movable):
    """What the tables say an offset is, before the entry's subject is known."""

    var text: String
    var phrase: String
    var code: String
    var severity: HardwareSeverity
    var kind: Kind

    def __init__(out self, text: String, phrase: String, code: String, severity: HardwareSeverity, kind: Kind):
        self.text = text.copy()
        self.phrase = phrase.copy()
        self.code = code.copy()
        self.severity = severity.copy()
        self.kind = kind

    @staticmethod
    def of(offset: Offset) -> Self:
        return Self(offset.text, offset.phrase, offset.code, offset.severity, offset.kind)

    @staticmethod
    def info(text: String, phrase: String, code: String, kind: Kind) -> Self:
        return Self(text, phrase, code, HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO), kind)


def _info() -> HardwareSeverity:
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)


def _warning() -> HardwareSeverity:
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING)


def decode(record: SelRecord, names: SensorNames) -> Decoded:
    """The entry `record` normalized, its sensor named by `names` (the module's doc)."""
    if record.is_oem():
        return _oem(record)
    var kind = sensor_type(record.sensor_type)
    var type_name = "Sensor type 0x" + hex_pad(UInt64(record.sensor_type), 2)
    if kind:
        type_name = kind.value().name.copy()
    var name = names.name(record.generator, record.lun, record.sensor_number)
    var number = "#0x" + hex_pad(UInt64(record.sensor_number), 2)
    var subject = type_name + " " + number
    if name:
        subject = trim(name.value().replace("_", " "))
    var meaning = _meaning(record, type_name)
    var named = String()
    if name:
        named = " " + name.value()
    var raw = (
        hex_pad(UInt64(record.id), 4)
        + " | "
        + record.time.columns()
        + " | "
        + type_name
        + " "
        + number
        + named
        + " | "
        + meaning.text
        + " | "
        + String("Deasserted" if record.deassertion else "Asserted")
    )
    var said = meaning.phrase + " on " + subject
    var severity = meaning.severity.copy()
    var message = said.copy()
    if record.deassertion:
        severity = _info()
        message = "Ended: " + said
    var component = HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_BOARD)
    if kind:
        component = kind.value().component.copy()
    var counted = Optional[String]()
    if meaning.kind == Kind.CORRECTED:
        counted = Optional[String](String("corrected errors"))
        var known = sensor_offset(record.sensor_type, record.offset())
        if known:
            counted = Optional[String](known.value().phrase.copy())
    return Decoded(
        component,
        severity,
        meaning.kind,
        record.deassertion,
        meaning.code,
        subject,
        message,
        raw,
        hex_pad(UInt64(record.generator), 2)
        + "."
        + String(Int(record.lun))
        + ":"
        + hex_pad(UInt64(record.sensor_number), 2)
        + ":"
        + hex_pad(UInt64(record.event_type), 2)
        + ":"
        + hex_pad(UInt64(record.offset()), 1),
        counted^,
    )


def _meaning(record: SelRecord, type_name: String) -> _Meaning:
    """What the tables say the event of `record`, of the sensor type named `type_name`, is."""
    var offset = record.offset()
    var offset_hex = hex_pad(UInt64(offset), 2)
    var et = record.event_type
    var et_hex = hex_pad(UInt64(et), 2)
    if et == 0x01:
        return _threshold(record.sensor_type, offset, type_name)
    if et == 0x6F:
        var known = sensor_offset(record.sensor_type, offset)
        if known:
            return _Meaning.of(known.value())
        return _Meaning.info(
            "Sensor-specific offset 0x" + offset_hex,
            type_name + " event (offset 0x" + offset_hex + ")",
            "bmc_event",
            Kind.EVENT,
        )
    if et >= 0x02 and et <= 0x0C:
        var text = "Generic event 0x" + et_hex + " offset 0x" + offset_hex
        var state = generic(et, offset)
        if state:
            text = state.value().copy()
        return _Meaning.info(text, type_name + ": " + text, "bmc_event", Kind.EVENT)
    return _Meaning.info(
        "Event type 0x" + et_hex + " offset 0x" + offset_hex,
        type_name + " event (type 0x" + et_hex + ", offset 0x" + offset_hex + ")",
        "bmc_event",
        Kind.EVENT,
    )


def _threshold(sensor_type: UInt8, offset: UInt8, type_name: String) -> _Meaning:
    """A threshold event of a sensor of `sensor_type` at `offset`."""
    var found = threshold_row(Int(offset))
    if not found:
        var offset_hex = hex_pad(UInt64(offset), 2)
        return _Meaning.info(
            "Threshold offset 0x" + offset_hex,
            type_name + " threshold event (offset 0x" + offset_hex + ")",
            "bmc_threshold",
            Kind.CONDITION,
        )
    var th = found.value().copy()
    var level = String("non-critical")
    if th.level == Level.CRITICAL:
        level = "critical"
    elif th.level == Level.NON_RECOVERABLE:
        level = "non-recoverable"
    var side = String("lower" if th.lower else "upper")
    var phrase = String()
    if th.outward:
        var way = String("below" if th.lower else "above")
        phrase = type_name + " " + way + " its " + side + " " + level + " threshold"
    else:
        phrase = type_name + " crossed its " + side + " " + level + " threshold back"
        return _Meaning.info(th.text, phrase, "bmc_threshold", Kind.EVENT)
    var serious = th.level != Level.NON_CRITICAL
    var code = String("bmc_threshold")
    var severity = _info()
    if sensor_type == 0x01:
        code = "thermal_critical" if serious else "thermal_threshold"
        severity = _warning()
    elif sensor_type == 0x04:
        code = "fan_threshold"
        severity = _warning()
    return _Meaning(th.text, phrase, code, severity, Kind.CONDITION)


def _oem(record: SelRecord) -> Decoded:
    """An OEM entry: `info`, of the board, its bytes past the record type in hex."""
    var hex = String()
    var first = 3 if record.record_type >= 0xE0 else 7
    for i in range(first, len(record.bytes)):
        hex += hex_pad(UInt64(record.bytes[i]), 2)
    var time = String()
    if record.record_type < 0xE0:
        time = record.time.columns() + " | "
    return Decoded(
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_BOARD),
        _info(),
        Kind.EVENT,
        False,
        "bmc_oem",
        "board",
        "OEM record of type 0x" + hex_pad(UInt64(record.record_type), 2) + " in the BMC's log",
        hex_pad(UInt64(record.id), 4) + " | " + time + "OEM record 0x" + hex_pad(UInt64(record.record_type), 2) + " | " + hex,
        "",
        Optional[String](),
    )
