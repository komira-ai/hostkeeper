# =============================================================================
# testing_ras_pages.mojo -- files of SQLite's format built page by page, for the tests of `sqlite_read`.
# =============================================================================
#
# The port of the helpers `varint`, `record`, `cell`, `page`, `leaf`, `interior`, `header`, `built` and `with_page` of
# crates/hostkeeper-daemon/tests/sqlite_read.rs, with 512-byte pages: each test breaks one thing. No production module imports
# this one.
#
# Deviations from the Rust: the `V` enum is the struct `V` with a constructor per case (`V.integer`, `V.text`, `V.raw`); the
# closure `patch` of `built` is a list of `Poke`s (one byte at an offset of the file).
# =============================================================================

from hostkeeper_steps._sys import write_private

from hostkeeper_daemon_health.sqlite_read import Database
from hostkeeper_daemon_health.sqlite_read_format import to_u64
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime PAGE: Int = 512
"""The size of a page of the files built here."""


def varint(v: UInt64) -> List[UInt8]:
    """`v` as SQLite writes a varint: 1 to 9 bytes."""
    if v > 0x00FFFFFFFFFFFFFF:
        var out = List[UInt8]()
        for _ in range(9):
            out.append(0)
        out[8] = UInt8(v & 0xFF)
        var rest = v >> 8
        for k in range(8):
            out[7 - k] = UInt8(0x80 | (rest & 0x7F))
            rest >>= 7
        return out^
    var groups = List[UInt8]()
    var rest = v
    while True:
        groups.append(UInt8(rest & 0x7F))
        rest >>= 7
        if rest == 0:
            break
    var out = List[UInt8]()
    var last = len(groups) - 1
    for k in range(len(groups)):
        var byte = groups[last - k]
        if k < last:
            byte |= 0x80
        out.append(byte)
    return out^


struct V(Copyable, Movable):
    """A record value as the builder writes it: an 8-byte integer, a text, or a serial type and body given whole."""

    comptime INTEGER: Int = 0
    comptime TEXT: Int = 1
    comptime RAW: Int = 2

    var kind: Int
    var n: Int64
    var s: String
    var serial: UInt64
    var bytes: List[UInt8]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.n = 0
        self.s = String()
        self.serial = 0
        self.bytes = List[UInt8]()

    @staticmethod
    def integer(n: Int64) -> Self:
        """An 8-byte integer (serial type 6)."""
        var v = Self(Self.INTEGER)
        v.n = n
        return v^

    @staticmethod
    def text(s: String) -> Self:
        """A text."""
        var v = Self(Self.TEXT)
        v.s = s.copy()
        return v^

    @staticmethod
    def raw(serial: UInt64, bytes: List[UInt8]) -> Self:
        """A serial type and its body, given whole."""
        var v = Self(Self.RAW)
        v.serial = serial
        v.bytes = bytes.copy()
        return v^


def record(values: List[V]) -> List[UInt8]:
    """The payload of a record of `values`: its header, then its bodies."""
    var types = List[UInt8]()
    var body = List[UInt8]()
    for i in range(len(values)):
        var value = values[i].copy()
        if value.kind == V.INTEGER:
            types.extend(Span(varint(6)))
            var bits = to_u64(value.n)
            for k in range(8):
                body.append(UInt8((bits >> UInt64(56 - 8 * k)) & 0xFF))
        elif value.kind == V.TEXT:
            types.extend(Span(varint(13 + 2 * UInt64(value.s.byte_length()))))
            body.extend(Span(value.s.as_bytes()))
        else:
            types.extend(Span(varint(value.serial)))
            body.extend(Span(value.bytes))
    var out = varint(UInt64(len(types) + 1))
    out.extend(Span(types))
    out.extend(Span(body))
    return out^


def cell(rowid: Int64, payload: List[UInt8]) -> List[UInt8]:
    """A table leaf cell: the payload's size, the rowid, the payload."""
    var out = varint(UInt64(len(payload)))
    out.extend(Span(varint(to_u64(rowid))))
    out.extend(Span(payload))
    return out^


def be16(n: Int) -> List[UInt8]:
    """`n` as 2 big-endian bytes."""
    var out = List[UInt8]()
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    return out^


def be32(n: UInt32) -> List[UInt8]:
    """`n` as 4 big-endian bytes."""
    var out = List[UInt8]()
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    return out^


