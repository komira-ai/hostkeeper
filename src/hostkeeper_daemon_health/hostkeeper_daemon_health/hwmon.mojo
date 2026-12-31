# =============================================================================
# hwmon.mojo -- the hwmon temperatures of a Linux host against their driver's own critical threshold.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/hwmon.rs (docs/design/host-health-alerts.md sections 3.1 and 4.5): the source `hwmon`,
# read every `HWMON_EVERY_SECS` from `HWMON_DIR` under the host's root. It only reads files.
#
# **The sensors** are the `temp<n>_input` (`n` from 1 to `MAX_SENSOR_INDEX`) of the chips whose `name` is one of `drivers()`
# (`coretemp`, `k10temp`, `nvme`), that have a `temp<n>_crit` of 1 to 200 degrees Celsius; a sensor whose `crit` is missing or
# outside that range has no threshold to be judged by and is passed over, and one whose `crit` cannot be read or does not parse
# could not be read. At most `MAX_CHIPS` chips are looked at, in the order of their directories' names. Each file is read to at
# most `MAX_FILE_BYTES` bytes; a value is millidegrees Celsius, and an input outside -40 to 200 degrees, or one that does not
# parse, is a sensor that could not be read.
#
# A sensor's `subject` is `<chip>/<label>`: the chip its driver's name, or, when two chips of a host share one (two NVMe disks),
# the name of its `device` (`nvme0`), else its directory's; the label its `temp<n>_label`, else `temp<n>`. It is cut to 32 bytes.
#
# **What is judged**: a sensor at or over its `crit` gives an `asserted` record `thermal_critical`, a warning (component
# `thermal`), as the BMC's own serious temperature event is (`sel`): it raises an alert and is shown, but is no critical fault, so
# it never cordons the host for repair. It ends, with a `deasserted` record about the assertion, a warning too, once the sensor
# reads at or under its `crit_hyst` when the driver gives one under `crit`, else 5 degrees under `crit`, or once it is no longer
# listed by a read that listed every chip (one that lists no sensor at all, `HWMON_DIR` absent included, ends every assertion it
# holds). The mark (`HwmonMark`, JSON) keeps the sensors over their threshold with their assertions' ids, so a sensor that stays
# hot makes one record. A record's `event_id` is `hwmon:<subject>:hot:<second>` or `hwmon:<subject>:cool:<second>`; its `raw` the
# files' values.
#
# **The source's state**: `unsupported` when `HWMON_DIR` is absent or lists no sensor to judge (the mark kept as it was unless
# that read ended an assertion); `unreadable` when it cannot be listed, when more than `MAX_CHIPS` chips are listed, or when a
# sensor to judge could not be read (the reason names the first); else `ok`.
#
# Deviations from the Rust:
#   * The constants that are lists (`DRIVERS`) are functions.
#   * A file is opened with komira's `libc` (a link followed, as `File::open`) and read with `hostkeeper_steps._sys.read_some`
#     to `MAX_FILE_BYTES` bytes; one that is not UTF-8 is an error `stream did not contain valid UTF-8`, as `read_to_string` of the
#     Rust, including a file cut in the middle of a character.
#   * An entry of `HWMON_DIR` whose name is not UTF-8 fails the listing (komira's `list_dir` refuses it); the Rust skips it. sysfs
#     names its chips in ASCII.
#   * The mark is written and read with komira's `json` in the order serde writes it (`hot` by subject); a mark of any other shape
#     is empty, as in the Rust. A member named twice reads its last value, as serde does for a map, and a mark written as a JSON
#     array (serde reads a struct from one) is empty.
#   * Whole degrees are `milli / 1000` truncated toward zero, as Rust's integer division.
#   * `Path::exists` is `real_path` finding the path (a link is followed).
#   * The `HealthKeeper` and the `poll` of the Rust test `the_keeper_holds_the_assertion_and_reports_the_state` are the heartbeat
#     loop's and come with step H18.
# =============================================================================

from json import parse_json_value, write_json_string
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.owned_fd import OwnedFd

from hostkeeper_config.debug_text import debug_str

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)

from hostkeeper_steps._sys import IoError, join, list_names, read_some, readlink, real_path
from hostkeeper_steps._text import is_utf8, trim

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_RAW, MAX_SUBJECT, cut

comptime SOURCE = "hwmon"
"""The source's token."""

comptime HWMON_DIR = "sys/class/hwmon"
"""The hwmon chips, under the host's root."""

