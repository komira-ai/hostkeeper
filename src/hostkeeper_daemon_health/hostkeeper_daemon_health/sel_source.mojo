# =============================================================================
# sel_source.mojo -- the BMC's event log as a source of the host's hardware health.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_source.rs (docs/design/host-health-alerts.md sections 3.1, 4.4 and 4.5):
# `SelReader`, a `HardwareSource` of token `sel`, asks the BMC through `BmcPort` (on a host, `DevIpmi` over `/dev/ipmi0`),
# normalizes each new SEL entry with `decode`, its sensor named by the SDR, and gives the records and its state to the health
# keeper through `hardware_sources`, which runs it on a worker of its own on a Linux host. It reads only: the requests it can
# send are the table of `BmcRequest`.
#
# **Each read** first asks `Get Device ID`. A host with no device, or one whose BMC does not answer, is a host with no BMC; on
# the second such read in a row the reader makes one `bmc_missing` record (`host`, `warning`, `asserted`), and when a BMC
# answers again its `deasserted` record (`about` the assertion). A daemon that may not open the device (not root) is no answer
# about the BMC, and raises nothing. Then `Get SEL Info`: when the count, the last addition and the last erase are those of
# the read before, nothing else is asked. Else the entries after the last one read are read with `Get SEL Entry` (reservation
# 0, whole records), from the first when the SEL was erased since (a new erase time, or fewer entries), when the last one read
# is gone, and at the SEL's first read on the host, whose entries older than `HISTORY_SECS` are history (the keeper marks them
# at the source's first read; the reader marks them itself when an earlier read of a host with no BMC was that first read).
# At most `MAX_WALK` entries are read at once; the rest at the next read. The SDR is read again (`Get SDR Repository Info`,
# then `Get SDR` of each record) only when its last addition or erase changed; an SDR that cannot be read names the sensors by
# type and number. An entry that is not 16 bytes is passed over.
#
# **Records.** Each entry is one record, `source` `sel`, its `event_id` `sel:<record id>@<the SEL's last erase time>` (the
# SEL's record ids start again after an erase), `of_previous_boot` when its time is before the boot began. A condition's entry
# is `asserted`, and its deassertion `deasserted`, `about` the assertion of the same sensor and offset when the reader saw it.
# The corrected errors of one subject in one hour are one `info` record that counts them, made once the hour is over (or at
# once, for entries whose time the BMC does not know), its `event_id` that of the hour's first entry, its `raw` the hour's last.
#
# **Source state.** `ok` after a read; `unsupported` with no device; `unreadable` with its reason when the BMC does not answer,
# refuses, answers short or the daemon may not open the device. After a read that failed the next waits twice as long, up to
# `MAX_WAIT_SECS`; after one that did not, `POLL_SECS`.
#
# **Mark.** What the reader must remember across a restart of the daemon is the source's mark in the state file, its own JSON
# (`SelMark`, in `sel_mark`): whether the SEL was ever read, its count, last addition and erase, the last record id read, the
# conditions not yet deasserted, the hours of corrected errors not yet over, and the open `bmc_missing` assertion. A read that
# changes none of it and makes no record leaves the mark as it was.
#
# Deviations from the Rust:
#   * `SelReader` is generic over its port (`SelReader[P: BmcPort]`), not a box of one; `Result<_, Failed>` is `raises Failed`,
#     whose `write_to` is the reason; `io::Result` is `raises IoError`.
#   * The mark's JSON is `sel_mark`'s, written and read by hand to the bytes `serde_json` writes and the values it reads.
#   * `SelMark` and `Bucket` are in `sel_mark` (this file would pass the size the review allows); `MAX_OPEN` and the
#     rest of the bounds are here.
#   * `failures` is capped at 1000 (the Rust saturates at `u32::MAX`): the wait is the same from the third failure on.
#   * The boot time is read at the first read from the stat path the reader is given, as `parse_boot_time` reads it (the shared
#     `boot_time` module): an unreadable file is a boot not known (0).
# =============================================================================

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)

from hostkeeper_steps._sys import IoError, read_text

from hostkeeper_daemon_health.boot_time import parse_boot_time
from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX, HISTORY_SECS, HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_MESSAGE, cut
from hostkeeper_daemon_health.ipmi import IPMI_DEVICE, BmcPort, BmcRequest
from hostkeeper_daemon_health.sdr import SdrInfo, SensorNames, parse_info as parse_sdr_info
from hostkeeper_daemon_health.sel import (
    FIRST_RECORD,
    LAST_RECORD,
    SelInfo,
    SelRecord,
    decode,
    parse_info,
    split_next,
)
from hostkeeper_daemon_health.sel_mark import Bucket, SelMark
from hostkeeper_daemon_health.sel_tables import Kind, hex_pad

