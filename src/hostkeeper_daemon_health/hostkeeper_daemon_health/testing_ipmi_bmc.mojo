# =============================================================================
# testing_ipmi_bmc.mojo -- the fake BMC and the rig the tests of the SEL source stand on.
# =============================================================================
#
# The port of the fake and the rig of crates/hostkeeper-daemon/src/sel_source_tests.rs: a BMC (`FakeBmc`) that answers the
# requests of the table from the SEL and SDR fixtures of `fixtures/sel` and `fixtures/sdr` (entries written byte for byte from
# the IPMI 2.0 tables, with generic sensor names), a rig (`Rig`) that reads it with a `SelReader` over a scratch directory as
# the health keeper would hold what the reader gives, the fixtures' parser and the helpers that compare records. No device, no
# BMC, no real clock: every time is a number the test gives.
#
# Deviations from the Rust:
#   * The Rust rig holds a real `HealthKeeper` over its state directory and runs `hardware_sources::poll`; the keeper and that
#     worker belong to the health core (a group of this package that this one does not import), so the rig does what the worker
#     does with a read and nothing else: it keeps the mark the read gave when it gave one (the keeper's `record`), holds the
#     records, which `take_held` empties (the keeper's `written`), and keeps the status and reason (the source's state).
#     The keeper's own part (its history marking of a source's first read, its cut of each text to its bound, the order of
#     the records it sends) is the keeper's tests', not this source's.
#   * The fake BMC is a handle (its copies share one state behind an `ArcPointer`) whose fields a test sets directly; the
#     Rust sets them in a closure under a lock (`with`). No test here runs threads.
#   * The errors a BMC that is down fails with carry the texts of Rust's `io::Error::from(kind)` (`entity not found`,
#     `timed out`, `permission denied`, `broken pipe`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)

from hostkeeper_steps._sys import IoError, read_text, write_private

from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.ipmi import BmcPort, BmcRequest
from hostkeeper_daemon_health.sel import FIRST_RECORD, LAST_RECORD
from hostkeeper_daemon_health.sel_mark import SelMark
from hostkeeper_daemon_health.sel_source import NOT_PRESENT, SOURCE, SelReader
from hostkeeper_daemon_health.testing_ipmi import bytes_of
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime INCIDENT_ERASED: UInt32 = 1_790_000_000
"""The incident's SEL was last erased at this second."""
comptime INCIDENT_BOOT: UInt64 = 1_795_662_100
"""The incident host's boot after the fault."""
comptime INCIDENT_READ: UInt64 = 1_795_662_540
"""When the incident host's SEL is read, after that boot."""
comptime KINDS_ERASED: UInt32 = 1_795_000_000
"""The kinds fixture's SEL was last erased at this second."""
comptime KINDS_T: UInt64 = 1_795_600_800
"""The first second of the kinds fixture's entries ..."""
comptime KINDS_BOOT: UInt64 = KINDS_T + 15
"""... and the boot it is read in (15 seconds in)."""

comptime INCIDENT_SEL_FILE = "fixtures/sel/incident.sel"
comptime KINDS_SEL_FILE = "fixtures/sel/kinds.sel"
comptime NAMES_SDR_FILE = "fixtures/sdr/names.sdr"

comptime MEMORY = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime CPU = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime THERMAL = HardwareComponent.HARDWARE_COMPONENT_THERMAL
comptime POWER = HardwareComponent.HARDWARE_COMPONENT_POWER
comptime BOARD = HardwareComponent.HARDWARE_COMPONENT_BOARD
comptime HOST = HardwareComponent.HARDWARE_COMPONENT_HOST
comptime INFO = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime WARNING = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime CRITICAL = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
comptime EVENT = HardwareEventState.HARDWARE_EVENT_STATE_EVENT
comptime ASSERTED = HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED
comptime DEASSERTED = HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED


def not_found() -> IoError:
    """Rust's `io::Error::from(ErrorKind::NotFound)`."""
    return IoError.own(IoError.NOT_FOUND, "entity not found")


def timed_out() -> IoError:
    """Rust's `io::Error::from(ErrorKind::TimedOut)`."""
    return IoError.own(IoError.OTHER, "timed out")


def permission_denied() -> IoError:
    """Rust's `io::Error::from(ErrorKind::PermissionDenied)`."""
    return IoError.own(IoError.PERMISSION_DENIED, "permission denied")


def broken_pipe() -> IoError:
    """Rust's `io::Error::from(ErrorKind::BrokenPipe)`."""
    return IoError.own(IoError.OTHER, "broken pipe")


