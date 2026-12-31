# =============================================================================
# kernel_sources.mojo -- the Linux daemon's reads of the kernel's evidence of hardware faults: the kernel's log and its files.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/kernel_sources.rs (docs/design/host-health-alerts.md sections 3.1, 4.2 and 4.5), with
# `kernel_kmsg` (`/dev/kmsg`), `kernel_journal` (the journal of the boot before), `kernel_dumps` (ext4 counters and pstore) and
# `kernel_marks` (the marks) its parts. Two `HardwareSource`s (`KernelLog`, `KernelFiles`) that `hardware_sources` reads every
# `POLL_SECS`, each on a worker of its own. Each read is judged by the pure functions of `kernel_classify` and `kernel_files` and
# answers its records, its new mark and its state (`SourceRead`), which the keeper holds until the coordinator writes them. Both
# know the boot the daemon read at its start (`KernelBoot`).
#
# **The kernel's log** (source `journal`). This boot's lines are followed on `/dev/kmsg`: opened once, without blocking, each
# read taking the records logged since the last, at most `KMSG_MAX_RECORDS` a read. The mark keeps the boot and the sequence
# number of the last record read, so a restarted daemon, which reads the kernel's buffer from its start again, passes over what
# it read before. Once in each boot the boot before is read from the persistent journal: the lines logged after the last one the
# daemon read on `/dev/kmsg` in that boot, which are the lines of its last minute, before a crash or a power loss. A host with
# no `/var/log/journal` has no persistent journal: the source is `unsupported`, and `/dev/kmsg` is still followed. A read that
# fails makes the source `unreadable` with its reason; the journal is then read again at the next poll.
#
# **The kernel's files** (source `sysfs`), read under the host's root: `/proc/sys/kernel/tainted`, the `HardwareCorrupted` of
# `/proc/meminfo`, the `errors_count` of each filesystem of `/sys/fs/ext4`, the mount table `/proc/self/mounts`, and the dumps
# of `/sys/fs/pstore` and of `/var/lib/systemd/pstore`, where `systemd-pstore` archives them. The mark keeps the boot, the taint
# flags and the `HardwareCorrupted` of that boot already recorded, each filesystem's error count, the read-only remounts
# asserted and the mounts seen writable, and the newest dumps read. A file that cannot be read makes the source `unreadable`; a
# directory that is not there (no ext4 filesystem, no pstore) is nothing to read.
#
# Only `journalctl` is a program, bounded by its deadline and its output cap; the other reads are of the kernel's own files
# (`/dev/kmsg` without blocking).
#
# Deviations from the Rust:
#   * `KernelBoot.of(keeper)` is generic over the keeper's log and probe; it is `KernelBoot.from_facts` (the rule: the boot id,
#     and when none could be read, when the boot began as 16 hex digits) over the two values the keeper holds. It is here, in the
#     module of `KernelBoot`, because `host_health` imports no source, so this module may import `host_health`.
#   * `KernelLog` is generic over its `Kmsg` and `Journal` (not boxes); `at_root` gives `KernelSources`, a struct of the two
#     concrete sources, where the Rust gives a `Vec<Box<dyn HardwareSource>>`: the lead hands `log` and `files` to the workers.
#   * The sources read the facts of a mark through `LogMark.read()` and `FilesMark.read()`; their JSON is in `kernel_marks`.
#   * The reason of an unreadable `/dev/kmsg` and of a file is the error's text as `IoError` writes it, which is Rust's
#     `io::Error` text (`<strerror text> (os error <n>)`).
#   * `FilesMark.ext4` and `RemountMark` hold sorted lists where Rust holds `BTreeMap` and `BTreeSet`.
#   * The Rust `KernelFiles::text` is `_text`, which notes its problem in the caller's list.
# =============================================================================

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus
from hostkeeper_steps._sys import join, read_text

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.host_health import HealthKeeper
from hostkeeper_daemon_health.kernel_classify import classify
from hostkeeper_daemon_health.kernel_dumps import (
    EXT4_DIR,
    Found,
    dumps,
    ext4_errors,
)
from hostkeeper_daemon_health.kernel_files import (
    corrupted_event,
    ext4_event,
    hardware_corrupted_kib,
    parse_mounts,
    parse_tainted,
    pstore_event,
    remount_events,
    remounts_ended,
    taint_bits,
    taint_events,
)
from hostkeeper_daemon_health.kernel_journal import PERSISTENT_JOURNAL, Journal, Journalctl, PreviousBoot
from hostkeeper_daemon_health.kernel_kmsg import KMSG, KMSG_MAX_RECORDS, KMSG_UNDER_ROOT, DevKmsg, Kmsg
from hostkeeper_daemon_health.kernel_log import KernelLine, KmsgRecord, SOURCE as LOG_SOURCE, boot_key, same_boot
from hostkeeper_daemon_health.kernel_files import SOURCE as FILES_SOURCE
from hostkeeper_daemon_health.kernel_marks import FilesMark, LogMark
from hostkeeper_daemon_health.link_seam import Log
from hostkeeper_daemon_health.shutdown_probe import ShutdownProbe