comptime SOURCE = "sel"
"""The source's token: the records' `source` and the source state's."""

comptime POLL_SECS: UInt64 = 60
"""The wait after a read that did not fail."""

comptime MAX_WAIT_SECS: UInt64 = 300
"""The longest wait, after reads that failed."""

comptime MISSES_TO_MISSING: Int = 2
"""The reads in a row with no BMC that make one `bmc_missing` record."""

comptime MAX_WALK: Int = 4096
"""The most SEL entries one read asks for."""

comptime MAX_SDR: Int = 1024
"""The most SDR records one read of the SDR asks for."""

comptime MAX_OPEN: Int = 128
"""The most conditions the mark keeps open; past it the first by key is forgotten, so its deassertion names no assertion."""

comptime NOT_PRESENT: UInt8 = 0xCB
"""The completion code "requested sensor, data, or record not present"."""

comptime HOUR: UInt64 = 3600

comptime _MAX_FAILURES: Int = 1000


struct Failed(Copyable, Movable, Writable):
    """Why a read stopped: the source's state and reason."""

    var status: SourceStatus
    var reason: String

    def __init__(out self, status: SourceStatus, reason: String):
        self.status = status.copy()
        self.reason = reason.copy()

    @staticmethod
    def unreadable(reason: String) -> Self:
        return Self(SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), reason)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


struct Asked(Copyable, Movable):
    """What a request came to: its data, the completion code it was refused with, or the failure to ask."""

    comptime DATA: Int = 0
    comptime REFUSED: Int = 1
    comptime FAILED: Int = 2

    var kind: Int
    var data: List[UInt8]
    var code: UInt8
    var error: IoError

    def __init__(out self, kind: Int, var data: List[UInt8], code: UInt8, error: IoError):
        self.kind = kind
        self.data = data^
        self.code = code
        self.error = error.copy()


struct EntryRead(Copyable, Movable):
    """The answer to `Get SEL Entry`: whether the BMC has the entry, the id after it and the entry's bytes."""

    var present: Bool
    var next: UInt16
    var record: List[UInt8]

    def __init__(out self, present: Bool, next: UInt16, var record: List[UInt8]):
        self.present = present
        self.next = next
        self.record = record^


def _hex2(code: UInt8) -> String:
    return hex_pad(UInt64(code), 2)


def _event(
    event_id: String,
    time_unix: UInt64,
    of_previous_boot: Bool,
    component: HardwareComponent,
    subject: String,
    severity: HardwareSeverity,
    state: HardwareEventState,
    code: String,
    message: String,
    raw: String,
    about: String,
) -> HardwareEvent:
    """A record of the SEL source."""
    return HardwareEvent(
        event_id.copy(),
        time_unix,
        of_previous_boot,
        component.copy(),
        subject.copy(),
        severity.copy(),
        state.copy(),
        String(SOURCE),
        code.copy(),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


def _before_boot(time_unix: UInt64, boot_unix: UInt64) -> Bool:
    return time_unix != 0 and boot_unix != 0 and time_unix < boot_unix


def own_id(bytes: List[UInt8], asked: UInt16) -> UInt16:
    """The record id `bytes` give themselves, which is `asked` but for the first entry (asked as `FIRST_RECORD`); `asked` for an
    entry too short to give one."""
    if len(bytes) < 2:
        return asked
    return UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)


def counted(bucket: Bucket, boot_unix: UInt64) -> HardwareEvent:
    """The record of `bucket`'s corrected errors."""
    var told = bucket.counted.copy()
    if bucket.count == 1 and told.endswith("s"):
        var shorter = String(told[byte=0 : told.byte_length() - 1])
        told = shorter^
    var when = String() if bucket.hour == 0 else String(" in the hour")
    return _event(
        "sel:" + hex_pad(UInt64(bucket.first_id), 4) + "@" + String(bucket.erased),
        bucket.time_unix,
        _before_boot(bucket.time_unix, boot_unix),
        HardwareComponent(bucket.component),
        bucket.subject,
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        bucket.code,
        String(bucket.count) + " " + told + " on " + bucket.subject + when,
        bucket.raw,
        String(),
    )