def hex_bytes(text: String) -> List[UInt8]:
    """The bytes of a line of hex bytes split by white space."""
    var out = List[UInt8]()
    var value = 0
    var digits = 0
    var raw = text.as_bytes()
    for i in range(len(raw) + 1):
        var b = raw[i] if i < len(raw) else UInt8(0x20)
        if b == 0x20 or b == 0x09 or b == 0x0D:
            if digits > 0:
                out.append(UInt8(value))
                value = 0
                digits = 0
        elif b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            value = value * 16 + Int(b) - ord("0")
            digits += 1
        else:
            value = value * 16 + Int(b | 0x20) - ord("a") + 10
            digits += 1
    return out^


def fixture(text: String) -> List[List[UInt8]]:
    """The records of a fixture: one per line of hex bytes, `#` lines are comments, blank lines are passed over."""
    var out = List[List[UInt8]]()
    for line in text.split("\n"):
        var l = String(line)
        if l.startswith("#"):
            continue
        var bytes = hex_bytes(l)
        if len(bytes) > 0:
            out.append(bytes^)
    return out^


def read_fixture(path: String) raises IoError -> List[List[UInt8]]:
    """The records of the fixture file `path`."""
    return fixture(read_text(path))


def record_id(record: List[UInt8]) -> UInt16:
    """The record id the first two bytes of `record` give."""
    return UInt16(record[0]) | (UInt16(record[1]) << 8)


def with_id(record: List[UInt8], id: UInt16) -> List[UInt8]:
    """`record` with its first two bytes set to `id`."""
    var out = record.copy()
    out[0] = UInt8(id & 0xFF)
    out[1] = UInt8(id >> 8)
    return out^


def walk(records: List[List[UInt8]], id: UInt16) -> List[UInt8]:
    """The answer to a `Get SEL Entry` or `Get SDR` of `id` in `records`: the next id and the record, or "not present"."""
    var at = -1
    if id == FIRST_RECORD:
        if len(records) > 0:
            at = 0
    else:
        for i in range(len(records)):
            if record_id(records[i]) == id:
                at = i
                break
    var out = List[UInt8]()
    if at < 0:
        out.append(NOT_PRESENT)
        return out^
    var next = LAST_RECORD
    if at + 1 < len(records):
        next = record_id(records[at + 1])
    out.append(UInt8(0))
    out.append(UInt8(next & 0xFF))
    out.append(UInt8(next >> 8))
    out.extend(records[at].copy())
    return out^


def _le(value: UInt64, bytes: Int, mut out: List[UInt8]):
    for i in range(bytes):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))


struct _Code(Copyable, Movable):
    var netfn: UInt8
    var cmd: UInt8
    var code: UInt8
    var bytes: List[UInt8]

    def __init__(out self, netfn: UInt8, cmd: UInt8, code: UInt8, var bytes: List[UInt8]):
        self.netfn = netfn
        self.cmd = cmd
        self.code = code
        self.bytes = bytes^


struct BmcState(Movable):
    """What a `FakeBmc` is set to answer and what it was asked."""

    var down: Optional[IoError]
    """What every request fails with, when set: no device, a BMC that does not answer."""
    var answer: List[_Code]
    """An answer given in place of the BMC's, by command (a short or an empty one)."""
    var refuse: List[_Code]
    """The completion code a command is refused with."""
    var refuse_entry: List[Tuple[UInt16, UInt8]]
    """The completion code a SEL entry is refused with, by record id."""
    var refuse_sdr: List[Tuple[UInt16, UInt8]]
    """The completion code an SDR record is refused with, by record id."""
    var sel: List[List[UInt8]]
    var added: UInt32
    var erased: UInt32
    var sdr: List[List[UInt8]]
    var sdr_added: UInt32
    var asked: List[BmcRequest]

    def __init__(out self):
        self.down = Optional[IoError]()
        self.answer = List[_Code]()
        self.refuse = List[_Code]()
        self.refuse_entry = List[Tuple[UInt16, UInt8]]()
        self.refuse_sdr = List[Tuple[UInt16, UInt8]]()
        self.sel = List[List[UInt8]]()
        self.added = 0
        self.erased = 0
        self.sdr = List[List[UInt8]]()
        self.sdr_added = 0
        self.asked = List[BmcRequest]()