comptime POLL_SECS: UInt64 = 60
"""The seconds between two reads."""

comptime TAINTED = "proc/sys/kernel/tainted"
"""The taint flags, under the host's root."""

comptime MEMINFO = "proc/meminfo"
"""The memory counters, under the host's root."""

comptime MOUNTS = "proc/self/mounts"
"""The mount table, under the host's root."""


def _hex16(value: UInt64) -> String:
    """`value` as 16 lowercase hex digits, zero-padded: `format!("{value:016x}")`."""
    var digits = List[UInt8]()
    for shift in range(60, -4, -4):
        var nibble = Int((value >> UInt64(shift)) & 0xF)
        if nibble < 10:
            digits.append(UInt8(ord("0") + nibble))
        else:
            digits.append(UInt8(ord("a") + nibble - 10))
    return String(unsafe_from_utf8=Span(digits))


struct KernelBoot(Copyable, Movable):
    """The boot the kernel's sources read in, as the daemon read it at its start."""

    var id: String
    """The boot id; for a boot whose id could not be read, when it began as 16 hex digits, so that its reads still follow one
    another."""
    var unix: UInt64
    """When the boot began, Unix seconds; 0 when not read."""

    def __init__(out self, id: String, unix: UInt64):
        self.id = id.copy()
        self.unix = unix

    @staticmethod
    def from_facts(boot_id: Optional[String], boot_unix: UInt64) -> Self:
        """The boot a keeper that read `boot_id` (none: it could not be read) and `boot_unix` at the daemon's start gives."""
        if boot_id:
            return Self(boot_id.value(), boot_unix)
        return Self(_hex16(boot_unix), boot_unix)

    @staticmethod
    def of[L: Log, P: ShutdownProbe](keeper: HealthKeeper[L, P]) -> Self:
        """The boot the kernel's sources read in: the one `keeper` read at the daemon's start (`from_facts`)."""
        return Self.from_facts(keeper.boot_id(), keeper.boot_unix())


