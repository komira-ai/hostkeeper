# =============================================================================
# kernel_log.mojo -- the kernel's log lines read: `/dev/kmsg` records, the journal's JSON lines, the boot a line belongs to and
# the id of a line's record.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/kernel_log.rs (docs/design/host-health-alerts.md section 3.1, the source `journal`),
# its reading half: pure functions over lines, with no file, program or clock of their own. The classifying half (`classify`
# and what it needs) is `kernel_classify`. `kernel_sources` reads the lines (`/dev/kmsg` for this boot, the journal for the
# boot before) and hands them to both.
#
# **Reading.** `parse_kmsg` reads `/dev/kmsg` records (`<prio>,<seq>,<usec>,<flags>;<text>`, its `\xNN` escapes undone, its
# continuation lines passed over); `parse_journal` reads the lines `journalctl --output=json` prints, one object a line, a line
# that does not parse (the last one of an output cut at its cap) passed over, in the order the kernel logged them.
#
# **Ids.** A record's `event_id` is `journal:<boot>:<usec>:<digest>` of its first line: the boot (`boot_key`), the kernel's
# microsecond stamp and 8 hex digits of the SHA-256 of the line's text, so the same line read from `/dev/kmsg` in its boot and
# from the journal after it is the same record.
#
# Deviations from the Rust:
#   * The journal's lines are read with komira's `json` (strict RFC 8259), where Rust uses `serde_json`; an object that names
#     one key twice is read at its first value, where serde_json reads the last.
#   * `NOT_PHYSICAL` is the function `not_physical()` (a list cannot be a `comptime`).
#   * Text is split and compared at ASCII white space (see `kernel_text`).
#   * `parse_kmsg` and `parse_journal` take a `Span[UInt8]`, as Rust takes `&[u8]`.
# =============================================================================

from crypto import hex_lower, sha256
from json import parse_json_value, JsonValue

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._text import is_ascii_hexdigit, utf8_lossy

from hostkeeper_daemon_health.kernel_text import lines, lower_ascii, parse_u64, split_once

comptime SOURCE = "journal"
"""The source token of every record of the kernel's log."""

comptime MCE_STATUS_UC: UInt64 = UInt64(1) << 61
"""The bit of a machine check status that says the error was not corrected."""


def not_physical() -> List[String]:
    """The block device names that are not physical disks: their I/O errors give no record."""
    var out = List[String]()
    out.append("loop")
    out.append("ram")
    out.append("zram")
    out.append("dm-")
    out.append("md")
    out.append("nbd")
    out.append("sr")
    return out^


@fieldwise_init
struct KernelLine(Copyable, Equatable, Movable, Writable):
    """One line of the kernel's log, from `/dev/kmsg` or from the journal."""

    var boot_id: String
    """The boot it was logged in, as the source names it (with or without dashes)."""
    var usec: UInt64
    """When it was logged, microseconds since that boot began: the kernel's own stamp."""
    var time_unix: UInt64
    """When it was logged, Unix seconds; 0 when not known."""
    var text: String
    """The text, as the kernel printed it."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.boot_id == other.boot_id
            and self.usec == other.usec
            and self.time_unix == other.time_unix
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes the struct."""
        writer.write(
            "KernelLine { boot_id: ", debug_str(self.boot_id), ", usec: ", self.usec, ", time_unix: ", self.time_unix,
            ", text: ", debug_str(self.text), " }",
        )


