# =============================================================================
# smart.mojo -- SMART, each physical disk's own health record, read through smartmontools' `smartctl`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/smart.rs (docs/design/host-health-alerts.md sections 3.1, 4.2 and 4.5): the source
# `smart` of a Linux host, read every `SMART_EVERY_SECS`.
#
# **The disks** are the entries of `SYS_BLOCK` under the host's root that are physical: a name of `[a-z0-9]`, 1 to 32 bytes (so
# never one that starts with `-`), not a virtual device (a name starting with one of `virtual_prefixes()`: `loop`, `ram`,
# `zram`, `dm-`, `md`, `nbd`, `sr`, `fd`), with a `device` entry, and not removable (its `removable` is not `1`). At most
# `MAX_SMART_DISKS` are read, in the order of their names.
#
# **The program** is `SMARTCTL` with the fixed arguments `smartctl_arguments()` and the disk's `/dev/<name>` (`smartctl_args`):
# compact JSON, the identity, the health and the attributes, and `--nocheck=standby`, so a disk asleep is not spun up. It
# writes nothing to the disk: no self-test, no option that sets anything. It is killed at `SMARTCTL_DEADLINE_MS`, its output
# kept to `MAX_STDOUT` bytes (the cap of the runner it is given; output the runner says it cut is unreadable). Its exit status is read bit by bit, as `smartctl(8)`
# documents: bit 0 (the command line did not parse) makes the disk unreadable; bit 1 (the device did not open) is a disk asleep
# when smartctl says the device is in STANDBY or SLEEP mode (read next time), a disk with no SMART when it says so
# (`unsupported`), and unreadable otherwise; bit 2 (a SMART command failed) is unreadable when no health verdict came and
# smartctl does not say the disk has no SMART (then `unsupported`); bit 3 (the disk says it is failing) is failing whatever the
# JSON says.
#
# **What is judged**, per disk, keyed by the 8-byte SHA-256 digest of its serial (when it reports none, the key of the disk
# last read under its name, else `name-<disk>`):
#
#   * failing: the SMART health check failed (`smart_status.passed` false, or bit 3), an NVMe `critical_warning` is not 0, or an
#     NVMe disk's available spare is under its threshold. A disk that becomes failing gives an `asserted` record `disk_failing`,
#     critical; one that passes again, or is gone (judged once every disk is read: not read, and its name no longer listed or
#     read with another serial; a disk asleep or unreadable under its own name is kept), a `deasserted` record about the
#     assertion, critical too.
#   * media errors: an NVMe disk's `media_errors`, an ATA disk's reallocated (attribute 5) plus pending (197) sectors, a SCSI
#     disk's grown defects. A count larger than the last read gives an `event` record `disk_media_errors`, a warning; a disk's
#     first read with a count above 0 gives one as `info`, so old damage is kept in the log and raises nothing.
#
# The mark (`SmartMark`, JSON, in `smart_mark`) keeps each disk's name, its assertion's `event_id` and its last count, so a record is made once
# per change and a restart of the daemon makes none again. A record's `event_id` is `smart:<key>:failing:<second>`,
# `smart:<key>:passing:<second>` or `smart:<key>:media:<count>`; its `subject` the disk's name; its `raw` the facts it was judged
# on, as one line.
#
# **The source's state**: `unsupported` when `SMARTCTL` is not installed or no physical disk is listed (a listing that is empty
# still ends the assertions of the disks gone from it); `unreadable` when `SYS_BLOCK` cannot be listed, when more than
# `MAX_SMART_DISKS` disks are listed, or when any disk could not be read; else `unsupported` when any disk reports no SMART;
# else `ok`. The reason names the first disk at fault. The disks that were read are judged whatever the state.
#
# Deviations from the Rust:
#   * `smartctl` runs through `hostkeeper_observe`'s `CommandRunner`, whose argv carries the program: the argv of a run is
#     `[smartctl] + smartctl_args(disk)`. The Rust `OUTPUT_MAX` (64 KiB) is `MAX_STDOUT`, the cap the real runner is built with
#     (`ProcessRunner(MAX_STDOUT)`); the runner keeps the cap's worth of a longer output, which is read as at the cap. The real
#     runner passes the daemon's environment less the service manager's variables, not an empty one. The runner's errors read
#     `there is no program to run` (no answer left; the Rust fake read `the fake has no answer`), shown as
#     `smartctl cannot run: there is no program to run`; for a program that cannot start `<why>` is the runner's own cause, as the
#     reason of an unstartable program is in the Rust. Output the runner reports as cut (`truncated`) is read as past the cap
#     whatever its length (the Rust runner never returns more than the cap, so this is the same rule).
#   * The constants that are lists (`SMARTCTL_ARGS`, `VIRTUAL_PREFIXES`) are functions, and a `Duration` is milliseconds.
#   * An entry of `SYS_BLOCK` whose name is not UTF-8 fails the listing (komira's `list_dir` refuses it); the Rust skips it. sysfs
#     names its disks in ASCII.
#   * The mark is `smart_mark`'s, written and read with komira's `json` in the order serde writes it; see its deviations.
#   * `Path::exists` is `real_path` finding the path (a link is followed).
#   * `SmartSource` is generic over its `CommandRunner`, not a `Box<dyn Launchctl>`.
#   * The `HealthKeeper` and the `poll` of the Rust test `the_keeper_holds_the_records_and_reports_the_state` are the heartbeat
#     loop's and come with step H18.
# =============================================================================