struct FakeBmc(BmcPort, Copyable, Movable):
    """A BMC a test sets. Its copies are one BMC."""

    var s: ArcPointer[BmcState]

    def __init__(out self):
        self.s = ArcPointer[BmcState](BmcState())

    @staticmethod
    def holding(sel: List[List[UInt8]], erased: UInt32, sdr: List[List[UInt8]]) -> Self:
        """A BMC whose SEL holds `sel`, last erased at `erased`, and whose SDR is `sdr`."""
        var bmc = Self()
        bmc.s[].sel = sel.copy()
        bmc.s[].added = erased + 1
        bmc.s[].erased = erased
        bmc.s[].sdr = sdr.copy()
        bmc.s[].sdr_added = 1_794_000_000
        return bmc^

    def answer_with(self, netfn: UInt8, cmd: UInt8, var bytes: List[UInt8]):
        """Answers `bytes` to the command in place of the BMC's own answer."""
        self.s[].answer.append(_Code(netfn, cmd, 0, bytes^))

    def refuse_with(self, netfn: UInt8, cmd: UInt8, code: UInt8):
        """Refuses the command with `code`."""
        self.s[].refuse.append(_Code(netfn, cmd, code, List[UInt8]()))

    def asked(self) -> List[BmcRequest]:
        """The requests asked since the last call."""
        var out = self.s[].asked.copy()
        self.s[].asked = List[BmcRequest]()
        return out^

    def ask(self, request: BmcRequest) raises IoError -> List[UInt8]:
        self.s[].asked.append(request.copy())
        if self.s[].down:
            raise self.s[].down.value().copy()
        var command = request.command()
        for i in range(len(self.s[].answer)):
            if self.s[].answer[i].netfn == command[0] and self.s[].answer[i].cmd == command[1]:
                return self.s[].answer[i].bytes.copy()
        for i in range(len(self.s[].refuse)):
            if self.s[].refuse[i].netfn == command[0] and self.s[].refuse[i].cmd == command[1]:
                return bytes_of(Int(self.s[].refuse[i].code))
        var out = List[UInt8]()
        if request.kind == BmcRequest.DEVICE_ID:
            out.extend(bytes_of(0, 0x20, 0x81, 0x03, 0x45, 0x02, 0xBF, 0x57, 0x01, 0, 0x23, 0))
        elif request.kind == BmcRequest.SEL_INFO:
            out.extend(bytes_of(0, 0x51))
            _le(UInt64(len(self.s[].sel)), 2, out)
            out.extend(bytes_of(0xFF, 0xFF))
            _le(UInt64(self.s[].added), 4, out)
            _le(UInt64(self.s[].erased), 4, out)
            out.append(0x02)
        elif request.kind == BmcRequest.SEL_ENTRY:
            for i in range(len(self.s[].refuse_entry)):
                if self.s[].refuse_entry[i][0] == request.id:
                    return bytes_of(Int(self.s[].refuse_entry[i][1]))
            return walk(self.s[].sel, request.id)
        elif request.kind == BmcRequest.SDR_INFO:
            out.extend(bytes_of(0, 0x51))
            _le(UInt64(len(self.s[].sdr)), 2, out)
            out.extend(bytes_of(0xFF, 0xFF))
            _le(UInt64(self.s[].sdr_added), 4, out)
            out.extend(bytes_of(0, 0, 0, 0, 0))
        else:
            for i in range(len(self.s[].refuse_sdr)):
                if self.s[].refuse_sdr[i][0] == request.id:
                    return bytes_of(Int(self.s[].refuse_sdr[i][1]))
            return walk(self.s[].sdr, request.id)
        return out^


def status_name(status: SourceStatus) -> String:
    """The word a source status is told by."""
    if status.value == SourceStatus.SOURCE_STATUS_OK:
        return "ok"
    if status.value == SourceStatus.SOURCE_STATUS_UNSUPPORTED:
        return "unsupported"
    return "unreadable"


