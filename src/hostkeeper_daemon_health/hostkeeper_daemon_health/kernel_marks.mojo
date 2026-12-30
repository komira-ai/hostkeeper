# =============================================================================
# kernel_marks.mojo -- what the kernel's two sources keep between reads: their marks, and the JSON they are kept as.
# =============================================================================
#
# The port of `LogMark`, `FilesMark`, `mark_of` and `mark_text` of crates/hostkeeper-daemon/src/kernel_sources.rs. A mark is the
# source's own words (the keeper holds it and hands it back at the next read); a mark that does not parse is read as none: the
# source's next read is a first read.
#
# The JSON is what `serde_json::to_string` writes of the Rust structs, byte for byte: compact, the fields in the order of the
# structs, a map and a set in key order. A mark written by the Rust daemon is read by this one and the other way about:
# every field is optional on reading (`#[serde(default)]`), an unknown field is passed over, and a field of the wrong type makes
# the whole mark none.
#
#   - `LogMark`: `boot`, `next_seq`, `usec`, `previous`, `previous_usec`, `journal_read_in`.
#   - `FilesMark`: `boot`, `taint`, `corrupted_kib`, `ext4` (the error count of each filesystem), `remounts` (`writable`, a
#     set of mount points, and `read_only`, a map of mount point to `{event_id, subject}`), `pstore_mtime`, `pstore_ids`.
#
# Deviations from the Rust:
#   * The marks are read with komira's `json` (strict RFC 8259) and written by hand with its writers.
#   * `FilesMark.ext4` is a list of `Ext4Count`s in device order.
#   * A number past `u64::MAX`, a negative or a fraction is a field of the wrong type, as in serde_json.
#   * An object that names one key twice is read at its first member, serde_json's last.
# =============================================================================

from json import JsonValue, parse_json_value, write_json_string, write_u64_dec

from hostkeeper_daemon_health.kernel_files import Asserted, RemountMark


def _put(mut out: List[UInt8], text: String):
    """Appends `text`."""
    out.extend(Span(text.as_bytes()))


def _put_member(mut out: List[UInt8], name: String, first: Bool):
    """Appends `"name":`, after a comma unless it is the `first` of its object."""
    if not first:
        _put(out, ",")
    write_json_string(out, name)
    _put(out, ":")


def _string_value(value: JsonValue) raises -> String:
    """The string `value` is; raises when it is anything else."""
    if not value.is_string():
        raise Error("not a string")
    return value.as_string()


def _u64_value(value: JsonValue) raises -> UInt64:
    """The `u64` `value` is; raises when it is anything else (a fraction, a negative, a number too large)."""
    if not value.is_integral_number():
        raise Error("not an integer")
    return value.as_uint64()


def _text_of(obj: JsonValue, key: String, mut into: String) raises:
    """Reads the member `key` of `obj` into `into` when it is there; raises when it is not a string."""
    if obj.has(key):
        into = _string_value(obj.get(key))


def _number_of(obj: JsonValue, key: String, mut into: UInt64) raises:
    """Reads the member `key` of `obj` into `into` when it is there; raises when it is not a `u64`."""
    if obj.has(key):
        into = _u64_value(obj.get(key))


def _object_of(text: String) raises -> JsonValue:
    """The JSON object `text` holds; raises when it holds anything else."""
    var value = parse_json_value(text)
    if not value.is_object():
        raise Error("not an object")
    return value^


struct LogMark(Copyable, Movable):
    """What the kernel's log keeps between reads."""

    var boot: String
    """The boot `/dev/kmsg` was last read in."""
    var next_seq: UInt64
    """The sequence number the next record of that boot is read from."""
    var usec: UInt64
    """The stamp of the last record read in that boot."""
    var previous: String
    """The boot before."""
    var previous_usec: UInt64
    """The stamp of the last record read in the boot before."""
    var journal_read_in: String
    """The boot in which the journal of the boot before was read."""

    def __init__(out self):
        self.boot = String()
        self.next_seq = 0
        self.usec = 0
        self.previous = String()
        self.previous_usec = 0
        self.journal_read_in = String()

    @staticmethod
    def read(mark: Optional[String]) -> Self:
        """The mark `mark`, read; the default when there is none or it does not parse."""
        var out = Self()
        if not mark:
            return out^
        try:
            var obj = _object_of(mark.value())
            _text_of(obj, "boot", out.boot)
            _number_of(obj, "next_seq", out.next_seq)
            _number_of(obj, "usec", out.usec)
            _text_of(obj, "previous", out.previous)
            _number_of(obj, "previous_usec", out.previous_usec)
            _text_of(obj, "journal_read_in", out.journal_read_in)
            return out^
        except:
            return Self()

    def render(self) -> String:
        """The JSON of the mark."""
        var out = List[UInt8]()
        _put(out, "{")
        _put_member(out, "boot", True)
        write_json_string(out, self.boot)
        _put_member(out, "next_seq", False)
        write_u64_dec(out, self.next_seq)
        _put_member(out, "usec", False)
        write_u64_dec(out, self.usec)
        _put_member(out, "previous", False)
        write_json_string(out, self.previous)
        _put_member(out, "previous_usec", False)
        write_u64_dec(out, self.previous_usec)
        _put_member(out, "journal_read_in", False)
        write_json_string(out, self.journal_read_in)
        _put(out, "}")
        return String(unsafe_from_utf8=Span(out))


