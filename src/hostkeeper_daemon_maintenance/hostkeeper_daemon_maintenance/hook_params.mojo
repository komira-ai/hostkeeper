# =============================================================================
# hook_params.mojo -- the maintenance hook's parameters: the JSON of a `Maintain`, read within bounds, with its kinds in cutover order.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/params.rs (lines 1-194): `Kind` (the six kinds, ordered as a run
# applies them), `ParamsError` (what is wrong with the parameters) and `MaintainParams` (the `Maintain` the daemon wrote
# beside the run record, as the proto3 canonical JSON that `maintenance_run::launch::to_json` writes: camelCase names,
# enums by name, 64-bit integers as strings, defaults left out), read within 64 KiB and checked: a run id of 1 to 64 bytes, one to
# four kinds, each a kind this hook knows, none twice. `maintain_of` builds a `Maintain` from a run id and kinds (the
# generated message has no defaults).
#
# `Kind` is over the WIRE number (macOS 1 ... repair 6), which is also the order a cutover applies them in; it is a
# different type from `hostkeeper_steps.maintenance_record.Kind` (ordinal 0..5), and `hook_store.record_kind` converts.
#
# Deviations from the Rust (each pinned by a test of `test_maintain_params`):
#   * the reader is komira's proto3 JSON decoder, lenient (`UnknownFields.ignore()`): unknown keys of any shape are passed
#     over, as `deny_unknown_fields(false)` does; the refusals of the Rust (`reader.end()`, 128 levels, invalid UTF-8, a
#     value of the wrong type) are `parse_json_bytes`'s and the decoder's; the decoder's own text is dropped in both,
#     every failure is `NOT_MAINTAIN`;
#   * an unknown enum NAME inside `kinds` becomes the unspecified kind (0) and is refused as `UNKNOWN_KIND`; prost-reflect drops
#     the element and reads the rest (no daemon writes a name its hook release lacks; refusing is the safe side);
#   * a key given in both spellings (`runId` and `run_id`) or twice is `NOT_MAINTAIN` (prost-reflect keeps the last);
#   * a number written as a string is also read as an enum value (Rust refuses "3").
# =============================================================================

from json import parse_json_bytes
from proto_codec import JsonDecoder, UnknownFields

from hostkeeper_proto.agent_maintenance import (
    LinuxScope,
    MacosPath,
    Maintain,
    MaintainAction,
    MaintenanceKind,
    XcodeEntry,
)
from hostkeeper_daemon_maintenance.hook_input import ParamsInput
from hostkeeper_daemon_maintenance.report_bounds import MAX_RUN_ID