comptime HWMON_EVERY_SECS: UInt64 = 60
"""The seconds between two reads."""

comptime MAX_CHIPS: Int = 64
"""The most chips one read looks at."""

comptime MAX_SENSOR_INDEX: Int = 64
"""The highest `n` of a `temp<n>_input` looked at."""

comptime MAX_FILE_BYTES: Int = 64
"""The most bytes read of one file."""

comptime MIN_MILLI: Int = -40_000
"""The lowest input taken as a reading, millidegrees Celsius."""

comptime MAX_MILLI: Int = 200_000
"""The highest input, and the highest `crit`, taken as a reading, millidegrees Celsius."""

comptime CLEAR_MARGIN_MILLI: Int = 5_000
"""How far under `crit` a sensor must read to end its assertion when its driver gives no `crit_hyst`, millidegrees Celsius."""

comptime CODE_THERMAL = "thermal_critical"
"""The code of a sensor's records."""

comptime NO_SENSOR = "no coretemp, k10temp or nvme sensor with a critical threshold"
"""The reason of a host with no sensor to judge."""


def drivers() -> List[String]:
    """The drivers whose temperatures are judged."""
    var out = List[String]()
    out.append("coretemp")
    out.append("k10temp")
    out.append("nvme")
    return out^


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by bytes (the order of a `BTreeMap` of strings)."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _contains(list: List[String], text: String) -> Bool:
    """Whether `text` is one of `list`."""
    for i in range(len(list)):
        if list[i] == text:
            return True
    return False


def _exists(path: String) -> Bool:
    """Whether something is at `path`, a link followed: `Path::exists`."""
    try:
        _ = real_path(path)
        return True
    except:
        return False


# ---------------------------------------------------------------------------------------------------------------------
# The mark.
# ---------------------------------------------------------------------------------------------------------------------


struct HotSensor(Copyable, Movable):
    """A sensor over its threshold, with the `event_id` of its assertion."""

    var subject: String
    """The sensor's subject."""
    var assertion: String
    """The `event_id` of its assertion."""

    def __init__(out self, subject: String, assertion: String):
        self.subject = subject.copy()
        self.assertion = assertion.copy()


struct HwmonMark(Copyable, Movable):
    """What the source keeps between reads: the sensors over their threshold, by subject (in the order of their subjects, as the
    Rust `BTreeMap` is), with the `event_id` of each one's assertion."""

    var hot: List[HotSensor]
    """The sensors over their threshold."""

    def __init__(out self):
        self.hot = List[HotSensor]()

    def find(self, subject: String) -> Int:
        """The place of `subject` in `hot`, -1 when it is not there."""
        for i in range(len(self.hot)):
            if self.hot[i].subject == subject:
                return i
        return -1

    def get(self, subject: String) -> Optional[String]:
        """The `event_id` of the assertion of `subject`, when it has one."""
        var at = self.find(subject)
        if at < 0:
            return Optional[String]()
        return Optional[String](self.hot[at].assertion.copy())

    def insert(mut self, subject: String, assertion: String):
        """Keeps `assertion` for `subject`, in place of what was there."""
        var at = self.find(subject)
        if at >= 0:
            self.hot[at].assertion = assertion.copy()
            return
        var place = len(self.hot)
        for i in range(len(self.hot)):
            if _less(subject, self.hot[i].subject):
                place = i
                break
        self.hot.insert(place, HotSensor(subject, assertion))

    def remove(mut self, subject: String):
        """Forgets `subject`."""
        var at = self.find(subject)
        if at >= 0:
            _ = self.hot.pop(at)

    def to_json(self) -> String:
        """The mark as the text the source keeps it as: `{"hot":{"<subject>":"<event_id>"}}`."""
        var buf = List[UInt8]()
        buf.extend(String('{"hot":{').as_bytes())
        for i in range(len(self.hot)):
            if i > 0:
                buf.append(UInt8(ord(",")))
            write_json_string(buf, self.hot[i].subject)
            buf.append(UInt8(ord(":")))
            write_json_string(buf, self.hot[i].assertion)
        buf.extend(String("}}").as_bytes())
        return String(unsafe_from_utf8=Span(buf))

    @staticmethod
    def parse(text: String) raises -> Self:
        """The mark `text` holds; raises when it is not a mark."""
        var doc = parse_json_value(text)
        if not doc.is_object():
            raise Error("a mark is an object")
        var out = Self()
        var seen = 0
        for i in range(doc.num_members()):
            if doc.key_at(i) == "hot":
                seen += 1
        if seen > 1:
            raise Error("duplicate field hot")
        if doc.has("hot"):
            var hot = doc.get("hot")
            if not hot.is_object():
                raise Error("hot is an object")
            for i in range(hot.num_members()):
                out.insert(hot.key_at(i), hot.value_at(i).as_string())
        return out^

    @staticmethod
    def from_text(text: Optional[String]) -> Self:
        """The mark `text` holds; the empty mark when there is none or it is not a mark."""
        if text:
            try:
                return Self.parse(text.value())
            except:
                pass
        return Self()