from crypto import sha256
from json import JsonValue, parse_json_bytes

from hostkeeper_config._text import same_optional
from hostkeeper_config.debug_text import debug_str

from hostkeeper_observe.command import MAX_STDOUT
from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandRunner

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)

from hostkeeper_steps._sys import IoError, join, list_names, read_text, real_path
from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_DISK_NAME, MAX_RAW, cut
from hostkeeper_daemon_health.smart_mark import SmartMark, write_opt_str, write_opt_u64

comptime SOURCE = "smart"
"""The source's token."""

comptime SMARTCTL = "/usr/sbin/smartctl"
"""The program, as smartmontools installs it on Debian, Ubuntu, RHEL and Alpine."""

comptime SMART_EVERY_SECS: UInt64 = 60 * 60
"""The seconds between two reads: an hour."""

comptime SMARTCTL_DEADLINE_MS: UInt64 = 60 * 1000
"""How long one disk's `smartctl` may take before it is killed, in milliseconds."""

comptime SYS_BLOCK = "sys/block"
"""The block devices, under the host's root."""

comptime MAX_SMART_DISKS: Int = 64
"""The most disks one read reads."""

comptime CODE_FAILING = "disk_failing"
"""The code of a failing disk's records."""

comptime CODE_MEDIA = "disk_media_errors"
"""The code of a disk's grown media errors."""

comptime NO_DISK = "no physical disk is listed"
"""The reason of a host with no physical disk listed."""

comptime OUTPUT_MAX: Int = MAX_STDOUT
"""The output a read of one disk may have: a longer one is unreadable (the Rust `OUTPUT_MAX`)."""

comptime _BIT_PARSE: Int = 1
comptime _BIT_OPEN: Int = 1 << 1
comptime _BIT_COMMAND: Int = 1 << 2
comptime _BIT_FAILING: Int = 1 << 3
"""`smartctl`'s exit status bits (`smartctl(8)`, "RETURN VALUES")."""

comptime _ATA_REALLOCATED: UInt64 = 5
comptime _ATA_PENDING: UInt64 = 197
"""The ATA attributes counted as media errors: reallocated and pending sectors."""

comptime _U64_MAX: UInt64 = 18446744073709551615


def smartctl_arguments() -> List[String]:
    """The arguments before the disk: compact JSON; leave a disk in standby asleep; the identity (serial), the health verdict
    and the attributes (an NVMe disk's health log)."""
    var out = List[String]()
    out.append("--json=c")
    out.append("--nocheck=standby")
    out.append("--info")
    out.append("--health")
    out.append("--attributes")
    return out^


def virtual_prefixes() -> List[String]:
    """The starts of the names of block devices that are not physical disks."""
    var out = List[String]()
    out.append("loop")
    out.append("ram")
    out.append("zram")
    out.append("dm-")
    out.append("md")
    out.append("nbd")
    out.append("sr")
    out.append("fd")
    return out^


def smartctl_args(disk: String) -> List[String]:
    """The full argument list of one disk's read: `smartctl_arguments()` and `/dev/<disk>`."""
    var out = smartctl_arguments()
    out.append("/dev/" + disk)
    return out^