comptime MAINTAIN_MESSAGE = "hostkeeper.agent.v1.Maintain"
"""The proto message the parameters are the JSON of (named in `NOT_MAINTAIN`'s text)."""
comptime MAX_PARAMS_BYTES: Int = 64 * 1024
"""The most bytes of the parameters."""
comptime MAX_KINDS: Int = 4
"""The most kinds one run names."""


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A kind of maintenance, valued as its wire number, so order is cutover order."""

    comptime MACOS: Int = 1
    comptime XCODE: Int = 2
    comptime LINUX: Int = 3
    comptime REBOOT: Int = 4
    comptime PROBE: Int = 5
    comptime REPAIR: Int = 6
    var value: Int
    """1..6: the wire number of `MaintenanceKind`."""

    def __init__(out self, value: Int):
        self.value = value

    @staticmethod
    def macos() -> Self:
        return Self(Self.MACOS)

    @staticmethod
    def xcode() -> Self:
        return Self(Self.XCODE)

    @staticmethod
    def linux() -> Self:
        return Self(Self.LINUX)

    @staticmethod
    def reboot() -> Self:
        return Self(Self.REBOOT)

    @staticmethod
    def probe() -> Self:
        return Self(Self.PROBE)

    @staticmethod
    def repair() -> Self:
        return Self(Self.REPAIR)

    @staticmethod
    def all() -> List[Kind]:
        """The six kinds, in cutover order (`Kind::ALL`)."""
        var out = List[Kind]()
        for number in range(Self.MACOS, Self.REPAIR + 1):
            out.append(Kind(number))
        return out^

    @staticmethod
    def from_wire(wire: Int) -> Optional[Kind]:
        """The kind of wire number `wire`; none for 0 and for anything not 1..6."""
        if wire < Self.MACOS or wire > Self.REPAIR:
            return None
        return Optional[Kind](Kind(wire))

    def wire(self) -> MaintenanceKind:
        """The proto enum value of the kind."""
        return MaintenanceKind(self.value)

    def name(self) -> String:
        """The word of the kind: macos, xcode, linux, reboot, probe, repair."""
        if self.value == Self.MACOS:
            return String("macos")
        if self.value == Self.XCODE:
            return String("xcode")
        if self.value == Self.LINUX:
            return String("linux")
        if self.value == Self.REBOOT:
            return String("reboot")
        if self.value == Self.PROBE:
            return String("probe")
        if self.value == Self.REPAIR:
            return String("repair")
        return String()

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """The `name()`."""
        writer.write(self.name())


struct ParamsError(Copyable, Equatable, Movable, Writable):
    """Why the parameters are no run's."""

    comptime READ: Int = 0
    comptime TOO_LARGE: Int = 1
    comptime NOT_MAINTAIN: Int = 2
    comptime RUN_ID: Int = 3
    comptime KIND_COUNT: Int = 4
    comptime UNKNOWN_KIND: Int = 5
    comptime DUPLICATE_KIND: Int = 6
    var kind: Int
    """Which refusal this is."""
    var text: String
    """`READ`: why the source could not be read."""
    var count: Int
    """`KIND_COUNT`: how many kinds were given."""
    var duplicate: Kind
    """`DUPLICATE_KIND`: the kind given twice."""

    def __init__(out self, kind: Int, text: String, count: Int, duplicate: Kind):
        self.kind = kind
        self.text = text.copy()
        self.count = count
        self.duplicate = duplicate

    @staticmethod
    def read(text: String) -> Self:
        return Self(Self.READ, text, 0, Kind(0))

    @staticmethod
    def too_large() -> Self:
        return Self(Self.TOO_LARGE, String(), 0, Kind(0))

    @staticmethod
    def not_maintain() -> Self:
        return Self(Self.NOT_MAINTAIN, String(), 0, Kind(0))

    @staticmethod
    def run_id() -> Self:
        return Self(Self.RUN_ID, String(), 0, Kind(0))

    @staticmethod
    def kind_count(count: Int) -> Self:
        return Self(Self.KIND_COUNT, String(), count, Kind(0))

    @staticmethod
    def unknown_kind() -> Self:
        return Self(Self.UNKNOWN_KIND, String(), 0, Kind(0))

    @staticmethod
    def duplicate_kind(kind: Kind) -> Self:
        return Self(Self.DUPLICATE_KIND, String(), 0, kind)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.count == other.count
            and self.duplicate == other.duplicate
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.READ:
            writer.write("the parameters could not be read: ", self.text)
        elif self.kind == Self.TOO_LARGE:
            writer.write("the parameters are more than ", MAX_PARAMS_BYTES, " bytes")
        elif self.kind == Self.NOT_MAINTAIN:
            writer.write("the parameters are not the JSON of a ", MAINTAIN_MESSAGE)
        elif self.kind == Self.RUN_ID:
            writer.write("run_id is not 1 to ", MAX_RUN_ID, " bytes")
        elif self.kind == Self.KIND_COUNT:
            writer.write("kinds holds ", self.count, " entries, not 1 to ", MAX_KINDS)
        elif self.kind == Self.UNKNOWN_KIND:
            writer.write("kinds holds a kind this hook does not know")
        else:
            writer.write("kinds holds ", self.duplicate, " twice")