# ---------------------------------------------------------------------------------------------------------------------
# The files.
# ---------------------------------------------------------------------------------------------------------------------


struct Why(Copyable, Movable, Writable):
    """Why a value could not be read: the error type of the readers of a sensor's files."""

    var text: String
    """The reason, in plain words."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _open_read(path: String) raises IoError -> OwnedFd:
    """Opens `path` for reading, a link followed."""
    try:
        return openat(at_cwd(), path, OpenFlags.READ_ONLY)
    except e:
        raise IoError.os(Int(e.code))


def _read_small(path: String) raises IoError -> String:
    """`path` read to `MAX_FILE_BYTES` bytes, trimmed."""
    var fd = _open_read(path)
    var bytes = List[UInt8]()
    var chunk = List[UInt8]()
    while len(bytes) < MAX_FILE_BYTES:
        var n = read_some(fd, chunk, MAX_FILE_BYTES - len(bytes))
        if n == 0:
            break
        bytes.extend(Span(chunk))
    if not is_utf8(Span(bytes)):
        raise IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    return trim(String(unsafe_from_utf8=Span(bytes)))


def _parse_i64(text: String) -> Optional[Int]:
    """The number `text` is, as `str::parse::<i64>`: an optional sign and decimal digits (leading zeros allowed), in the range of
    an `i64`."""
    var bytes = text.as_bytes()
    var start = 0
    var negative = False
    if len(bytes) > 0 and (bytes[0] == UInt8(ord("-")) or bytes[0] == UInt8(ord("+"))):
        negative = bytes[0] == UInt8(ord("-"))
        start = 1
    if start == len(bytes):
        return Optional[Int]()
    var limit = UInt64(9223372036854775807)
    if negative:
        limit = UInt64(9223372036854775808)
    var magnitude = UInt64(0)
    for i in range(start, len(bytes)):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return Optional[Int]()
        var digit = UInt64(b - UInt8(ord("0")))
        if magnitude > (limit - digit) // 10:
            return Optional[Int]()
        magnitude = magnitude * 10 + digit
    if negative:
        if magnitude == 9223372036854775808:
            return Optional[Int](-9223372036854775807 - 1)
        return Optional[Int](-Int(magnitude))
    return Optional[Int](Int(magnitude))


def _read_value(path: String) raises Why -> Int:
    """The number in `path`."""
    var text = String()
    try:
        text = _read_small(path)
    except e:
        raise Why(String(e))
    var parsed = _parse_i64(text)
    if not parsed:
        raise Why(debug_str(text) + " is not a number")
    return parsed.value()


def _read_milli(path: String, min: Int, max: Int) raises Why -> Int:
    """A millidegree value of `path`, within `min` to `max`."""
    var value = _read_value(path)
    if value < min or value > max:
        raise Why(String(value) + " is outside " + String(min) + " to " + String(max))
    return value


def _degrees(milli: Int) -> Int:
    """The whole degrees of `milli` millidegrees, truncated toward zero."""
    if milli < 0:
        return -((-milli) // 1000)
    return milli // 1000


# ---------------------------------------------------------------------------------------------------------------------
# The listing.
# ---------------------------------------------------------------------------------------------------------------------


struct Sensor(Copyable, Movable):
    """One sensor as read."""

    var subject: String
    """`<chip>/<label>`, cut to its bound."""
    var input: Int
    """Its reading, millidegrees Celsius."""
    var crit: Int
    """Its driver's critical threshold, millidegrees Celsius."""
    var clear_at: Int
    """The reading at or under which its assertion ends, millidegrees Celsius."""
    var raw: String
    """The files' values, as one line."""

    def __init__(out self, subject: String, input: Int, crit: Int, clear_at: Int, raw: String):
        self.subject = subject.copy()
        self.input = input
        self.crit = crit
        self.clear_at = clear_at
        self.raw = raw.copy()