struct Rig(Movable):
    """A reader of a fake BMC and what the health keeper would hold of what it reads, in the boot begun at `boot_unix` (0: a
    boot whose `/proc/stat` cannot be read)."""

    var reader: SelReader[FakeBmc]
    var mark_text: Optional[String]
    """The mark the source last kept."""
    var events: List[HardwareEvent]
    """Every record held, in the order held."""
    var status: SourceStatus
    var reason: String
    var dir: Scratch
    var stat: String

    def __init__(out self, var dir: Scratch, var reader: SelReader[FakeBmc], stat: String):
        self.reader = reader^
        self.mark_text = Optional[String]()
        self.events = List[HardwareEvent]()
        self.status = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
        self.reason = String()
        self.stat = stat.copy()
        self.dir = dir^

    @staticmethod
    def new(name: String, bmc: FakeBmc, boot_unix: UInt64) raises IoError -> Self:
        """A rig over a new scratch directory `name`, the kernel's `/proc/stat` a file in it saying the boot began at
        `boot_unix` (none written for 0)."""
        var dir = Scratch.new(name)
        var stat = dir.join("proc-stat")
        if boot_unix != 0:
            var text = "cpu  1 2 3\nbtime " + String(boot_unix) + "\n"
            write_private(stat, text.as_bytes())
        return Self(dir^, SelReader(bmc.copy(), stat), stat)

    def absorb(mut self, var read: SourceRead):
        """Keeps what a read gave as the keeper does: the mark when it gave one, the records, the state."""
        if read.mark:
            self.mark_text = read.mark.copy()
        self.events.extend(read.events.copy())
        self.status = read.status.copy()
        self.reason = read.reason.copy()

    def poll(mut self, now: UInt64) -> UInt64:
        """One read at `now`: the seconds the worker waits before the next."""
        self.absorb(self.reader.read(self.mark_text.copy(), now))
        return self.reader.every_secs()

    def held(self) -> List[HardwareEvent]:
        """Every record held, in the order held."""
        return self.events.copy()

    def take_held(mut self) -> List[HardwareEvent]:
        """The records held, then each written, so the next read's are the new ones."""
        var out = self.events.copy()
        self.events = List[HardwareEvent]()
        return out^

    def state(self) -> String:
        """What the source last said: its status, and its reason when it gave one."""
        if self.reason.byte_length() == 0:
            return status_name(self.status)
        return status_name(self.status) + ": " + self.reason

    def mark(self) -> SelMark:
        """The mark the source kept."""
        var parsed = SelMark.parse(self.mark_text.value())
        return parsed.value().copy()


def sel_record(
    id: String,
    time_unix: UInt64,
    of_previous_boot: Bool,
    component: Int,
    subject: String,
    severity: Int,
    state: Int,
    code: String,
    message: String,
    raw: String,
    about: String,
) -> HardwareEvent:
    """A record of the SEL, as the reader makes it."""
    return HardwareEvent(
        id.copy(),
        time_unix,
        of_previous_boot,
        HardwareComponent(component),
        subject.copy(),
        HardwareSeverity(severity),
        HardwareEventState(state),
        String(SOURCE),
        code.copy(),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


def describe(event: HardwareEvent) -> String:
    """A record as one line of its twelve fields: what a test compares records by."""
    return (
        "id="
        + event.event_id
        + " time="
        + String(event.time_unix)
        + " before="
        + String(event.of_previous_boot)
        + " component="
        + String(event.component.value)
        + " subject="
        + event.subject
        + " severity="
        + String(event.severity.value)
        + " state="
        + String(event.state.value)
        + " source="
        + event.source
        + " code="
        + event.code
        + " message="
        + event.message
        + " raw="
        + event.raw
        + " about="
        + event.about
    )


def incident_bmc() -> FakeBmc:
    """The incident host's BMC: the incident fixture's SEL, erased at `INCIDENT_ERASED`, and the SDR's names."""
    try:
        return FakeBmc.holding(read_fixture(INCIDENT_SEL_FILE), INCIDENT_ERASED, read_fixture(NAMES_SDR_FILE))
    except e:
        return FakeBmc()


def kinds_bmc() -> FakeBmc:
    """The BMC of the kinds fixture: its SEL, erased at `KINDS_ERASED`, and the SDR's names."""
    try:
        return FakeBmc.holding(read_fixture(KINDS_SEL_FILE), KINDS_ERASED, read_fixture(NAMES_SDR_FILE))
    except e:
        return FakeBmc()


def kinds_records() -> List[List[UInt8]]:
    """The records of the kinds fixture."""
    try:
        return read_fixture(KINDS_SEL_FILE)
    except e:
        return List[List[UInt8]]()


def with_time(record: List[UInt8], at: UInt64) -> List[UInt8]:
    """`record` with its time set to `at`."""
    var out = record.copy()
    for i in range(4):
        out[3 + i] = UInt8((at >> UInt64(8 * i)) & 0xFF)
    return out^


def asked_text(asked: List[BmcRequest]) -> String:
    """The requests as one line of their Debug texts."""
    var out = String()
    for i in range(len(asked)):
        if i > 0:
            out += ", "
        out += String(asked[i])
    return out^


struct FailingBmc(BmcPort, Copyable, Movable):
    """A BMC that fails one request of its inner BMC with `timed out`."""

    var inner: FakeBmc
    var fails: BmcRequest

    def __init__(out self, inner: FakeBmc, fails: BmcRequest):
        self.inner = inner.copy()
        self.fails = fails.copy()

    def ask(self, request: BmcRequest) raises IoError -> List[UInt8]:
        if request == self.fails:
            raise timed_out()
        return self.inner.ask(request)