def serial_digest(serial: String) -> UInt64:
    """The first 8 bytes of the SHA-256 of `serial`, as a big-endian integer (the digest of `BaselineDisk.serial_digest`)."""
    var digest = sha256(serial.as_bytes())
    var value = UInt64(0)
    for i in range(8):
        value = (value << 8) | UInt64(digest[i])
    return value


def hex_padded(value: UInt64, width: Int) -> String:
    """`value` in lower-case hexadecimal, padded with zeros to `width` digits (`{:0width$x}`): how a disk's key and a critical
    warning are written."""
    var digits = String("0123456789abcdef")
    var out = String()
    var rest = value
    var count = 0
    while rest > 0 or count < width:
        var d = Int(rest & 15)
        var prefixed = String(digits[byte=d : d + 1]) + out
        out = prefixed^
        rest = rest >> 4
        count += 1
    return out^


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
# What smartctl said.
# ---------------------------------------------------------------------------------------------------------------------


struct DiskFacts(Copyable, Equatable, Movable, Writable):
    """What `smartctl` said of one disk, as judged."""

    var serial: String
    """Its serial; empty when it reports none."""
    var failing: Optional[String]
    """Why it is failing, a message's start; none when it is not."""
    var media: Optional[UInt64]
    """Its media error count; none when it reports none."""
    var raw: String
    """The facts as one line, the records' `raw`."""

    def __init__(out self, serial: String, failing: Optional[String], media: Optional[UInt64], raw: String):
        self.serial = serial.copy()
        self.failing = failing.copy()
        self.media = media.copy()
        self.raw = raw.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.serial == other.serial
            and same_optional(self.failing, other.failing)
            and same_optional(self.media, other.media)
            and self.raw == other.raw
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("DiskFacts { serial: ", debug_str(self.serial), ", failing: ")
        write_opt_str(writer, self.failing)
        writer.write(", media: ")
        write_opt_u64(writer, self.media)
        writer.write(", raw: ", debug_str(self.raw), " }")