def take(
    record: SelRecord,
    names: SensorNames,
    erased: UInt32,
    boot_unix: UInt64,
    mut mark: SelMark,
    mut events: List[HardwareEvent],
):
    """Takes the entry `record` into `events` or into the hours of corrected errors of `mark`, its sensor named by `names`, the
    SEL last erased at `erased`, the boot begun at `boot_unix`."""
    var decoded = decode(record, names)
    var time_unix = record.time.unix()
    var event_id = "sel:" + hex_pad(UInt64(record.id), 4) + "@" + String(erased)
    var state = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT)
    var about = String()
    if decoded.deassertion:
        state = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED)
        var closed = mark.open_remove(decoded.condition)
        if closed:
            about = closed.value().copy()
    elif decoded.kind == Kind.CORRECTED:
        var hour = UInt64(0)
        if time_unix != 0:
            hour = time_unix - time_unix % HOUR
        var key = decoded.code + "/" + decoded.subject
        var at = mark.corrected_index(key)
        if at >= 0 and mark.corrected[at].hour != hour:
            var done = mark.corrected_take(key)
            events.append(counted(done.value(), boot_unix))
            at = -1
        if at < 0:
            var bucket = Bucket()
            bucket.hour = hour
            bucket.erased = erased
            bucket.first_id = record.id
            bucket.time_unix = time_unix
            bucket.component = decoded.component.number()
            bucket.code = decoded.code.copy()
            bucket.subject = decoded.subject.copy()
            bucket.counted = String("corrected errors")
            if decoded.counted:
                bucket.counted = decoded.counted.value().copy()
            mark.corrected_insert(key, bucket^)
            at = mark.corrected_index(key)
        mark.corrected[at].count += 1
        mark.corrected[at].raw = decoded.raw.copy()
        return
    elif decoded.kind == Kind.CONDITION:
        state = HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)
        if len(mark.open_keys) >= MAX_OPEN and mark.open_index(decoded.condition) < 0:
            mark.open_pop_first()
        mark.open_insert(decoded.condition, event_id)
    events.append(
        _event(
            event_id,
            time_unix,
            _before_boot(time_unix, boot_unix),
            decoded.component,
            decoded.subject,
            decoded.severity,
            state,
            decoded.code,
            decoded.message,
            decoded.raw,
            about,
        )
    )


def as_history(mut event: HardwareEvent, now: UInt64):
    """`event`, of the SEL's first read on the host read at `now`, as history when its time is known and older than
    `HISTORY_SECS`: `info`, its message starting `HISTORY_PREFIX`."""
    if event.time_unix != 0 and event.time_unix + HISTORY_SECS < now:
        event.severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)
        event.message = cut(String(HISTORY_PREFIX) + event.message, MAX_MESSAGE)