def _put(mut bytes: List[UInt8], at: Int, part: List[UInt8]):
    """Writes `part` over `bytes` from `at`."""
    for i in range(len(part)):
        bytes[at + i] = part[i]


def zeros(count: Int) -> List[UInt8]:
    """`count` zero bytes."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(0)
    return out^


def page(kind: UInt8, at: Int, cells: List[List[UInt8]], right: UInt32) -> List[UInt8]:
    """A page of type `kind` whose b-tree header is at `at` (100 on page 1), holding `cells` from its end, its cell pointers
    after a header of 8 bytes (12 for an interior page), `right` its right-most child."""
    var bytes = zeros(PAGE)
    bytes[at] = kind
    _put(bytes, at + 3, be16(len(cells)))
    var header_len = 12 if kind == 0x05 else 8
    if kind == 0x05:
        _put(bytes, at + 8, be32(right))
    var end = PAGE
    for i in range(len(cells)):
        end -= len(cells[i])
        _put(bytes, end, cells[i])
        _put(bytes, at + header_len + 2 * i, be16(end))
    _put(bytes, at + 5, be16(end))
    return bytes^


def leaf(at: Int, cells: List[List[UInt8]]) -> List[UInt8]:
    """A table leaf page."""
    return page(0x0D, at, cells, 0)


struct Child(Copyable, Movable):
    """A cell of an interior page: a child and the largest rowid below it."""

    var child: UInt32
    var key: Int64

    def __init__(out self, child: UInt32, key: Int64):
        self.child = child
        self.key = key


def interior(cells: List[Child], right: UInt32) -> List[UInt8]:
    """A table interior page."""
    var bytes = List[List[UInt8]]()
    for i in range(len(cells)):
        var one = be32(cells[i].child)
        one.extend(Span(varint(to_u64(cells[i].key))))
        bytes.append(one^)
    return page(0x05, 0, bytes, right)


def header(pages: Int) -> List[UInt8]:
    """The 100-byte header of a file of `pages` pages of `PAGE` bytes."""
    var h = zeros(100)
    var magic = String("SQLite format 3")
    _put(h, 0, List[UInt8](magic.as_bytes()))
    _put(h, 16, be16(PAGE))
    h[18] = 1
    h[19] = 1
    h[21] = 64
    h[22] = 32
    h[23] = 32
    _put(h, 24, be32(1))
    _put(h, 28, be32(UInt32(pages)))
    _put(h, 44, be32(4))
    _put(h, 56, be32(1))
    _put(h, 92, be32(1))
    return h^


struct Poke(Copyable, Movable):
    """One byte of a file to change."""

    var at: Int
    var byte: UInt8

    def __init__(out self, at: Int, byte: UInt8):
        self.at = at
        self.byte = byte


def built(dir: Scratch, name: String, var pages: List[List[UInt8]], pokes: List[Poke]) raises -> String:
    """A file of `pages` (page 1 first) at `dir/<name>`, page 1's header written over its first 100 bytes and then the `pokes`
    made to the file; its path."""
    _put(pages[0], 0, header(len(pages)))
    var bytes = List[UInt8]()
    for i in range(len(pages)):
        bytes.extend(Span(pages[i]))
    for i in range(len(pokes)):
        bytes[pokes[i].at] = pokes[i].byte
    var path = dir.join(name)
    write_private(path, Span(bytes))
    return path^


def no_pokes() -> List[Poke]:
    """No change to a file."""
    return List[Poke]()


def pages_of(*pages: List[UInt8]) -> List[List[UInt8]]:
    """The pages given, as a list."""
    var out = List[List[UInt8]]()
    for i in range(len(pages)):
        out.append(pages[i].copy())
    return out^


def cells_of(*cells: List[UInt8]) -> List[List[UInt8]]:
    """The cells given, as a list."""
    var out = List[List[UInt8]]()
    for i in range(len(cells)):
        out.append(cells[i].copy())
    return out^


def with_page(dir: Scratch, name: String, second: List[UInt8]) raises -> Database:
    """A file whose page 1 is an empty schema and whose page 2 is `second`, open."""
    return Database.open(built(dir, name, pages_of(leaf(100, List[List[UInt8]]()), second), no_pokes()))