@fieldwise_init
struct Ext4Count(Copyable, Movable):
    """The error count of one ext4 filesystem at the last read."""

    var device: String
    var count: UInt64


struct FilesMark(Copyable, Movable):
    """What the kernel's files keep between reads."""

    var boot: String
    """The boot they were last read in."""
    var taint: UInt64
    """The taint flags of that boot already recorded."""
    var corrupted_kib: UInt64
    """The `HardwareCorrupted` of that boot already recorded, kB."""
    var ext4: List[Ext4Count]
    """Each ext4 filesystem's error count at the last read, sorted by device."""
    var remounts: RemountMark
    """The read-only remounts."""
    var pstore_mtime: UInt64
    """The time of the newest pstore dumps read."""
    var pstore_ids: List[String]
    """Their ids."""

    def __init__(out self):
        self.boot = String()
        self.taint = 0
        self.corrupted_kib = 0
        self.ext4 = List[Ext4Count]()
        self.remounts = RemountMark()
        self.pstore_mtime = 0
        self.pstore_ids = List[String]()

    def ext4_count(self, device: String) -> UInt64:
        """The count at the last read of `device`; 0 when it was not read."""
        for i in range(len(self.ext4)):
            if self.ext4[i].device == device:
                return self.ext4[i].count
        return 0

    def set_ext4(mut self, device: String, count: UInt64):
        """Keeps `count` for `device`, in its place in the order."""
        var at = 0
        while at < len(self.ext4) and self.ext4[at].device < device:
            at += 1
        if at < len(self.ext4) and self.ext4[at].device == device:
            self.ext4[at].count = count
            return
        self.ext4.insert(at, Ext4Count(device.copy(), count))

    @staticmethod
    def read(mark: Optional[String]) -> Self:
        """The mark `mark`, read; the default when there is none or it does not parse."""
        var out = Self()
        if not mark:
            return out^
        try:
            var obj = _object_of(mark.value())
            _text_of(obj, "boot", out.boot)
            _number_of(obj, "taint", out.taint)
            _number_of(obj, "corrupted_kib", out.corrupted_kib)
            if obj.has("ext4"):
                var counts = obj.get("ext4")
                if not counts.is_object():
                    raise Error("not an object")
                for i in range(counts.num_members()):
                    out.set_ext4(counts.key_at(i), _u64_value(counts.value_at(i)))
            if obj.has("remounts"):
                _read_remounts(obj.get("remounts"), out.remounts)
            _number_of(obj, "pstore_mtime", out.pstore_mtime)
            if obj.has("pstore_ids"):
                var ids = obj.get("pstore_ids")
                if not ids.is_array():
                    raise Error("not an array")
                for i in range(ids.array_len()):
                    out.pstore_ids.append(_string_value(ids.element_at(i)))
            return out^
        except:
            return Self()

    def render(self) -> String:
        """The JSON of the mark."""
        var out = List[UInt8]()
        _put(out, "{")
        _put_member(out, "boot", True)
        write_json_string(out, self.boot)
        _put_member(out, "taint", False)
        write_u64_dec(out, self.taint)
        _put_member(out, "corrupted_kib", False)
        write_u64_dec(out, self.corrupted_kib)
        _put_member(out, "ext4", False)
        _put(out, "{")
        for i in range(len(self.ext4)):
            _put_member(out, self.ext4[i].device, i == 0)
            write_u64_dec(out, self.ext4[i].count)
        _put(out, "}")
        _put_member(out, "remounts", False)
        _put(out, "{")
        _put_member(out, "writable", True)
        _put(out, "[")
        for i in range(len(self.remounts.writable)):
            if i > 0:
                _put(out, ",")
            write_json_string(out, self.remounts.writable[i])
        _put(out, "]")
        _put_member(out, "read_only", False)
        _put(out, "{")
        for i in range(len(self.remounts.read_only)):
            _put_member(out, self.remounts.read_only[i].point, i == 0)
            _put(out, "{")
            _put_member(out, "event_id", True)
            write_json_string(out, self.remounts.read_only[i].event_id)
            _put_member(out, "subject", False)
            write_json_string(out, self.remounts.read_only[i].subject)
            _put(out, "}")
        _put(out, "}}")
        _put_member(out, "pstore_mtime", False)
        write_u64_dec(out, self.pstore_mtime)
        _put_member(out, "pstore_ids", False)
        _put(out, "[")
        for i in range(len(self.pstore_ids)):
            if i > 0:
                _put(out, ",")
            write_json_string(out, self.pstore_ids[i])
        _put(out, "]}")
        return String(unsafe_from_utf8=Span(out))


def _read_remounts(obj: JsonValue, mut into: RemountMark) raises:
    """Reads the `remounts` object of a files mark into `into`; raises when it is not shaped as `RemountMark` is."""
    if not obj.is_object():
        raise Error("not an object")
    if obj.has("writable"):
        var points = obj.get("writable")
        if not points.is_array():
            raise Error("not an array")
        for i in range(points.array_len()):
            into.add_writable(_string_value(points.element_at(i)))
    if obj.has("read_only"):
        var held = obj.get("read_only")
        if not held.is_object():
            raise Error("not an object")
        for i in range(held.num_members()):
            var one = held.value_at(i)
            if not one.is_object():
                raise Error("not an object")
            var event_id = String()
            var subject = String()
            _text_of(one, "event_id", event_id)
            _text_of(one, "subject", subject)
            into.assert_read_only(Asserted(held.key_at(i), event_id^, subject^))
