# =============================================================================
# rasdaemon_mark.mojo -- what the rasdaemon source keeps in the state file between reads.
# =============================================================================
#
# The port of `Mark` and `Pending` of crates/hostkeeper-daemon/src/rasdaemon.rs, with the JSON that `serde_json` writes and
# reads for them: `{"ids":{"<table>":<rowid>,...},"pending":[{"table":..,"subject":..,"hour":..,"first_id":..,
# "first_unix":..,"count":..,"raw":..}]}`, the ids in the order of their table names, every member of a pending count in the
# order of the struct. A text is written as `serde_json` writes it (`"`, `\`, and the control characters escaped; any other
# character as it is). The mark is read as `#[serde(default)]` reads it: a member that is absent is its default, a member
# this release does not know is ignored, one of the wrong type is an error.
#
# Deviations from the Rust:
#   * The `BTreeMap` of ids is a list of `TableId` sorted by table name (`Mark.set_id`, `Mark.id_of`).
#   * The text of an error is the one `hostkeeper_steps._json.JsonShape` writes (serde's wording without its position, or komira's
#     parse message for a text that is not JSON), where serde_json's `Display` ends with ` at line L column C`; a member named
#     twice reads its first (serde refuses a derive that names a field twice).
# =============================================================================

from json import JSON_ARRAY, JSON_NUMBER, JSON_OBJECT, JsonValue, parse_int64_text, write_json_string

from hostkeeper_steps._json import JsonShape, _string_of, _u64_of, expect_object, parse


struct TableId(Copyable, Movable):
    """The last rowid read of one table."""

    var table: String
    """The table's name."""
    var id: Int64
    """The last rowid read."""

    def __init__(out self, table: String, id: Int64):
        self.table = table.copy()
        self.id = id


struct Pending(Copyable, Movable):
    """The corrected errors of one subject of one table in one hour, counted."""

    var table: String
    """The table the errors are of."""
    var subject: String
    """The DIMM, CPU, device or disk."""
    var hour: UInt64
    """The hour: Unix seconds divided by 3600."""
    var first_id: Int64
    """The rowid of the hour's first row."""
    var first_unix: UInt64
    """The time of the hour's first row."""
    var count: UInt64
    """How many errors."""
    var raw: String
    """The hour's last row, as its `raw`."""

    def __init__(
        out self,
        table: String,
        subject: String,
        hour: UInt64,
        first_id: Int64,
        first_unix: UInt64,
        count: UInt64,
        raw: String,
    ):
        self.table = table.copy()
        self.subject = subject.copy()
        self.hour = hour
        self.first_id = first_id
        self.first_unix = first_unix
        self.count = count
        self.raw = raw.copy()


struct Mark(Copyable, Movable):
    """What the source keeps in the state file between reads."""

    var ids: List[TableId]
    """The last rowid read of each table, by its name, in the order of the names."""
    var pending: List[Pending]
    """The corrected errors of an hour not over yet, counted."""

    def __init__(out self):
        self.ids = List[TableId]()
        self.pending = List[Pending]()

    def id_of(self, table: String) -> Optional[Int64]:
        """The last rowid read of `table`; none when none is kept."""
        for i in range(len(self.ids)):
            if self.ids[i].table == table:
                return Optional[Int64](self.ids[i].id)
        return None

    def set_id(mut self, table: String, id: Int64):
        """Keeps `id` as the last rowid read of `table`, at its place by name."""
        var at = 0
        while at < len(self.ids) and self.ids[at].table < table:
            at += 1
        if at < len(self.ids) and self.ids[at].table == table:
            self.ids[at].id = id
        else:
            self.ids.insert(at, TableId(table, id))

    def to_json(self) -> String:
        """The mark as `serde_json::to_string` writes it."""
        var out = List[UInt8]()
        _put(out, '{"ids":{')
        for i in range(len(self.ids)):
            if i > 0:
                out.append(UInt8(ord(",")))
            write_json_string(out, self.ids[i].table)
            _put(out, (":" + String(self.ids[i].id)))
        _put(out, '},"pending":[')
        for i in range(len(self.pending)):
            if i > 0:
                out.append(UInt8(ord(",")))
            _write_pending(out, self.pending[i])
        _put(out, "]}")
        return String(unsafe_from_utf8=Span(out))

    @staticmethod
    def from_json(text: String) raises JsonShape -> Self:
        """The mark `text` holds; a member that is absent is its default."""
        var root = parse(text)
        expect_object(root, "struct Mark")
        var mark = Self()
        var ids = _member(root, "ids")
        if ids:
            var found = ids.value().copy()
            if found.kind != JSON_OBJECT:
                raise JsonShape.invalid_type(found, "a map")
            for i in range(len(found.obj_keys)):
                mark.set_id(found.obj_keys[i], _i64_of(found.children[i]))
        var pending = _member(root, "pending")
        if pending:
            var found = pending.value().copy()
            if found.kind != JSON_ARRAY:
                raise JsonShape.invalid_type(found, "a sequence")
            for i in range(len(found.children)):
                mark.pending.append(_read_pending(found.children[i]))
        return mark^


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text`."""
    out.extend(Span(text.as_bytes()))


def _write_pending(mut out: List[UInt8], pending: Pending):
    """One pending count as `serde_json` writes it."""
    out.append(UInt8(ord("{")))
    _put(out, '"table":')
    write_json_string(out, pending.table)
    _put(out, ',"subject":')
    write_json_string(out, pending.subject)
    _put(out, (',"hour":' + String(pending.hour)))
    _put(out, (',"first_id":' + String(pending.first_id)))
    _put(out, (',"first_unix":' + String(pending.first_unix)))
    _put(out, (',"count":' + String(pending.count)))
    _put(out, ',"raw":')
    write_json_string(out, pending.raw)
    out.append(UInt8(ord("}")))


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the member `key` of `obj`, none when it has none."""
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return None


def _i64_of(value: JsonValue) raises JsonShape -> Int64:
    """`value` as an `i64`."""
    if value.kind != JSON_NUMBER or not value.is_integral_number():
        raise JsonShape.invalid_type(value, "i64")
    try:
        return parse_int64_text(value.text)
    except:
        raise JsonShape.invalid_value(value, "i64")


def _read_pending(value: JsonValue) raises JsonShape -> Pending:
    """One pending count; a member that is absent is its default."""
    expect_object(value, "struct Pending")
    var pending = Pending(String(), String(), 0, 0, 0, 0, String())
    var table = _member(value, "table")
    if table:
        pending.table = _string_of(table.value())
    var subject = _member(value, "subject")
    if subject:
        pending.subject = _string_of(subject.value())
    var hour = _member(value, "hour")
    if hour:
        pending.hour = _u64_of(hour.value(), "u64")
    var first_id = _member(value, "first_id")
    if first_id:
        pending.first_id = _i64_of(first_id.value())
    var first_unix = _member(value, "first_unix")
    if first_unix:
        pending.first_unix = _u64_of(first_unix.value(), "u64")
    var count = _member(value, "count")
    if count:
        pending.count = _u64_of(count.value(), "u64")
    var raw = _member(value, "raw")
    if raw:
        pending.raw = _string_of(raw.value())
    return pending^