struct SelReader[P: BmcPort](HardwareSource, Movable):
    """The reader of the BMC's event log (the module's doc)."""

    var port: Self.P
    var stat: String
    """The kernel's `/proc/stat`, whose `btime` says when the boot began."""
    var boot_unix: Optional[UInt64]
    """When the boot the daemon runs in began, Unix seconds (0 when not known); read from `stat` at the first read."""
    var misses: Int
    """The reads in a row that found no BMC."""
    var failures: Int
    """The reads in a row that failed."""
    var names: SensorNames
    var sdr: Optional[SdrInfo]
    """The SDR's state when `names` was read whole."""

    def __init__(out self, var port: Self.P, stat: String):
        """The reader of the BMC behind `port`, in the boot whose start the `btime` of `stat` (the kernel's `/proc/stat`)
        gives, read at the first read; 0, not known, when it cannot be read."""
        self.port = port^
        self.stat = stat.copy()
        self.boot_unix = Optional[UInt64]()
        self.misses = 0
        self.failures = 0
        self.names = SensorNames()
        self.sdr = Optional[SdrInfo]()

    def name(self) -> String:
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        """`POLL_SECS` after a read that did not fail; twice as long after each that did, up to `MAX_WAIT_SECS`."""
        var shift = self.failures if self.failures < 3 else 3
        var wait = POLL_SECS << UInt64(shift)
        return wait if wait < MAX_WAIT_SECS else MAX_WAIT_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        """One read at `now_unix` after the read that kept `mark` (the module's doc)."""
        if not self.boot_unix:
            var boot = UInt64(0)
            try:
                boot = parse_boot_time(read_text(self.stat))
            except:
                boot = 0
            self.boot_unix = Optional[UInt64](boot)
        var keeper_first = not Bool(mark)
        var before = SelMark()
        if mark:
            var parsed = SelMark.parse(mark.value())
            if parsed:
                before = parsed.value().copy()
        var kept = before.copy()
        var events = List[HardwareEvent]()
        var status = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
        var reason = String()
        try:
            self.present(now_unix, kept, events)
            self.read_sel(now_unix, keeper_first, kept, events)
            self.failures = 0
        except failed:
            if self.failures < _MAX_FAILURES:
                self.failures += 1
            status = failed.status.copy()
            reason = failed.reason.copy()
        var new_mark = Optional[String]()
        if kept != before:
            new_mark = Optional[String](kept.to_json())
        return SourceRead(status, reason^, new_mark^, events^)

    def _ask(self, request: BmcRequest) -> Asked:
        """`request`, its completion code split off."""
        var bytes = List[UInt8]()
        try:
            bytes = self.port.ask(request)
        except e:
            return Asked(Asked.FAILED, List[UInt8](), 0, e)
        if len(bytes) == 0:
            return Asked(
                Asked.FAILED, List[UInt8](), 0, IoError.own(IoError.INVALID_DATA, "an empty answer")
            )
        if bytes[0] != 0:
            return Asked(Asked.REFUSED, List[UInt8](), bytes[0], IoError.other(String()))
        var data = List[UInt8]()
        for i in range(1, len(bytes)):
            data.append(bytes[i])
        return Asked(Asked.DATA, data^, 0, IoError.other(String()))

    def present(mut self, now: UInt64, mut mark: SelMark, mut events: List[HardwareEvent]) raises Failed:
        """Whether a BMC answers `Get Device ID`, making `bmc_missing` or its end (the module's doc)."""
        var asked = self._ask(BmcRequest.device_id())
        if asked.kind == Asked.DATA:
            self.found(now, mark, events)
            return
        if asked.kind == Asked.REFUSED:
            self.found(now, mark, events)
            raise Failed.unreadable("the BMC refused Get Device ID (0x" + _hex2(asked.code) + ")")
        if asked.error.kind == IoError.PERMISSION_DENIED:
            raise Failed.unreadable("the daemon may not open " + String(IPMI_DEVICE))
        var failed: Failed
        var message: String
        var raw: String
        if asked.error.kind == IoError.NOT_FOUND:
            failed = Failed(
                SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED), String(IPMI_DEVICE) + " is absent"
            )
            message = (
                "No BMC device (" + String(IPMI_DEVICE) + " is absent); hardware events cannot be read"
            )
            raw = String(IPMI_DEVICE) + ": " + String(asked.error)
        else:
            failed = Failed.unreadable("the BMC does not answer Get Device ID")
            message = "No BMC answers; hardware events cannot be read"
            raw = "Get Device ID: " + String(asked.error)
        self.misses += 1
        if self.misses >= MISSES_TO_MISSING and mark.missing.byte_length() == 0:
            mark.missing = "bmc_missing@" + String(now)
            events.append(
                _event(
                    mark.missing,
                    now,
                    False,
                    HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_HOST),
                    "BMC",
                    HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
                    HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED),
                    "bmc_missing",
                    message,
                    raw,
                    String(),
                )
            )
        raise failed^

    def found(mut self, now: UInt64, mut mark: SelMark, mut events: List[HardwareEvent]):
        """A BMC answered: the misses end, and an open `bmc_missing` is deasserted."""
        self.misses = 0
        if mark.missing.byte_length() == 0:
            return
        var about = mark.missing.copy()
        mark.missing = String()
        events.append(
            _event(
                about + ":end",
                now,
                False,
                HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_HOST),
                "BMC",
                HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO),
                HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED),
                "bmc_missing",
                "A BMC answers again",
                "Get Device ID answered",
                about,
            )
        )

    def data(self, request: BmcRequest, what: String) raises Failed -> List[UInt8]:
        """The data of `request`, named `what` in a failure."""
        var asked = self._ask(request)
        if asked.kind == Asked.DATA:
            return asked.data.copy()
        if asked.kind == Asked.REFUSED:
            raise Failed.unreadable("the BMC refused " + what + " (0x" + _hex2(asked.code) + ")")
        raise Failed.unreadable(what + ": " + String(asked.error))

    def entry(self, id: UInt16) raises Failed -> EntryRead:
        """The SEL entry `id` and the id after it; not present when the BMC says it is not there."""
        var what = "Get SEL Entry 0x" + hex_pad(UInt64(id), 4)
        var asked = self._ask(BmcRequest.sel_entry(id))
        if asked.kind == Asked.REFUSED:
            if asked.code == NOT_PRESENT:
                return EntryRead(False, 0, List[UInt8]())
            raise Failed.unreadable("the BMC refused " + what + " (0x" + _hex2(asked.code) + ")")
        if asked.kind == Asked.FAILED:
            raise Failed.unreadable(what + ": " + String(asked.error))
        var split = split_next(asked.data)
        if not split:
            raise Failed.unreadable("a short answer to " + what)
        return EntryRead(True, split.value().next, split.value().record.copy())

    def read_sel(
        mut self, now: UInt64, keeper_first: Bool, mut mark: SelMark, mut events: List[HardwareEvent]
    ) raises Failed:
        """Reads the SEL entries not read before into `events` (the module's doc); `keeper_first` when this is the source's
        first read on the host, whose history the keeper marks."""
        var data = self.data(BmcRequest.sel_info(), "Get SEL Info")
        var parsed = parse_info(data)
        if not parsed:
            raise Failed.unreadable("a short answer to Get SEL Info")
        var info = parsed.value().copy()
        var fresh = not mark.sel_read
        mark.sel_read = True
        var same = mark.entries == info.entries and mark.added == info.added and mark.erased == info.erased
        if not fresh and same:
            self.flush(mark, events, now, False)
            return
        if not fresh and (mark.erased != info.erased or info.entries < mark.entries):
            self.flush(mark, events, now, True)
            mark.last_id = Optional[UInt16]()
            mark.entries = 0
            mark.open_keys.clear()
            mark.open_ids.clear()
        # The erase is judged once: a read cut short below goes on from its last entry at the next read, not from the first.
        mark.erased = info.erased
        var start = Optional[UInt16]()
        if info.entries == 0:
            pass
        elif not mark.last_id:
            start = Optional[UInt16](FIRST_RECORD)
        else:
            var last = self.entry(mark.last_id.value())
            if not last.present:
                start = Optional[UInt16](FIRST_RECORD)
            elif last.next != LAST_RECORD:
                start = Optional[UInt16](last.next)
        if start:
            self.read_names()
        var first_new = len(events)
        var complete = False
        var failure = Optional[Failed]()
        try:
            complete = self.walk(start, info, mark, events)
        except stopped:
            failure = Optional[Failed](stopped^)
        if complete:
            mark.entries = info.entries
            mark.added = info.added
        self.flush(mark, events, now, False)
        if fresh and not keeper_first:
            for i in range(first_new, len(events)):
                as_history(events[i], now)
        if failure:
            raise failure.value().copy()

    def walk(
        self, start: Optional[UInt16], info: SelInfo, mut mark: SelMark, mut events: List[HardwareEvent]
    ) raises Failed -> Bool:
        """Reads the entries from `start` on into `events`; whether it read to the last."""
        if not start:
            return True
        var id = start.value()
        var boot_unix = self.boot_unix.value() if self.boot_unix else UInt64(0)
        for _ in range(MAX_WALK):
            var got = self.entry(id)
            if not got.present:
                return False
            # An entry that is not 16 bytes is passed over; the entries after it are read.
            var record = SelRecord.parse(got.record)
            if record:
                take(record.value(), self.names, info.erased, boot_unix, mark, events)
            mark.last_id = Optional[UInt16](own_id(got.record, id))
            if got.next == LAST_RECORD or got.next == id:
                return True
            id = got.next
        return False

    def read_names(mut self):
        """Reads the SDR's sensor names again when it changed since they were read."""
        var state = Optional[List[UInt8]]()
        try:
            state = Optional[List[UInt8]](self.data(BmcRequest.sdr_info(), "Get SDR Repository Info"))
        except:
            return
        var info = parse_sdr_info(state.value())
        if Bool(info) and Bool(self.sdr) and info.value() == self.sdr.value():
            return
        var names = SensorNames()
        var id = FIRST_RECORD
        var complete = False
        for _ in range(MAX_SDR):
            var record = Optional[List[UInt8]]()
            try:
                record = Optional[List[UInt8]](self.data(BmcRequest.sdr(id), "Get SDR"))
            except:
                break
            var split = split_next(record.value())
            if not split:
                break
            _ = names.add(split.value().record)
            if split.value().next == LAST_RECORD or split.value().next == id:
                complete = True
                break
            id = split.value().next
        if complete or self.names.is_empty():
            self.names = names^
        if complete:
            self.sdr = info^
        else:
            self.sdr = Optional[SdrInfo]()

    def flush(self, mut mark: SelMark, mut events: List[HardwareEvent], now: UInt64, everything: Bool):
        """Holds the corrected errors of hours over by `now` (all of them with `everything`) as records."""
        var boot_unix = self.boot_unix.value() if self.boot_unix else UInt64(0)
        var keys = List[String]()
        var still_open = List[Bucket]()
        for i in range(len(mark.corrected)):
            var bucket = mark.corrected[i].copy()
            if everything or bucket.hour == 0 or bucket.hour + HOUR <= now:
                events.append(counted(bucket, boot_unix))
            else:
                keys.append(mark.corrected_keys[i].copy())
                still_open.append(bucket^)
        mark.corrected_keys = keys^
        mark.corrected = still_open^
