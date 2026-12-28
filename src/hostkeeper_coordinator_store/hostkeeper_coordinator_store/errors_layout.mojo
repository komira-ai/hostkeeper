# =============================================================================
# errors_layout.mojo -- the errors of the layout.
# =============================================================================
#
# The port of `LayoutError` (layout.rs), each Rust enum a struct with a `kind` and the text of its `#[error]` word for word (the shape
# of every error of this package is described in errors.mojo).
# =============================================================================

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store.errors import StoreError


def _join(items: List[String], separator: String) -> String:
    """`items` joined by `separator` (Rust's `items.join(", ")`)."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^

# =============================================================================
# LayoutError.
# =============================================================================


struct LayoutError(Copyable, Equatable, Movable, Writable):
    """Why a layout was refused, or not written (`layout::LayoutError`). The field a variant uses is named in the
    variant's constant; `name` is the one value of the variants that hold one (`#[error("... {0}")]`)."""

    comptime IO: UInt8 = 0
    comptime STORED: UInt8 = 1
    """`<path>: <why>; the coordinator does not guess where the hosts stand, so fix or remove the file to start`."""
    comptime INVALID: UInt8 = 2
    """A field breaks its rule: `name` is the text."""
    comptime NAME_TAKEN: UInt8 = 3
    comptime UNKNOWN_ROW: UInt8 = 4
    comptime UNKNOWN_RACK: UInt8 = 5
    comptime UNKNOWN_PLACEMENT: UInt8 = 6
    comptime IN_USE: UInt8 = 7
    comptime OVERLAP: UInt8 = 8
    comptime OUT_OF_RACK: UInt8 = 9
    comptime UNKNOWN_DEVICE: UInt8 = 10
    comptime UNKNOWN_SLED: UInt8 = 11
    comptime SLED_IN_USE: UInt8 = 12
    comptime SLOT_TAKEN: UInt8 = 13
    comptime CAPACITY: UInt8 = 14

    var kind: UInt8
    var store: StoreError
    var path: String
    var why: String
    var name: String
    var rack: String
    var first: String
    var second: String
    var subject: String
    var sled: String
    var height: UInt32
    var slot: UInt32
    var items: List[String]

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.store = StoreError(StoreError.IO)
        self.path = String()
        self.why = String()
        self.name = String()
        self.rack = String()
        self.first = String()
        self.second = String()
        self.subject = String()
        self.sled = String()
        self.height = 0
        self.slot = 0
        self.items = List[String]()

    @staticmethod
    def io(store: StoreError) -> Self:
        """`Io(#[from] StoreError)`: transparent."""
        var e = Self(Self.IO)
        e.store = store.copy()
        return e^

    @staticmethod
    def stored(path: String, why: String) -> Self:
        """The file or table `path` holds a value this build cannot read, for `why`."""
        var e = Self(Self.STORED)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def invalid(text: String) -> Self:
        """A field breaks its rule: the text is `text`."""
        var e = Self(Self.INVALID)
        e.name = text.copy()
        return e^

    @staticmethod
    def name_taken(name: String) -> Self:
        """`the name <name:?> is taken`."""
        var e = Self(Self.NAME_TAKEN)
        e.name = name.copy()
        return e^

    @staticmethod
    def unknown_row(id: String) -> Self:
        """`there is no row <id>`."""
        var e = Self(Self.UNKNOWN_ROW)
        e.name = id.copy()
        return e^

    @staticmethod
    def unknown_rack(id: String) -> Self:
        """`there is no rack <id>`."""
        var e = Self(Self.UNKNOWN_RACK)
        e.name = id.copy()
        return e^

    @staticmethod
    def unknown_placement(subject: String) -> Self:
        """`<subject> is not placed`."""
        var e = Self(Self.UNKNOWN_PLACEMENT)
        e.name = subject.copy()
        return e^

    @staticmethod
    def in_use(id: String) -> Self:
        """`<id> is not empty`."""
        var e = Self(Self.IN_USE)
        e.name = id.copy()
        return e^

    @staticmethod
    def overlap(rack: String, first: String, second: String) -> Self:
        """`<first> and <second> share a U of <rack>`."""
        var e = Self(Self.OVERLAP)
        e.rack = rack.copy()
        e.first = first.copy()
        e.second = second.copy()
        return e^

    @staticmethod
    def out_of_rack(rack: String, subject: String, height: UInt32) -> Self:
        """`<subject> is not within U 1 to <height> of <rack>`."""
        var e = Self(Self.OUT_OF_RACK)
        e.rack = rack.copy()
        e.subject = subject.copy()
        e.height = height
        return e^

    @staticmethod
    def unknown_device(id: String) -> Self:
        """`there is no device <id>`."""
        var e = Self(Self.UNKNOWN_DEVICE)
        e.name = id.copy()
        return e^

    @staticmethod
    def unknown_sled(id: String) -> Self:
        """`there is no sled <id>`."""
        var e = Self(Self.UNKNOWN_SLED)
        e.name = id.copy()
        return e^

    @staticmethod
    def sled_in_use(sled: String, items: List[String]) -> Self:
        """`<sled> carries <items joined by ", ">`."""
        var e = Self(Self.SLED_IN_USE)
        e.sled = sled.copy()
        e.items = items.copy()
        return e^

    @staticmethod
    def slot_taken(sled: String, slot: UInt32, first: String, second: String) -> Self:
        """`<first> and <second> share slot <slot> of <sled>`."""
        var e = Self(Self.SLOT_TAKEN)
        e.sled = sled.copy()
        e.slot = slot
        e.first = first.copy()
        e.second = second.copy()
        return e^

    @staticmethod
    def capacity(what: String) -> Self:
        """`the layout holds at most <what>`."""
        var e = Self(Self.CAPACITY)
        e.name = what.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store == other.store
            and self.path == other.path
            and self.why == other.why
            and self.name == other.name
            and self.rack == other.rack
            and self.first == other.first
            and self.second == other.second
            and self.subject == other.subject
            and self.sled == other.sled
            and self.height == other.height
            and self.slot == other.slot
            and self.items == other.items
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.store)
        elif self.kind == Self.STORED:
            writer.write(
                self.path,
                ": ",
                self.why,
                "; the coordinator does not guess where the hosts stand, so fix or remove the file to start",
            )
        elif self.kind == Self.INVALID:
            writer.write(self.name)
        elif self.kind == Self.NAME_TAKEN:
            writer.write("the name ", debug_str(self.name), " is taken")
        elif self.kind == Self.UNKNOWN_ROW:
            writer.write("there is no row ", self.name)
        elif self.kind == Self.UNKNOWN_RACK:
            writer.write("there is no rack ", self.name)
        elif self.kind == Self.UNKNOWN_PLACEMENT:
            writer.write(self.name, " is not placed")
        elif self.kind == Self.IN_USE:
            writer.write(self.name, " is not empty")
        elif self.kind == Self.OVERLAP:
            writer.write(self.first, " and ", self.second, " share a U of ", self.rack)
        elif self.kind == Self.OUT_OF_RACK:
            writer.write(self.subject, " is not within U 1 to ", self.height, " of ", self.rack)
        elif self.kind == Self.UNKNOWN_DEVICE:
            writer.write("there is no device ", self.name)
        elif self.kind == Self.UNKNOWN_SLED:
            writer.write("there is no sled ", self.name)
        elif self.kind == Self.SLED_IN_USE:
            writer.write(self.sled, " carries ", _join(self.items, ", "))
        elif self.kind == Self.SLOT_TAKEN:
            writer.write(self.first, " and ", self.second, " share slot ", self.slot, " of ", self.sled)
        else:
            writer.write("the layout holds at most ", self.name)