@fieldwise_init
struct KmsgRecord(Copyable, Equatable, Movable, Writable):
    """One record of `/dev/kmsg`."""

    var seq: UInt64
    """The kernel's sequence number of the record, from 0 at each boot."""
    var usec: UInt64
    """The kernel's stamp, microseconds since the boot began."""
    var text: String
    """The text, its escapes undone."""

    def __eq__(self, other: Self) -> Bool:
        return self.seq == other.seq and self.usec == other.usec and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes the struct."""
        writer.write("KmsgRecord { seq: ", self.seq, ", usec: ", self.usec, ", text: ", debug_str(self.text), " }")


def parse_kmsg(bytes: Span[UInt8, _]) -> List[KmsgRecord]:
    """The records of `bytes`, one or more whole `/dev/kmsg` records: each line `<prio>,<seq>,<usec>,<flags>[,...];<text>`,
    whose continuation lines (a leading space) are passed over, as is a line that does not parse."""
    var out = List[KmsgRecord]()
    var text = utf8_lossy(bytes)
    for line in text.split("\n"):
        var one = String(line)
        if one.byte_length() == 0 or one.startswith(" "):
            continue
        var record = _parse_kmsg_line(one)
        if record:
            out.append(record.take())
    return out^


def _parse_kmsg_line(line: String) -> Optional[KmsgRecord]:
    """The record of one line; none when it has no `;`, or its priority, sequence number or stamp is not a number."""
    var cut = split_once(line, ";")
    if not cut:
        return Optional[KmsgRecord]()
    var fields = cut.value().before.split(",")
    if len(fields) < 3:
        return Optional[KmsgRecord]()
    if not parse_u64(String(fields[0])):
        return Optional[KmsgRecord]()
    var seq = parse_u64(String(fields[1]))
    var usec = parse_u64(String(fields[2]))
    if not seq or not usec:
        return Optional[KmsgRecord]()
    return Optional[KmsgRecord](KmsgRecord(seq.value(), usec.value(), unescape(cut.value().after)))


def _escape_byte(bytes: Span[UInt8, _], at: Int) -> Optional[UInt8]:
    """The byte the escape `\\xNN` at `at` names; none when the four bytes there are not one."""
    if at + 4 > len(bytes):
        return Optional[UInt8]()
    if bytes[at] != UInt8(ord("\\")) or bytes[at + 1] != UInt8(ord("x")):
        return Optional[UInt8]()
    if not is_ascii_hexdigit(bytes[at + 2]) or not is_ascii_hexdigit(bytes[at + 3]):
        return Optional[UInt8]()
    var value = 0
    for k in range(2, 4):
        var c = bytes[at + k]
        var digit = 0
        if c <= UInt8(ord("9")):
            digit = Int(c - UInt8(ord("0")))
        elif c >= UInt8(ord("a")):
            digit = Int(c - UInt8(ord("a"))) + 10
        else:
            digit = Int(c - UInt8(ord("A"))) + 10
        value = value * 16 + digit
    return Optional[UInt8](UInt8(value))


def unescape(text: String) -> String:
    """`text` with the kernel's `\\xNN` escapes undone; an escape that is not two hex digits is kept."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i < len(bytes):
        var escaped = _escape_byte(bytes, i)
        if escaped:
            out.append(escaped.value())
            i += 4
        else:
            out.append(bytes[i])
            i += 1
    return utf8_lossy(Span(out))


def parse_journal(stdout: Span[UInt8, _]) -> List[KernelLine]:
    """The lines of `journalctl --output=json` output: each object's `MESSAGE` (a string, or an array of bytes), `_BOOT_ID`,
    `_SOURCE_MONOTONIC_TIMESTAMP` (else `__MONOTONIC_TIMESTAMP`) and `__REALTIME_TIMESTAMP`, sorted by the kernel's stamp. An
    object with no message or no stamp, and a line that is not one object, are passed over."""
    var found = List[KernelLine]()
    for line in lines(utf8_lossy(stdout)):
        try:
            var entry = parse_json_value(line)
            var parsed = _journal_line(entry)
            if parsed:
                found.append(parsed.take())
        except:
            continue
    return _sorted_by_usec(found)


def _byte_of(item: JsonValue) -> Optional[UInt8]:
    """The byte an entry of a message's array is; none for a value that is not an integer from 0 to 255."""
    if not item.is_integral_number():
        return Optional[UInt8]()
    try:
        var value = item.as_uint64()
        if value > 255:
            return Optional[UInt8]()
        return Optional[UInt8](UInt8(value))
    except:
        return Optional[UInt8]()


def _number(entry: JsonValue, key: String) raises -> Optional[UInt64]:
    """The number the string member `key` of `entry` holds; none when it is absent, not a string or not a number."""
    if not entry.has(key):
        return Optional[UInt64]()
    var value = entry.get(key)
    if not value.is_string():
        return Optional[UInt64]()
    return parse_u64(value.as_string())