struct KernelLog[K: Kmsg, J: Journal](HardwareSource, Movable):
    """The kernel's log, the source `journal`: `/dev/kmsg` and the journal of the boot before."""

    var kmsg: Self.K
    var journal: Self.J
    var boot: KernelBoot

    def __init__(out self, var kmsg: Self.K, var journal: Self.J, var boot: KernelBoot):
        """The log of the boot `boot`, read through `kmsg` and `journal`."""
        self.kmsg = kmsg^
        self.journal = journal^
        self.boot = boot^

    def name(self) -> String:
        return String(LOG_SOURCE)

    def every_secs(self) -> UInt64:
        return POLL_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        var boot = self.boot.copy()
        return self._read_log(mark, boot.id, boot.unix)

    def _read_log(mut self, mark_text: Optional[String], boot: String, boot_unix: UInt64) -> SourceRead:
        var mark = LogMark.read(mark_text)
        if not same_boot(mark.boot, boot):
            if mark.boot.byte_length() != 0:
                mark.previous = mark.boot.copy()
                mark.previous_usec = mark.usec
            mark.boot = boot.copy()
            mark.next_seq = 0
            mark.usec = 0
        var events = List[HardwareEvent]()
        var unreadable = Optional[String]()
        var unsupported = Optional[String]()
        if not same_boot(mark.journal_read_in, boot):
            try:
                var previous = self.journal.previous_boot()
                if previous.kind == PreviousBoot.NO_JOURNAL:
                    unsupported = Optional[String]("no persistent journal: /" + String(PERSISTENT_JOURNAL) + " is absent")
                else:
                    var after = List[KernelLine]()
                    for i in range(len(previous.lines)):
                        var line = previous.lines[i].copy()
                        if same_boot(line.boot_id, boot):
                            continue
                        if same_boot(line.boot_id, mark.previous) and line.usec <= mark.previous_usec:
                            continue
                        after.append(line^)
                    events.extend(classify(after, True))
                    mark.journal_read_in = boot.copy()
            except why:
                unreadable = Optional[String](String(why))
        try:
            var records = self.kmsg.read(KMSG_MAX_RECORDS)
            var fresh = List[KmsgRecord]()
            for i in range(len(records)):
                if records[i].seq >= mark.next_seq:
                    fresh.append(records[i].copy())
            if len(fresh) > 0:
                var last = fresh[len(fresh) - 1].copy()
                mark.next_seq = UInt64.max
                if last.seq < UInt64.max:
                    mark.next_seq = last.seq + 1
                mark.usec = last.usec
            var lines = List[KernelLine]()
            for i in range(len(fresh)):
                var time_unix: UInt64 = 0
                if boot_unix != 0:
                    time_unix = boot_unix + fresh[i].usec // 1_000_000
                lines.append(KernelLine(boot.copy(), fresh[i].usec, time_unix, fresh[i].text.copy()))
            events.extend(classify(lines, False))
        except e:
            unreadable = Optional[String](String(KMSG) + " cannot be read: " + String(e))
        return _source_read(mark.render(), events^, unreadable, unsupported)


struct KernelFiles(HardwareSource, Movable):
    """The kernel's files, the source `sysfs`, under the host's root."""

    var root: String
    var boot: KernelBoot

    def __init__(out self, root: String, var boot: KernelBoot):
        """The files under `root` in the boot `boot`."""
        self.root = root.copy()
        self.boot = boot^

    def name(self) -> String:
        return String(FILES_SOURCE)

    def every_secs(self) -> UInt64:
        return POLL_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        return self._read_files(mark, self.boot.id, self.boot.unix, now_unix)

    def _text(self, path: String, mut problems: List[String]) -> Optional[String]:
        """The text of `path` under the root; why not, in plain words, goes to `problems`."""
        try:
            return Optional[String](read_text(join(self.root, path)))
        except e:
            problems.append("/" + path + " cannot be read: " + String(e))
            return Optional[String]()

    def _read_files(self, mark_text: Optional[String], boot: String, boot_unix: UInt64, now_unix: UInt64) -> SourceRead:
        var mark = FilesMark.read(mark_text)
        var key = boot_key(boot)
        var events = List[HardwareEvent]()
        var problems = List[String]()
        if not same_boot(mark.boot, boot):
            events.extend(remounts_ended(mark.remounts, now_unix))
            mark.boot = boot.copy()
            mark.taint = 0
            mark.corrupted_kib = 0
        var tainted = self._text(TAINTED, problems)
        if tainted:
            var value = parse_tainted(tainted.value())
            if value:
                events.extend(taint_events(value.value(), mark.taint, key, now_unix))
                mark.taint |= taint_bits(value.value())
            else:
                problems.append("/" + String(TAINTED) + " is not a number")
        var meminfo = self._text(MEMINFO, problems)
        if meminfo:
            var kib = hardware_corrupted_kib(meminfo.value())
            if kib and kib.value() > mark.corrupted_kib:
                events.append(corrupted_event(kib.value(), key, now_unix))
                mark.corrupted_kib = kib.value()
        try:
            var filesystems = ext4_errors(join(self.root, EXT4_DIR))
            for i in range(len(filesystems)):
                var found = ext4_event(filesystems[i], mark.ext4_count(filesystems[i].device), now_unix)
                if found:
                    events.append(found.take())
                mark.set_ext4(filesystems[i].device, filesystems[i].count)
        except e:
            problems.append("/" + String(EXT4_DIR) + " cannot be read: " + String(e))
        var table = self._text(MOUNTS, problems)
        if table:
            events.extend(remount_events(parse_mounts(table.value()), mark.remounts, key, now_unix))
        try:
            events.extend(new_dumps(dumps(self.root), mark, boot_unix))
        except e:
            problems.append("pstore cannot be read: " + String(e))
        var first = Optional[String]()
        if len(problems) > 0:
            first = Optional[String](problems[0].copy())
        return _source_read(mark.render(), events^, first, Optional[String]())