struct Listing(Copyable, Movable):
    """What one listing of the chips found."""

    var sensors: List[Sensor]
    """The sensors read."""
    var listed: List[String]
    """The subjects of every sensor to judge, read or not."""
    var problem: Optional[String]
    """Why the first sensor that could not be read was not, `<subject>: <why>`."""
    var too_many: Optional[Int]
    """More chips than `MAX_CHIPS` were listed: how many."""

    def __init__(out self):
        self.sensors = List[Sensor]()
        self.listed = List[String]()
        self.problem = Optional[String]()
        self.too_many = Optional[Int]()


struct _Chip(Copyable, Movable):
    """One chip of a driver of `drivers()`."""

    var dir: String
    """Its directory."""
    var dir_name: String
    """The name of its directory."""
    var driver: String
    """Its driver's name."""
    var device: String
    """Its `device`'s name, else its directory's."""

    def __init__(out self, dir: String, dir_name: String, driver: String, device: String):
        self.dir = dir.copy()
        self.dir_name = dir_name.copy()
        self.driver = driver.copy()
        self.device = device.copy()


def _last_component(path: String) -> Optional[String]:
    """The name of the last component of `path`, none when it ends in `..` or has none (`Path::file_name`)."""
    var parts = path.split("/")
    var last = String()
    for i in range(len(parts)):
        var part = String(parts[i])
        if part.byte_length() > 0 and part != ".":
            last = part^
    if last.byte_length() == 0 or last == "..":
        return Optional[String]()
    return Optional[String](last^)


def list(root: String) raises IoError -> Listing:
    """Lists the chips and reads their sensors, under `root` (the module's doc); raises when `HWMON_DIR` cannot be listed, with
    kind `NOT_FOUND` when it is absent."""
    var base = join(root, HWMON_DIR)
    var names = list_names(base)
    var listing = Listing()
    if len(names) > MAX_CHIPS:
        listing.too_many = Optional[Int](len(names))
    var chips = List[_Chip]()
    for i in range(min(len(names), MAX_CHIPS)):
        var dir = join(base, names[i])
        var driver = String()
        var named = True
        try:
            driver = _read_small(join(dir, "name"))
        except:
            named = False
        if not named or not _contains(drivers(), driver):
            continue
        var device = names[i].copy()
        try:
            var target = _last_component(readlink(join(dir, "device")))
            if target:
                device = target.value().copy()
        except:
            pass
        chips.append(_Chip(dir, names[i], driver, device))
    for i in range(len(chips)):
        var same = 0
        for j in range(len(chips)):
            if chips[j].driver == chips[i].driver:
                same += 1
        var name = chips[i].driver.copy()
        if same > 1:
            name = chips[i].device.copy()
        for n in range(1, MAX_SENSOR_INDEX + 1):
            _read_sensor(chips[i], name, n, listing)
    return listing^


def _read_sensor(chip: _Chip, name: String, n: Int, mut listing: Listing):
    """Reads `temp<n>` of `chip`, named `name`, into `listing` when it is a sensor to judge."""
    var prefix = join(chip.dir, "temp" + String(n) + "_")
    var input_path = prefix + "input"
    var crit_path = prefix + "crit"
    if not _exists(input_path) or not _exists(crit_path):
        return
    var crit = 0
    var crit_why = Optional[String]()
    try:
        crit = _read_value(crit_path)
    except w:
        crit_why = Optional[String](w.text.copy())
    if not crit_why and (crit < 1 or crit > MAX_MILLI):
        return
    var label = String()
    try:
        label = _read_small(prefix + "label")
    except:
        pass
    if label.byte_length() == 0:
        label = "temp" + String(n)
    var subject = cut(name + "/" + label, MAX_SUBJECT)
    if not _contains(listing.listed, subject):
        listing.listed.append(subject.copy())
    var input = 0
    var why = Optional[String]()
    if crit_why:
        why = Optional[String]("temp" + String(n) + "_crit: " + crit_why.value())
    else:
        try:
            input = _read_milli(input_path, MIN_MILLI, MAX_MILLI)
        except w:
            why = Optional[String](w.text.copy())
    if why:
        if not listing.problem:
            listing.problem = Optional[String](subject + ": " + why.value())
        return
    var clear_at = crit - CLEAR_MARGIN_MILLI
    try:
        clear_at = _read_milli(prefix + "crit_hyst", MIN_MILLI, crit - 1)
    except:
        pass
    var raw = (
        chip.dir_name
        + " "
        + chip.driver
        + ": temp"
        + String(n)
        + "_input="
        + String(input)
        + " temp"
        + String(n)
        + "_crit="
        + String(crit)
        + " clear_at="
        + String(clear_at)
    )
    listing.sensors.append(Sensor(subject, input, crit, clear_at, cut(raw, MAX_RAW)))