def _journal_line(entry: JsonValue) raises -> Optional[KernelLine]:
    """The line of one journal object; none when it has no message or no stamp."""
    if not entry.has("MESSAGE"):
        return Optional[KernelLine]()
    var message = entry.get("MESSAGE")
    var text = String()
    if message.is_string():
        text = message.as_string()
    elif message.is_array():
        var bytes = List[UInt8]()
        for i in range(message.array_len()):
            var one = _byte_of(message.element_at(i))
            if one:
                bytes.append(one.value())
        text = utf8_lossy(Span(bytes))
    else:
        return Optional[KernelLine]()
    var usec = _number(entry, "_SOURCE_MONOTONIC_TIMESTAMP")
    if not usec:
        usec = _number(entry, "__MONOTONIC_TIMESTAMP")
    if not usec:
        return Optional[KernelLine]()
    var boot_id = String()
    if entry.has("_BOOT_ID") and entry.get("_BOOT_ID").is_string():
        boot_id = entry.get("_BOOT_ID").as_string()
    var real = _number(entry, "__REALTIME_TIMESTAMP")
    var time_unix: UInt64 = 0
    if real:
        time_unix = real.value() // 1_000_000
    return Optional[KernelLine](KernelLine(boot_id^, usec.value(), time_unix, text^))


def _sorted_by_usec(found: List[KernelLine]) -> List[KernelLine]:
    """`found` in the order of the kernel's stamps; lines of one stamp keep their order (a stable sort)."""
    var order = List[Int]()
    for i in range(len(found)):
        var at = len(order)
        while at > 0 and found[order[at - 1]].usec > found[i].usec:
            at -= 1
        order.insert(at, i)
    var out = List[KernelLine]()
    for i in range(len(order)):
        out.append(found[order[i]].copy())
    return out^


def boot_key(boot_id: String) -> String:
    """The boot `boot_id` names, as records and marks key it: its hex digits, lowercase, with no dashes, the first 16;
    `unknown` when it has none."""
    var digits = List[UInt8]()
    for b in boot_id.as_bytes():
        if is_ascii_hexdigit(b) and len(digits) < 16:
            digits.append(b)
    if len(digits) == 0:
        return String("unknown")
    return lower_ascii(String(unsafe_from_utf8=Span(digits)))


def _boot_digits(id: String) -> String:
    """`id` without its dashes, in lower case."""
    var kept = List[UInt8]()
    for b in id.as_bytes():
        if b != UInt8(ord("-")):
            kept.append(b)
    return lower_ascii(utf8_lossy(Span(kept)))


def same_boot(a: String, b: String) -> Bool:
    """Whether `a` and `b` name the same boot, with or without dashes, in either case; an empty one names none."""
    return a.byte_length() != 0 and _boot_digits(a) == _boot_digits(b)


def digest8(text: String) -> String:
    """8 hex digits of the SHA-256 of `text`."""
    var digest = sha256(text.as_bytes())
    return hex_lower(Span(digest)[0:4])


def line_id(line: KernelLine) -> String:
    """The id of a record whose first line is `line`."""
    return String(SOURCE) + ":" + boot_key(line.boot_id) + ":" + String(line.usec) + ":" + digest8(line.text)


def is_pci_address(text: String) -> Bool:
    """Whether `text` is a PCI address of the form `0000:3b:00.0`."""
    var bytes = text.as_bytes()
    if len(bytes) != 12:
        return False
    for i in range(12):
        if i == 4 or i == 7:
            if bytes[i] != UInt8(ord(":")):
                return False
        elif i == 10:
            if bytes[i] != UInt8(ord(".")):
                return False
        elif not is_ascii_hexdigit(bytes[i]):
            return False
    return True


def is_physical(name: String) -> Bool:
    """Whether the block device `name` may be a physical disk: not empty and none of `not_physical()`."""
    if name.byte_length() == 0:
        return False
    var virtual = not_physical()
    for i in range(len(virtual)):
        if name.startswith(virtual[i]):
            return False
    return True
