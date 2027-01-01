# =============================================================================
# mac_disk.mojo -- a Mac's internal disk's own SMART verdict, as `diskutil` reports it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_disk.rs (docs/host-health-alerts.md sections 3.2, 4.2 and 4.5): the source `SOURCE`,
# read every `DISKUTIL_EVERY_SECS` by `DiskutilSource` on a worker of its own (`hardware_sources`).
#
# **The program** is `DISKUTIL` with the fixed arguments of `diskutil_argv` (`info -plist disk0`), run through a `CommandRunner`:
# its output capped, killed at `TOOL_DEADLINE_MS`. It reads the disk's description and writes nothing: no `verifyVolume`, no
# repair. Its output is an XML property list (`parse_info`; `-plist` prints no other form, so text of any other form is not one)
# whose `SMARTStatus` is the disk's verdict, and whose `MediaName` names the disk in the record's `raw`.
#
# **What is judged** (`judge`): `Failing` gives an `asserted` record `disk_failing`, critical (component `disk`, subject `disk0`);
# `Verified` after it a `deasserted` record about the assertion, critical too, so a queue that folds `info` records never loses the
# end of the condition (as Linux's SMART source does, `smart`). The mark is the open assertion's `event_id`, empty when none is
# open, so a disk that stays failing makes one record, and a restart of the daemon none again. A record's `event_id` is
# `diskutil:disk0:failing:<second>` or `diskutil:disk0:passing:<second>`; its `raw` the verdict and the disk's name, as one line.
#
# **The source's state**: `ok` at `Verified` and `Failing`; `unsupported` at `Not Supported` (the disk reports no SMART verdict),
# with an open assertion kept as it is; `unreadable`, with its reason and the mark kept, when `diskutil` does not run, does not
# exit 0, prints no property list, or prints one with no `SMARTStatus` or with a verdict this release does not know.
#
# Deviations from the Rust:
#   * `DiskutilSource` is generic over its `CommandRunner` (the Rust boxes a `Launchctl`), and the program is the first word of the
#     argv; `at_host` is `DiskutilSource(ProcessRunner(MAX_STDOUT))`, made by `mac_health.for_host`.
#   * `parse_info` raises the reason where the Rust returns `Err`; `judge` returns the new mark and the records in a `Judged`.
#   * The property list is read with komira's `plist` (`read_plist_xml`).
#
# Not ported: none.
# =============================================================================

from plist import PlistKind, PlistValue, read_plist_xml

from hostkeeper_config.debug_text import debug_str
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_EVENT_ID, MAX_MESSAGE, MAX_RAW, cut
from hostkeeper_daemon_health.mac_run import run_bytes
from hostkeeper_daemon_health.smart import CODE_FAILING

comptime SOURCE = "diskutil"
"""The source's token."""

comptime DISKUTIL = "/usr/sbin/diskutil"
"""The program."""

comptime DISK = "disk0"
"""The disk whose verdict is read: a Mac's internal disk."""

comptime DISKUTIL_EVERY_SECS: UInt64 = 15 * 60
"""The seconds between two reads: 15 minutes."""

comptime SMART_STATUS_KEY = "SMARTStatus"
"""The key of the verdict in `diskutil info -plist`."""

comptime MEDIA_NAME_KEY = "MediaName"
"""The key of the disk's name in `diskutil info -plist`."""


def diskutil_argv() -> List[String]:
    """`diskutil info -plist disk0`: the description of the disk as a property list, the program first."""
    var out = List[String]()
    out.append(String(DISKUTIL))
    out.append("info")
    out.append("-plist")
    out.append(String(DISK))
    return out^


struct SmartStatus(Copyable, Equatable, Movable):
    """A disk's SMART verdict, as `diskutil` words it."""

    comptime VERIFIED: Int = 0
    """`Verified`: the disk says it is healthy."""
    comptime FAILING: Int = 1
    """`Failing`: the disk says it is failing."""
    comptime NOT_SUPPORTED: Int = 2
    """`Not Supported`: the disk reports no verdict."""
    comptime OTHER: Int = 3
    """A word this release does not know, as printed."""

    var kind: Int
    var word: String
    """The word of `OTHER`; empty for the others."""

    def __init__(out self, kind: Int, word: String):
        self.kind = kind
        self.word = word.copy()

    @staticmethod
    def verified() -> Self:
        return Self(Self.VERIFIED, String())

    @staticmethod
    def failing() -> Self:
        return Self(Self.FAILING, String())

    @staticmethod
    def not_supported() -> Self:
        return Self(Self.NOT_SUPPORTED, String())

    @staticmethod
    def other(word: String) -> Self:
        return Self(Self.OTHER, word)

    @staticmethod
    def from_word(word: String) -> Self:
        """The verdict `word` names."""
        if word == "Verified":
            return Self.verified()
        if word == "Failing":
            return Self.failing()
        if word == "Not Supported":
            return Self.not_supported()
        return Self.other(word)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.word == other.word

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DiskInfo(Copyable, Movable):
    """What `diskutil info -plist` says of the disk."""

    var status: SmartStatus
    """Its SMART verdict."""
    var word: String
    """The verdict as printed."""
    var media: String
    """Its `MediaName`; empty when it has none."""

    def __init__(out self, status: SmartStatus, word: String, media: String):
        self.status = status.copy()
        self.word = word.copy()
        self.media = media.copy()