def _decode(bytes: List[UInt8]) raises ParamsError -> Maintain:
    """The `Maintain` the JSON `bytes` hold; every failure of the parser or of the decoder is `NOT_MAINTAIN`."""
    try:
        var value = parse_json_bytes(bytes)
        var decoder = JsonDecoder(value^, UnknownFields.ignore(), String("$"))
        return Maintain.decode[JsonDecoder](decoder)
    except:
        raise ParamsError.not_maintain()


def _insert_sorted(mut kinds: List[Kind], kind: Kind):
    """Puts `kind` in `kinds`, which are in ascending order, at its place."""
    var at = len(kinds)
    for i in range(len(kinds)):
        if kind < kinds[i]:
            at = i
            break
    kinds.insert(at, kind)


struct MaintainParams(Copyable, Movable):
    """The parameters of one run's hook: the `Maintain`, its kinds checked, sorted and unique."""

    var _maintain: Maintain
    var _kinds: List[Kind]

    def __init__(out self, var maintain: Maintain, var kinds: List[Kind]):
        """Unchecked: use `new`."""
        self._maintain = maintain^
        self._kinds = kinds^

    @staticmethod
    def read[S: ParamsInput](source: S) raises ParamsError -> MaintainParams:
        """Reads at most `MAX_PARAMS_BYTES + 1` bytes of `source` (`READ` with the IoError's text on failure; `TOO_LARGE` past
        the bound), then `from_bytes`."""
        var bytes: List[UInt8]
        try:
            bytes = source.read_at_most(MAX_PARAMS_BYTES + 1)
        except e:
            raise ParamsError.read(e.message)
        return MaintainParams.from_bytes(bytes)

    @staticmethod
    def from_bytes(bytes: List[UInt8]) raises ParamsError -> MaintainParams:
        """`TOO_LARGE` over the bound; decodes the JSON (`NOT_MAINTAIN` on any failure); then `new`."""
        if len(bytes) > MAX_PARAMS_BYTES:
            raise ParamsError.too_large()
        return MaintainParams.new(_decode(bytes))

    @staticmethod
    def new(var maintain: Maintain) raises ParamsError -> MaintainParams:
        """Checks run id (1..`MAX_RUN_ID` bytes, `RUN_ID`), kind count (1..`MAX_KINDS`, `KIND_COUNT`), then each kind in the
        order given: unknown `UNKNOWN_KIND`, repeated `DUPLICATE_KIND`; the first wrong entry wins. Any `linux_scope` number is
        accepted."""
        var run_id_bytes = maintain.run_id.byte_length()
        if run_id_bytes < 1 or run_id_bytes > MAX_RUN_ID:
            raise ParamsError.run_id()
        var count = len(maintain.kinds)
        if count < 1 or count > MAX_KINDS:
            raise ParamsError.kind_count(count)
        var kinds = List[Kind]()
        for i in range(count):
            var found = Kind.from_wire(maintain.kinds[i].number())
            if not found:
                raise ParamsError.unknown_kind()
            var kind = found.value()
            for seen in kinds:
                if seen == kind:
                    raise ParamsError.duplicate_kind(kind)
            _insert_sorted(kinds, kind)
        return MaintainParams(maintain^, kinds^)

    def run_id(self) -> String:
        """The run's id."""
        return self._maintain.run_id.copy()

    def kinds(self) -> List[Kind]:
        """The kinds, in cutover order (ascending wire number)."""
        return self._kinds.copy()

    def maintain(self) -> Maintain:
        """A copy of the `Maintain` as read (kinds in the order given)."""
        return self._maintain.copy()


def maintain_of(run_id: String, kinds: List[MaintenanceKind]) -> Maintain:
    """A `Maintain` of `run_id` and `kinds`: action 0, scope 0, no drain deadline, mac path 0, no xcodes, "" default,
    return_secs 0, macos_major False."""
    return Maintain(
        run_id.copy(),
        MaintainAction(0),
        kinds.copy(),
        LinuxScope(0),
        None,
        MacosPath(0),
        List[XcodeEntry](),
        List[String](),
        String(),
        UInt64(0),
        False,
    )