def _source_read(
    mark: String, var events: List[HardwareEvent], unreadable: Optional[String], unsupported: Optional[String]
) -> SourceRead:
    """What a read came to: its new `mark` and its `events`, and unreadable with the reason when there is one, else
    unsupported with its reason, else read. The mark and the records stand either way: a source that reads in part (the journal
    failed, `/dev/kmsg` read) keeps what it read."""
    var status = SourceStatus(SourceStatus.SOURCE_STATUS_OK)
    var reason = String()
    if unreadable:
        status = SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE)
        reason = unreadable.value().copy()
    elif unsupported:
        status = SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED)
        reason = unsupported.value().copy()
    return SourceRead(status, reason^, Optional[String](mark.copy()), events^)


def new_dumps(found: List[Found], mut mark: FilesMark, boot_unix: UInt64) -> List[HardwareEvent]:
    """The records of the dumps of `found` not read before by `mark`, which it brings up to date: those written after the
    newest dumps it read, and those written in the same second that it did not read. Only those are read."""
    var newest: UInt64 = 0
    for i in range(len(found)):
        if found[i].mtime > newest:
            newest = found[i].mtime
    var fresh = List[Found]()
    for i in range(len(found)):
        var seen = False
        for k in range(len(mark.pstore_ids)):
            if mark.pstore_ids[k] == found[i].id():
                seen = True
        if found[i].mtime > mark.pstore_mtime or (found[i].mtime == mark.pstore_mtime and not seen):
            fresh.append(found[i].copy())
    if newest > mark.pstore_mtime:
        mark.pstore_mtime = newest
        mark.pstore_ids = List[String]()
    for i in range(len(fresh)):
        if fresh[i].mtime == mark.pstore_mtime:
            mark.pstore_ids.append(fresh[i].id())
    var events = List[HardwareEvent]()
    for i in range(len(fresh)):
        events.append(pstore_event(fresh[i].read(), boot_unix))
    return events^


struct KernelSources(Movable):
    """The kernel's two sources of a host whose root is some directory: what `at_root` gives. The lead hands `log` and `files`
    to the workers that read them every `POLL_SECS`."""

    var log: KernelLog[DevKmsg, Journalctl[ProcessRunner]]
    """Its log: `<root>/dev/kmsg` and `JOURNALCTL`."""
    var files: KernelFiles
    """Its files."""

    def __init__(out self, var log: KernelLog[DevKmsg, Journalctl[ProcessRunner]], var files: KernelFiles):
        self.log = log^
        self.files = files^


def log_at_root(root: String, boot: KernelBoot) -> KernelLog[DevKmsg, Journalctl[ProcessRunner]]:
    """The kernel's log of a host whose root is `root`, in the boot `boot`: `<root>/dev/kmsg` and `JOURNALCTL`. Nothing is read or
    made."""
    return KernelLog(
        DevKmsg.at(join(root, KMSG_UNDER_ROOT)),
        Journalctl(root, ProcessRunner(MAX_STDOUT)),
        boot.copy(),
    )


def files_at_root(root: String, boot: KernelBoot) -> KernelFiles:
    """The kernel's files of a host whose root is `root`, in the boot `boot`. Nothing is read or made."""
    return KernelFiles(root, boot.copy())


def at_root(root: String, boot: KernelBoot) -> KernelSources:
    """The kernel's two sources of a host whose root is `root`, in the boot `boot`: its log (`log_at_root`) and its files
    (`files_at_root`). Nothing is read or made."""
    return KernelSources(log_at_root(root, boot), files_at_root(root, boot))