def parse_info(bytes: Span[UInt8, _]) raises -> DiskInfo:
    """Reads the XML property list `diskutil info -plist` printed. Raises why it gives no verdict: it is not an XML property list,
    its top is not a dictionary, or it has no `SMARTStatus` string."""
    var value = PlistValue(PlistKind.DICTIONARY)
    try:
        value = read_plist_xml(bytes)
    except:
        raise Error("diskutil printed no property list")
    if value.kind() != PlistKind.DICTIONARY:
        raise Error("diskutil printed no dictionary")
    var word = String()
    var media = String()
    try:
        word = value.get(SMART_STATUS_KEY).as_string()
    except:
        raise Error("diskutil printed no " + String(SMART_STATUS_KEY) + " of " + String(DISK))
    try:
        media = value.get(MEDIA_NAME_KEY).as_string()
    except:
        pass
    return DiskInfo(SmartStatus.from_word(word), word, media)


struct Judged(Movable):
    """What `judge` gives."""

    var kept: String
    """The new mark: the open assertion's `event_id`, empty when none is open."""
    var events: List[HardwareEvent]
    """The record when the condition began or ended."""

    def __init__(out self, var kept: String, var events: List[HardwareEvent]):
        self.kept = kept^
        self.events = events^


def judge(info: DiskInfo, open: String, now: UInt64) -> Judged:
    """Judges `info` at `now` against `open`, the open assertion's `event_id` (empty when none): the new mark, and the record when
    the condition began or ended."""
    var raw = cut(
        String(DISK) + " " + String(SMART_STATUS_KEY) + " " + info.word + " (" + String(MEDIA_NAME_KEY) + " " + info.media + ")",
        MAX_RAW,
    )
    var none = open.byte_length() == 0
    if info.status.kind == SmartStatus.FAILING and none:
        var id = cut(String(SOURCE) + ":" + String(DISK) + ":failing:" + String(now), MAX_EVENT_ID)
        var events = List[HardwareEvent]()
        events.append(
            _record(
                id,
                now,
                HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
                "Disk " + String(DISK) + " says it is failing (SMART status " + info.word + ")",
                raw,
                String(),
            )
        )
        return Judged(id^, events^)
    if info.status.kind == SmartStatus.VERIFIED and not none:
        var events = List[HardwareEvent]()
        events.append(
            _record(
                cut(String(SOURCE) + ":" + String(DISK) + ":passing:" + String(now), MAX_EVENT_ID),
                now,
                HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
                "Disk " + String(DISK) + " passes its SMART check again (SMART status " + info.word + ")",
                raw,
                open,
            )
        )
        return Judged(String(), events^)
    return Judged(open.copy(), List[HardwareEvent]())


def _record(event_id: String, now: UInt64, state: Int, message: String, raw: String, about: String) -> HardwareEvent:
    """One record of the disk, critical."""
    return HardwareEvent(
        event_id.copy(),
        now,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
        String(DISK),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL),
        HardwareEventState(state),
        String(SOURCE),
        String(CODE_FAILING),
        cut(message, MAX_MESSAGE),
        raw.copy(),
        about.copy(),
    )


struct DiskutilSource[R: CommandRunner](HardwareSource, Movable):
    """The internal disk's SMART verdict, through `diskutil`."""

    var diskutil: Self.R

    def __init__(out self, var diskutil: Self.R):
        """The verdict the program `diskutil` (which `diskutil_argv` names first) prints."""
        self.diskutil = diskutil^

    def name(self) -> String:
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        return DISKUTIL_EVERY_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        var info: DiskInfo
        try:
            info = parse_info(Span(run_bytes(self.diskutil, diskutil_argv(), "diskutil")))
        except e:
            return SourceRead.unreadable(String(e))
        if info.status.kind == SmartStatus.NOT_SUPPORTED:
            return SourceRead.unsupported(String(DISK) + " reports no SMART status")
        if info.status.kind == SmartStatus.OTHER:
            return SourceRead.unreadable(String(DISK) + " has the SMART status " + debug_str(info.status.word))
        var open = String()
        if mark:
            open = mark.value().copy()
        var judged = judge(info, open, now_unix)
        var kept = Optional[String]()
        if judged.kept != open:
            kept = Optional[String](judged.kept.copy())
        return SourceRead(
            SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), kept^, judged.events.copy()
        )