# ---------------------------------------------------------------------------------------------------------------------
# The records.
# ---------------------------------------------------------------------------------------------------------------------


def _record(
    event_id: String, subject: String, now: UInt64, state: HardwareEventState, message: String, raw: String, about: String
) -> HardwareEvent:
    """A record of `subject`, at `now`, a warning, of the code `CODE_THERMAL`."""
    return HardwareEvent(
        event_id.copy(),
        now,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_THERMAL),
        subject.copy(),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
        state,
        String(SOURCE),
        String(CODE_THERMAL),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


def judge(listing: Listing, mut mark: HwmonMark, now: UInt64) -> List[HardwareEvent]:
    """Judges `listing` against `mark` at `now`: the records, with `mark` changed to match."""
    var events = List[HardwareEvent]()
    var asserted = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)
    var deasserted = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED)
    for i in range(len(listing.sensors)):
        var subject = listing.sensors[i].subject.copy()
        var t = _degrees(listing.sensors[i].input)
        var c = _degrees(listing.sensors[i].crit)
        var held = mark.get(subject)
        if not held and listing.sensors[i].input >= listing.sensors[i].crit:
            var id = String(SOURCE) + ":" + subject + ":hot:" + String(now)
            mark.insert(subject, id)
            events.append(
                _record(
                    id,
                    subject,
                    now,
                    asserted,
                    "Sensor " + subject + " at " + String(t) + " C, at or over its critical " + String(c) + " C",
                    listing.sensors[i].raw,
                    String(),
                )
            )
        elif held and listing.sensors[i].input <= listing.sensors[i].clear_at:
            mark.remove(subject)
            events.append(
                _record(
                    String(SOURCE) + ":" + subject + ":cool:" + String(now),
                    subject,
                    now,
                    deasserted,
                    "Sensor " + subject + " back to " + String(t) + " C, under its critical " + String(c) + " C",
                    listing.sensors[i].raw,
                    held.value(),
                )
            )
    if not listing.too_many:
        var gone = List[HotSensor]()
        for i in range(len(mark.hot)):
            if not _contains(listing.listed, mark.hot[i].subject):
                gone.append(mark.hot[i].copy())
        for i in range(len(gone)):
            mark.remove(gone[i].subject)
            events.append(
                _record(
                    String(SOURCE) + ":" + gone[i].subject + ":cool:" + String(now),
                    gone[i].subject,
                    now,
                    deasserted,
                    "Sensor " + gone[i].subject + " is no longer listed",
                    String(),
                    gone[i].assertion,
                )
            )
    return events^


# ---------------------------------------------------------------------------------------------------------------------
# The source.
# ---------------------------------------------------------------------------------------------------------------------


struct HwmonSource(HardwareSource, Movable):
    """The hwmon temperatures under a host's root."""

    var root: String
    """The host's root."""

    def __init__(out self, root: String):
        """The source of the chips under `root`."""
        self.root = root.copy()

    def name(self) -> String:
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        return HWMON_EVERY_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        var listing = Listing()
        var absent = Optional[String]()
        try:
            listing = list(self.root)
        except e:
            if e.kind != IoError.NOT_FOUND:
                return SourceRead.unreadable(String(HWMON_DIR) + " is not listed: " + String(e))
            absent = Optional[String](String(HWMON_DIR) + " is absent")
        var kept = HwmonMark.from_text(mark)
        var events = judge(listing, kept, now_unix)
        var none = len(listing.listed) == 0 and not listing.too_many
        var unsupported = String(NO_SENSOR)
        if absent:
            unsupported = absent.value().copy()
        if none and len(events) == 0:
            return SourceRead.unsupported(unsupported^)
        var text = kept.to_json()
        var status = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
        var reason = String()
        if listing.too_many:
            status = SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE)
            reason = String(listing.too_many.value()) + " chips listed, the first " + String(MAX_CHIPS) + " read"
        elif listing.problem:
            status = SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE)
            reason = listing.problem.value().copy()
        elif none:
            status = SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED)
            reason = unsupported^
        return SourceRead(status, reason^, Optional[String](text^), events^)
