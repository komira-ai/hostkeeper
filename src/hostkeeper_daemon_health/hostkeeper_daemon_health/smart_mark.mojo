# =============================================================================
# smart_mark.mojo -- what the SMART source keeps between reads: each disk's name, its assertion and its last media error count.
# =============================================================================
#
# The mark (`SmartMark`) of crates/hostkeeper-daemon/src/smart.rs (`SmartMark`, `DiskMark`), written and read as JSON: the disks by
# key, each with `name`, `failing` and `media` (a number, or `null` when the disk reports none), in the order serde writes them. A
# mark of any other shape is a first read, as in the Rust. The module is split from `smart` to keep that file within its size.
#
# Deviations from the Rust:
#   * The `BTreeMap` of the disks is a list kept in the order of its keys.
#   * The mark is written and read with komira's `json`; a mark written as a JSON array (serde reads a struct from one) is a first
#     read. As serde's derived reader does, a member of the mark or of a disk that is named twice makes the mark no mark (a first
#     read), and a key of `disks` named twice keeps the later disk.
# =============================================================================

from json import JsonValue, parse_json_value, write_json_string, write_u64_dec

from hostkeeper_config._text import same_optional
from hostkeeper_config.debug_text import debug_str


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by bytes (the order of a `BTreeMap` of strings)."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _once(obj: JsonValue, names: List[String]) raises:
    """Raises when `obj` names one of `names` more than once (serde's `duplicate field`)."""
    for i in range(len(names)):
        var seen = 0
        for j in range(obj.num_members()):
            if obj.key_at(j) == names[i]:
                seen += 1
        if seen > 1:
            raise Error("duplicate field " + names[i])


def write_opt_u64(mut writer: Some[Writer], value: Optional[UInt64]):
    """`Some(n)` or `None`, as Rust's `Debug` writes an `Option<u64>`."""
    if value:
        writer.write("Some(", value.value(), ")")
    else:
        writer.write("None")


def write_opt_str(mut writer: Some[Writer], value: Optional[String]):
    """`Some("..")` or `None`, as Rust's `Debug` writes an `Option<String>`."""
    if value:
        writer.write("Some(", debug_str(value.value()), ")")
    else:
        writer.write("None")


struct DiskMark(Copyable, Equatable, Movable, Writable):
    """What the source keeps of one disk."""

    var name: String
    """Its block device name when last read."""
    var failing: String
    """The `event_id` of its `disk_failing` assertion while it is failing; empty otherwise."""
    var media: Optional[UInt64]
    """Its media error count when last read; none when it reports none."""

    def __init__(out self):
        self.name = String()
        self.failing = String()
        self.media = Optional[UInt64]()

    def __init__(out self, name: String, failing: String, media: Optional[UInt64]):
        self.name = name.copy()
        self.failing = failing.copy()
        self.media = media.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.failing == other.failing and same_optional(self.media, other.media)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("DiskMark { name: ", debug_str(self.name), ", failing: ", debug_str(self.failing), ", media: ")
        write_opt_u64(writer, self.media)
        writer.write(" }")


struct MarkEntry(Copyable, Movable):
    """One disk of the mark: its key and what is kept of it."""

    var key: String
    """The disk's key."""
    var disk: DiskMark
    """What is kept of it."""

    def __init__(out self, key: String, disk: DiskMark):
        self.key = key.copy()
        self.disk = disk.copy()


struct SmartMark(Copyable, Movable):
    """What the source keeps between reads: each disk it has read, by its key (the entries are kept in the order of their
    keys, as the Rust `BTreeMap` is)."""

    var disks: List[MarkEntry]
    """The disks, by key."""

    def __init__(out self):
        self.disks = List[MarkEntry]()

    def find(self, key: String) -> Int:
        """The place of `key` in `disks`, -1 when it is not there."""
        for i in range(len(self.disks)):
            if self.disks[i].key == key:
                return i
        return -1

    def get(self, key: String) -> Optional[DiskMark]:
        """What is kept of the disk of `key`."""
        var at = self.find(key)
        if at < 0:
            return Optional[DiskMark]()
        return Optional[DiskMark](self.disks[at].disk.copy())

    def entry(mut self, key: String) -> Int:
        """The place of `key` in `disks`, the entry made empty, in its place by key, when it was not there."""
        var at = self.find(key)
        if at >= 0:
            return at
        var place = len(self.disks)
        for i in range(len(self.disks)):
            if _less(key, self.disks[i].key):
                place = i
                break
        self.disks.insert(place, MarkEntry(key, DiskMark()))
        return place

    def set(mut self, key: String, disk: DiskMark):
        """Keeps `disk` under `key`, in place of what was there."""
        var at = self.entry(key)
        self.disks[at].disk = disk.copy()

    def remove(mut self, key: String):
        """Forgets the disk of `key`."""
        var at = self.find(key)
        if at >= 0:
            _ = self.disks.pop(at)

    def to_json(self) -> String:
        """The mark as the text the source keeps it as: `{"disks":{"<key>":{"name":..,"failing":..,"media":..}}}`."""
        var buf = List[UInt8]()
        buf.extend(String('{"disks":{').as_bytes())
        for i in range(len(self.disks)):
            if i > 0:
                buf.append(UInt8(ord(",")))
            write_json_string(buf, self.disks[i].key)
            buf.extend(String(':{"name":').as_bytes())
            write_json_string(buf, self.disks[i].disk.name)
            buf.extend(String(',"failing":').as_bytes())
            write_json_string(buf, self.disks[i].disk.failing)
            buf.extend(String(',"media":').as_bytes())
            if self.disks[i].disk.media:
                write_u64_dec(buf, self.disks[i].disk.media.value())
            else:
                buf.extend(String("null").as_bytes())
            buf.append(UInt8(ord("}")))
        buf.extend(String("}}").as_bytes())
        return String(unsafe_from_utf8=Span(buf))

    @staticmethod
    def parse(text: String) raises -> Self:
        """The mark `text` holds; raises when it is not a mark."""
        var doc = parse_json_value(text)
        if not doc.is_object():
            raise Error("a mark is an object")
        var out = Self()
        var top = List[String]()
        top.append("disks")
        _once(doc, top)
        if doc.has("disks"):
            var disks = doc.get("disks")
            if not disks.is_object():
                raise Error("disks is an object")
            for i in range(disks.num_members()):
                var entry = disks.value_at(i)
                if not entry.is_object():
                    raise Error("a disk is an object")
                var fields = List[String]()
                fields.append("name")
                fields.append("failing")
                fields.append("media")
                _once(entry, fields)
                var disk = DiskMark()
                if entry.has("name"):
                    disk.name = entry.get("name").as_string()
                if entry.has("failing"):
                    disk.failing = entry.get("failing").as_string()
                if entry.has("media"):
                    var media = entry.get("media")
                    if not media.is_null():
                        if not media.is_integral_number():
                            raise Error("media is a count")
                        disk.media = Optional[UInt64](media.as_uint64())
                out.set(disks.key_at(i), disk)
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