struct DiskRead(Copyable, Equatable, Movable, Writable):
    """What one disk's read came to."""

    comptime READ: Int = 0
    """It was read (`facts`)."""
    comptime STANDBY: Int = 1
    """It is asleep, and was left so."""
    comptime UNSUPPORTED: Int = 2
    """It reports no SMART, for the reason `why`."""
    comptime UNREADABLE: Int = 3
    """Reading it failed, for the reason `why`."""

    var kind: Int
    """Which of the four this is."""
    var facts: DiskFacts
    """`READ` only."""
    var why: String
    """`UNSUPPORTED` and `UNREADABLE` only."""

    def __init__(out self, kind: Int, facts: DiskFacts, why: String):
        self.kind = kind
        self.facts = facts.copy()
        self.why = why.copy()

    @staticmethod
    def read(facts: DiskFacts) -> Self:
        """It was read."""
        return Self(Self.READ, facts, String())

    @staticmethod
    def standby() -> Self:
        """It is asleep, and was left so."""
        return Self(Self.STANDBY, DiskFacts(String(), Optional[String](), Optional[UInt64](), String()), String())

    @staticmethod
    def unsupported(why: String) -> Self:
        """It reports no SMART."""
        return Self(Self.UNSUPPORTED, DiskFacts(String(), Optional[String](), Optional[UInt64](), String()), why)

    @staticmethod
    def unreadable(why: String) -> Self:
        """Reading it failed."""
        return Self(Self.UNREADABLE, DiskFacts(String(), Optional[String](), Optional[UInt64](), String()), why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.facts == other.facts and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Read(DiskFacts { .. })`, `Standby`, `Unsupported("..")`, `Unreadable("..")`."""
        if self.kind == Self.READ:
            writer.write("Read(", self.facts, ")")
        elif self.kind == Self.STANDBY:
            writer.write("Standby")
        elif self.kind == Self.UNSUPPORTED:
            writer.write("Unsupported(", debug_str(self.why), ")")
        else:
            writer.write("Unreadable(", debug_str(self.why), ")")


def _member(value: JsonValue, key: String) -> JsonValue:
    """The member `key` of `value`; null when `value` is no object or has none (serde's `Value` index). A member named twice
    reads its last value, as serde's `Value` keeps it."""
    var at = value.num_members()
    while at > 0:
        at -= 1
        try:
            if value.key_at(at) == key:
                return value.value_at(at)
        except:
            pass
    return JsonValue.null()


def _u64(value: JsonValue) -> Optional[UInt64]:
    """`value` as an unsigned integer; none for any other value, a negative number or a fraction included (`as_u64`)."""
    if not value.is_integral_number():
        return Optional[UInt64]()
    try:
        return Optional[UInt64](value.as_uint64())
    except:
        return Optional[UInt64]()


def _str(value: JsonValue) -> Optional[String]:
    """`value` as a string; none for any other value (`as_str`)."""
    try:
        return Optional[String](value.as_string())
    except:
        return Optional[String]()


def _bool(value: JsonValue) -> Optional[Bool]:
    """`value` as a boolean; none for any other value (`as_bool`)."""
    try:
        return Optional[Bool](value.as_bool())
    except:
        return Optional[Bool]()


def _elements(value: JsonValue) -> List[JsonValue]:
    """The elements of `value` when it is an array; none otherwise (`as_array`)."""
    var out = List[JsonValue]()
    try:
        for i in range(value.array_len()):
            out.append(value.element_at(i))
    except:
        pass
    return out^


def _or_zero(value: Optional[UInt64]) -> UInt64:
    """`value`, 0 when there is none."""
    if value:
        return value.value()
    return 0


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, at most the largest `UInt64`."""
    if a > _U64_MAX - b:
        return _U64_MAX
    return a + b


def _says(messages: List[String], words: List[String]) -> Bool:
    """Whether any of `messages` contains any of `words`."""
    for i in range(len(messages)):
        for j in range(len(words)):
            if words[j] in messages[i]:
                return True
    return False


def parse_smartctl(disk: String, code: Optional[Int], stdout: List[UInt8]) -> DiskRead:
    """Judges what `smartctl` printed for `disk` (`stdout`), and its exit status `code` (none when it was ended by a signal), by
    the module's rules."""
    var named = "/dev/" + disk
    if len(stdout) >= OUTPUT_MAX:
        return DiskRead.unreadable(named + ": output past " + String(OUTPUT_MAX) + " bytes")
    if not code:
        return DiskRead.unreadable(named + ": smartctl ended by a signal")
    var status = code.value()
    var json = JsonValue.null()
    try:
        json = parse_json_bytes(stdout)
    except:
        return DiskRead.unreadable(named + ": output is not JSON (exit " + String(status) + ")")
    var messages = List[String]()
    var listed = _elements(_member(_member(json, "smartctl"), "messages"))
    for i in range(len(listed)):
        var text = _str(_member(listed[i], "string"))
        if text:
            messages.append(text.value().copy())
    var first = String("no message")
    if len(messages) > 0:
        first = messages[0].copy()
    var no_smart_words = List[String]()
    no_smart_words.append("SMART support is: Unavailable")
    no_smart_words.append("Unable to detect device type")
    no_smart_words.append("Unknown USB bridge")
    var no_smart = _says(messages, no_smart_words)
    if status & _BIT_PARSE != 0:
        return DiskRead.unreadable(named + ": smartctl refused: " + first)
    if status & _BIT_OPEN != 0:
        var asleep = List[String]()
        asleep.append("STANDBY")
        asleep.append("SLEEP")
        if _says(messages, asleep):
            return DiskRead.standby()
        if no_smart:
            return DiskRead.unsupported(named + " reports no SMART")
        return DiskRead.unreadable(named + " did not open: " + first)
    var passed = _bool(_member(_member(json, "smart_status"), "passed"))
    if not passed and status & _BIT_FAILING != 0:
        passed = Optional[Bool](False)
    if not passed:
        if status & _BIT_COMMAND != 0 and not no_smart:
            return DiskRead.unreadable(named + ": a SMART command failed: " + first)
        return DiskRead.unsupported(named + " reports no SMART")
    return DiskRead.read(_facts(json, status, passed.value()))


def _facts(json: JsonValue, code: Int, passed: Bool) -> DiskFacts:
    """The facts of `json`, `smartctl`'s output for a disk that has a health verdict."""
    var nvme = _member(json, "nvme_smart_health_information_log")
    var critical_warning = _u64(_member(nvme, "critical_warning"))
    var warning = _or_zero(critical_warning)
    var spare = _u64(_member(nvme, "available_spare"))
    var threshold = _u64(_member(nvme, "available_spare_threshold"))
    var low_spare = Bool(spare) and Bool(threshold) and spare.value() < threshold.value()
    var failing = Optional[String]()
    if warning != 0:
        failing = Optional[String]("NVMe critical warning 0x" + hex_padded(warning, 2))
    elif low_spare:
        failing = Optional[String](
            "available spare " + String(spare.value()) + "% under its threshold " + String(threshold.value()) + "%"
        )
    elif not passed or code & _BIT_FAILING != 0:
        failing = Optional[String]("SMART health check failed")
    var reallocated = _ata(json, _ATA_REALLOCATED)
    var pending = _ata(json, _ATA_PENDING)
    var media_errors = _u64(_member(nvme, "media_errors"))
    var grown = _u64(_member(json, "scsi_grown_defect_list"))
    var media = Optional[UInt64]()
    if media_errors:
        media = media_errors.copy()
    elif grown:
        media = grown.copy()
    elif Bool(reallocated) or Bool(pending):
        media = Optional[UInt64](_saturating_add(_or_zero(reallocated), _or_zero(pending)))
    var passed_text = String("false")
    if passed:
        passed_text = "true"
    var raw = "exit_status=" + String(code) + " passed=" + passed_text
    var names = List[String]()
    var values = List[Optional[UInt64]]()
    names.append("critical_warning")
    values.append(critical_warning.copy())
    names.append("available_spare")
    values.append(spare.copy())
    names.append("available_spare_threshold")
    values.append(threshold.copy())
    names.append("media_errors")
    values.append(media_errors.copy())
    names.append("reallocated_sectors")
    values.append(reallocated.copy())
    names.append("pending_sectors")
    values.append(pending.copy())
    names.append("grown_defects")
    values.append(grown.copy())
    for i in range(len(names)):
        if values[i]:
            raw += " " + names[i] + "=" + String(values[i].value())
    var serial = String()
    var found = _str(_member(json, "serial_number"))
    if found:
        serial = trim(found.value())
    return DiskFacts(serial, failing, media, cut(raw, MAX_RAW))


def _ata(json: JsonValue, id: UInt64) -> Optional[UInt64]:
    """The raw value of the ATA attribute `id`: that of the first attribute of the table with it."""
    var table = _elements(_member(_member(json, "ata_smart_attributes"), "table"))
    for i in range(len(table)):
        var found = _u64(_member(table[i], "id"))
        if Bool(found) and found.value() == id:
            return _u64(_member(_member(table[i], "raw"), "value"))
    return Optional[UInt64]()


# ---------------------------------------------------------------------------------------------------------------------
# The disks.
# ---------------------------------------------------------------------------------------------------------------------


def _is_physical(dir: String, name: String) -> Bool:
    """Whether the entry `name` of `dir` is a physical disk, by the module's rules."""
    var bytes = name.as_bytes()
    if len(bytes) > MAX_DISK_NAME:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("z"))
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        if not lower and not digit:
            return False
    var prefixes = virtual_prefixes()
    for i in range(len(prefixes)):
        if name.startswith(prefixes[i]):
            return False
    if not _exists(join(join(dir, name), "device")):
        return False
    try:
        if trim(read_text(join(join(dir, name), "removable"))) == "1":
            return False
    except:
        pass
    return True


def list_disks(root: String) raises IoError -> List[String]:
    """The physical disks of `SYS_BLOCK` under `root`, by name (the module's doc); raises when the directory cannot be listed."""
    var dir = join(root, SYS_BLOCK)
    var names = list_names(dir)
    var out = List[String]()
    for i in range(len(names)):
        if _is_physical(dir, names[i]):
            out.append(names[i].copy())
    return out^


# ---------------------------------------------------------------------------------------------------------------------
# The records of a read.
# ---------------------------------------------------------------------------------------------------------------------


struct _Judge(Movable):
    """The records of a read are made here, with the mark they change."""

    var mark: SmartMark
    """The mark, changing as the disks are judged."""
    var now: UInt64
    """The second of the read."""
    var events: List[HardwareEvent]
    """The records made."""
    var read_keys: List[String]
    """The keys of the disks read this time."""
    var read_names: List[String]
    """Their names, in the order of `read_keys`."""

    def __init__(out self, var mark: SmartMark, now: UInt64):
        self.mark = mark^
        self.now = now
        self.events = List[HardwareEvent]()
        self.read_keys = List[String]()
        self.read_names = List[String]()

    def base(self, disk: String, code: String, message: String, raw: String) -> HardwareEvent:
        """A record of `disk` with `code`, `raw` and `message`, read now: an `event`, `info`, about nothing, with no `event_id`
        yet."""
        return HardwareEvent(
            String(),
            self.now,
            False,
            HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
            disk.copy(),
            HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO),
            HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
            String(SOURCE),
            code.copy(),
            message.copy(),
            raw.copy(),
            String(),
        )

    def deassert(mut self, key: String, disk: String, message: String, raw: String):
        """Ends the assertion of the disk of `key` (which the mark holds), when it has one, with `message`."""
        var at = self.mark.find(key)
        var assertion = self.mark.disks[at].disk.failing.copy()
        self.mark.disks[at].disk.failing = String()
        if assertion.byte_length() == 0:
            return
        var event = self.base(disk, String(CODE_FAILING), message, raw)
        event.event_id = String(SOURCE) + ":" + key + ":passing:" + String(self.now)
        event.severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
        event.state = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED)
        event.about = assertion^
        self.events.append(event^)

    def key(self, disk: String, serial: String) -> String:
        """The key of `disk` with `serial`: the digest of its serial; with none, the key of the disk last read under its name,
        else `name-<disk>`."""
        if serial.byte_length() > 0:
            return hex_padded(serial_digest(serial), 16)
        for i in range(len(self.mark.disks)):
            if self.mark.disks[i].disk.name == disk:
                return self.mark.disks[i].key.copy()
        return "name-" + disk

    def note_read(mut self, key: String, disk: String):
        """Notes that the disk of `key` was read, under the name `disk` (a key read twice keeps the later name)."""
        for i in range(len(self.read_keys)):
            if self.read_keys[i] == key:
                self.read_names[i] = disk.copy()
                return
        self.read_keys.append(key.copy())
        self.read_names.append(disk.copy())

    def disk(mut self, disk: String, facts: DiskFacts):
        """Judges the facts read of `disk`."""
        var key = self.key(disk, facts.serial)
        self.note_read(key, disk)
        var before = self.mark.get(key)
        var at = self.mark.entry(key)
        self.mark.disks[at].disk.name = disk.copy()
        var held = self.mark.disks[at].disk.failing.byte_length() > 0
        if Bool(facts.failing) and not held:
            var id = String(SOURCE) + ":" + key + ":failing:" + String(self.now)
            self.mark.disks[at].disk.failing = id.copy()
            var message = "Disk " + disk + " is failing: " + facts.failing.value()
            var event = self.base(disk, String(CODE_FAILING), message, facts.raw)
            event.event_id = id^
            event.severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
            event.state = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)
            self.events.append(event^)
        elif not facts.failing and held:
            self.deassert(key, disk, "Disk " + disk + " passes its SMART health check again", facts.raw)
        if facts.media:
            var count = facts.media.value()
            var message = String()
            var severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)
            if not before or not before.value().media:
                if count > 0:
                    message = "Disk " + disk + " has " + String(count) + " media errors at its first read"
            elif count > before.value().media.value():
                severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING)
                message = (
                    "Media errors on disk "
                    + disk
                    + " grew from "
                    + String(before.value().media.value())
                    + " to "
                    + String(count)
                )
            if message.byte_length() > 0:
                var event = self.base(disk, String(CODE_MEDIA), message, facts.raw)
                event.event_id = String(SOURCE) + ":" + key + ":media:" + String(count)
                event.severity = severity
                self.events.append(event^)
        var place = self.mark.find(key)
        self.mark.disks[place].disk.media = facts.media

    def sweep(mut self, listed: List[String]):
        """After every disk is read: a disk not read this time is gone when its name is no longer in `listed`, or when another
        disk was read under its name; one asleep or unreadable under its name is kept."""
        var gone_keys = List[String]()
        var gone_why = List[String]()
        for i in range(len(self.mark.disks)):
            var key = self.mark.disks[i].key.copy()
            if _contains(self.read_keys, key):
                continue
            var name = self.mark.disks[i].disk.name.copy()
            if not _contains(listed, name):
                gone_keys.append(key^)
                gone_why.append("it is no longer listed")
            elif _contains(self.read_names, name):
                gone_keys.append(key^)
                gone_why.append(name + " now holds another disk")
        for i in range(len(gone_keys)):
            self.gone(gone_keys[i], gone_why[i])

    def gone(mut self, key: String, why: String):
        """The disk of `key` is gone (`why`): its assertion ends, and it is forgotten."""
        var name = self.mark.disks[self.mark.find(key)].disk.name.copy()
        self.deassert(key, name, "Disk " + name + " is no longer failing: " + why, why)
        self.mark.remove(key)


# ---------------------------------------------------------------------------------------------------------------------
# The source.
# ---------------------------------------------------------------------------------------------------------------------


struct SmartSource[R: CommandRunner](HardwareSource, Movable):
    """SMART through `smartctl`, over the disks of a host's root."""

    var root: String
    """The host's root."""
    var smartctl: String
    """The program, whose absence is `unsupported`."""
    var runner: Self.R
    """What runs it; its output cap is `MAX_STDOUT`."""

    def __init__(out self, root: String, smartctl: String, var runner: Self.R):
        """The source of the disks under `root`, run as `smartctl` (whose absence is `unsupported`) through `runner`."""
        self.root = root.copy()
        self.smartctl = smartctl.copy()
        self.runner = runner^

    def name(self) -> String:
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        return SMART_EVERY_SECS

    def read_disk(self, disk: String) -> DiskRead:
        """What `smartctl` made of `disk`."""
        var argv = List[String]()
        argv.append(self.smartctl.copy())
        argv.extend(smartctl_args(disk))
        try:
            var output = self.runner.run(argv, SMARTCTL_DEADLINE_MS)
            if output.truncated:
                return DiskRead.unreadable("/dev/" + disk + ": output past " + String(OUTPUT_MAX) + " bytes")
            var code = Optional[Int]()
            if output.exit_code:
                code = Optional[Int](Int(output.exit_code.value()))
            return parse_smartctl(disk, code, output.stdout)
        except e:
            if e.kind == RunError.TIMED_OUT:
                return DiskRead.unreadable("/dev/" + disk + ": smartctl timed out")
            if e.kind == RunError.FAILED:
                return DiskRead.unreadable("smartctl cannot run: " + e.why)
            return DiskRead.unreadable("smartctl cannot run: " + String(e))

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        if not _exists(self.smartctl):
            return SourceRead.unsupported(self.smartctl + " is not installed")
        var disks = List[String]()
        try:
            disks = list_disks(self.root)
        except e:
            return SourceRead.unreadable(String(SYS_BLOCK) + " is not listed: " + String(e))
        var judge = _Judge(SmartMark.from_text(mark), now_unix)
        var unreadable = Optional[String]()
        var unsupported = Optional[String]()
        if len(disks) > MAX_SMART_DISKS:
            unreadable = Optional[String](String(len(disks)) + " disks listed, the first " + String(MAX_SMART_DISKS) + " read")
        for i in range(min(len(disks), MAX_SMART_DISKS)):
            var one = self.read_disk(disks[i])
            if one.kind == DiskRead.READ:
                judge.disk(disks[i], one.facts)
            elif one.kind == DiskRead.UNSUPPORTED:
                if not unsupported:
                    unsupported = Optional[String](one.why.copy())
            elif one.kind == DiskRead.UNREADABLE:
                if not unreadable:
                    unreadable = Optional[String](one.why.copy())
        judge.sweep(disks)
        if len(disks) == 0:
            if len(judge.events) == 0:
                return SourceRead.unsupported(String(NO_DISK))
            unsupported = Optional[String](String(NO_DISK))
        var text = judge.mark.to_json()
        var status = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
        var reason = String()
        if unreadable:
            status = SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE)
            reason = unreadable.value().copy()
        elif unsupported:
            status = SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED)
            reason = unsupported.value().copy()
        return SourceRead(status, reason^, Optional[String](text^), judge.events.copy())
