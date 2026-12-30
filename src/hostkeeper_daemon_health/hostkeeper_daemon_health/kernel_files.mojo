# =============================================================================
# kernel_files.mojo -- the kernel's own files turned into hardware records.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/kernel_files.rs (docs/design/host-health-alerts.md section 3.1, the source `sysfs`):
# pure functions over what `kernel_sources` read of `/proc` and `/sys`, with no file, program or clock of their own.
#
#   - **Taint** (`taint_events`): the flags of `/proc/sys/kernel/tainted` set in this boot that were not set at the last read,
#     each once a boot: M (a machine check) `cpu`, critical `taint_machine_check`; B (a bad page) `memory`, warning
#     `taint_bad_page`; D (the kernel died: an oops or a BUG) `cpu`, warning `taint_die`; L (a soft lockup) `cpu`, warning
#     `taint_soft_lockup`. The other flags are not hardware and give nothing.
#   - **`HardwareCorrupted`** of `/proc/meminfo` (`hardware_corrupted_kib`, `corrupted_event`): memory the kernel took out of use
#     after hardware errors; `memory`, warning `memory_hardware_corrupted`, again each time it grows in a boot.
#   - **ext4 errors** (`ext4_event`): `/sys/fs/ext4/<device>/errors_count`, which the filesystem keeps on disk across boots;
#     `disk` by the device, warning `filesystem_errors`, each time it grows. A filesystem on a loop, RAM or network block device
#     is not read.
#   - **Read-only remounts** (`remount_events`): a filesystem of a block device (ext2, ext3, ext4, xfs, btrfs or f2fs) that was
#     mounted read-write in this boot and is mounted read-only now is `disk` by the device, critical `filesystem_read_only`,
#     asserted; it is deasserted when the mount is read-write again, is gone, or its boot ended (`remounts_ended`). A filesystem
#     mounted read-only from the start is never asserted.
#   - **pstore** (`pstore_event`): a dump of the kernel's log that pstore kept across a reboot; `board`, critical
#     `panic_hardware` when it is a panic or an oops and names an uncorrected hardware error (`hardware_words`), else warning
#     `kernel_panic` for a panic and `kernel_oops` for an oops, else `info` `kernel_dump`. It is `of_previous_boot` when written
#     before this boot began. Its `raw` is the panic's line, else the line naming the hardware, else the oops's, else the dump's
#     first line.
#
# Deviations from the Rust:
#   * The Rust constants that are lists (`REMOUNT_KINDS`, `HARDWARE_WORDS`, `TAINT_FLAGS`, `EXT4_NOT_READ`) are functions.
#   * A `TaintFlag` holds its component and severity as the proto enums' numbers.
#   * `RemountMark` keeps its set and its map as lists in key order (what `BTreeSet` and `BTreeMap` iterate in): `writable` is
#     the mount points sorted and without repeats, `read_only` the assertions sorted by point, each holding its point (the
#     map's key). The mark's JSON is in `kernel_marks`.
#   * `remount_events` and `remounts_ended` give the records in the order Rust does.
#   * White space is ASCII white space (see `kernel_text`), except where a line is judged blank (`trim`).
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity
from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.kernel_log import digest8
from hostkeeper_daemon_health.kernel_text import contains, find_from, lines, parse_u64, part, strip_prefix, words

comptime SOURCE = "sysfs"
"""The source token of every record of the kernel's files."""

comptime _MEMORY: Int = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime _CPU: Int = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime _BOARD: Int = HardwareComponent.HARDWARE_COMPONENT_BOARD
comptime _INFO: Int = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime _WARNING: Int = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime _CRITICAL: Int = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL


def remount_kinds() -> List[String]:
    """The filesystem types whose read-only remounts are judged."""
    var out = List[String]()
    out.append("ext2")
    out.append("ext3")
    out.append("ext4")
    out.append("xfs")
    out.append("btrfs")
    out.append("f2fs")
    return out^


def hardware_words() -> List[String]:
    """The words of a pstore dump that make its panic or oops a suspected hardware fault: an uncorrected machine check, an
    uncorrected memory error, a fatal firmware error record or an I/O check NMI. A corrected error's line (`Machine check
    events logged`, `event severity: corrected`) is not one of them, so an old corrected error in a dump's log never makes a
    crash a hardware fault."""
    var out = List[String]()
    out.append("Machine Check Exception")
    out.append("Fatal machine check")
    out.append("Fatal local machine check")
    out.append("Uncorrected hardware memory error")
    out.append("event severity: fatal")
    out.append("NMI: IOCK error")
    return out^


@fieldwise_init
struct TaintFlag(Copyable, Movable):
    """One taint flag the health look reads."""

    var bit: Int
    """Its bit in `/proc/sys/kernel/tainted`."""
    var letter: String
    """Its letter, as the kernel prints it in an oops."""
    var component: Int
    """The number of its `HardwareComponent`."""
    var severity: Int
    """The number of its `HardwareSeverity`."""
    var code: String
    var message: String


def taint_flags() -> List[TaintFlag]:
    """The taint flags that are hardware's, or may be: M, B, D and L."""
    var out = List[TaintFlag]()
    out.append(TaintFlag(4, "M", _CPU, _CRITICAL, "taint_machine_check", "Kernel tainted M: the CPU raised a machine check"))
    out.append(
        TaintFlag(5, "B", _MEMORY, _WARNING, "taint_bad_page", "Kernel tainted B: a bad page was found in memory")
    )
    out.append(
        TaintFlag(7, "D", _CPU, _WARNING, "taint_die", "Kernel tainted D: the kernel oopsed or hit a BUG")
    )
    out.append(
        TaintFlag(14, "L", _CPU, _WARNING, "taint_soft_lockup", "Kernel tainted L: a CPU was stuck in a soft lockup")
    )
    return out^


def parse_tainted(text: String) -> Optional[UInt64]:
    """The value of `/proc/sys/kernel/tainted`; none when it is not a number."""
    return parse_u64(trim(text))


def taint_bits(tainted: UInt64) -> UInt64:
    """The bits of `taint_flags()` set in `tainted`."""
    var bits: UInt64 = 0
    var flags = taint_flags()
    for i in range(len(flags)):
        var bit = UInt64(1) << UInt64(flags[i].bit)
        if (tainted & bit) != 0:
            bits |= bit
    return bits


def taint_events(tainted: UInt64, seen: UInt64, boot: String, now_unix: UInt64) -> List[HardwareEvent]:
    """The records of the flags of `taint_flags()` set in `tainted` and not in `seen`, read at `now_unix` in the boot `boot`
    (`kernel_log.boot_key`)."""
    var out = List[HardwareEvent]()
    var flags = taint_flags()
    for i in range(len(flags)):
        var bit = UInt64(1) << UInt64(flags[i].bit)
        if (tainted & bit) == 0 or (seen & bit) != 0:
            continue
        var subject = String("CPU")
        if flags[i].component == _MEMORY:
            subject = String("memory")
        out.append(
            HardwareEvent(
                String(SOURCE) + ":taint:" + boot + ":" + flags[i].letter,
                now_unix,
                False,
                HardwareComponent(flags[i].component),
                subject^,
                HardwareSeverity(flags[i].severity),
                HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
                String(SOURCE),
                flags[i].code.copy(),
                flags[i].message.copy(),
                "/proc/sys/kernel/tainted: " + String(tainted),
                String(),
            )
        )
    return out^


def hardware_corrupted_kib(meminfo: String) -> Optional[UInt64]:
    """The `HardwareCorrupted` of `/proc/meminfo`, in kB; none when the line is absent (a kernel built without memory failure
    handling) or does not parse."""
    var rows = lines(meminfo)
    for i in range(len(rows)):
        var rest = strip_prefix(rows[i], "HardwareCorrupted:")
        if rest:
            var named = words(rest.value())
            if len(named) == 0:
                return Optional[UInt64]()
            return parse_u64(named[0])
    return Optional[UInt64]()


def corrupted_event(kib: UInt64, boot: String, now_unix: UInt64) -> HardwareEvent:
    """The record of `kib` kB of `HardwareCorrupted`, read at `now_unix` in the boot `boot`."""
    return HardwareEvent(
        String(SOURCE) + ":hwcorrupted:" + boot + ":" + String(kib),
        now_unix,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_MEMORY),
        String("memory"),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String(SOURCE),
        String("memory_hardware_corrupted"),
        String(kib) + " kB of memory taken out of use after hardware errors",
        "HardwareCorrupted: " + String(kib) + " kB",
        String(),
    )


@fieldwise_init
struct Ext4Errors(Copyable, Movable):
    """The error counter of one ext4 filesystem."""

    var device: String
    """Its device, as `/sys/fs/ext4` names it (`sda1`, `nvme0n1p2`, `dm-0`)."""
    var count: UInt64
    """`errors_count`."""
    var last_error_unix: UInt64
    """`last_error_time`, Unix seconds; 0 when not read."""


def ext4_event(errors: Ext4Errors, before: UInt64, now_unix: UInt64) -> Optional[HardwareEvent]:
    """The record of `errors` when its count is above `before`, the count of the last read, read at `now_unix`; none when it
    is not. Its time is the filesystem's last error, else `now_unix`."""
    if errors.count <= before:
        return Optional[HardwareEvent]()
    var time_unix = errors.last_error_unix
    if time_unix == 0:
        time_unix = now_unix
    return Optional[HardwareEvent](
        HardwareEvent(
            String(SOURCE) + ":ext4:" + errors.device + ":" + String(errors.count),
            time_unix,
            False,
            HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
            errors.device.copy(),
            HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
            HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
            String(SOURCE),
            String("filesystem_errors"),
            "ext4 on " + errors.device + ": " + String(errors.count) + " errors recorded, " + String(errors.count - before) + " new",
            "/sys/fs/ext4/" + errors.device + "/errors_count: " + String(errors.count),
            String(),
        )
    )


def ext4_not_read() -> List[String]:
    """The device names of `/sys/fs/ext4` that are not read: loop, RAM and network block devices."""
    var out = List[String]()
    out.append("loop")
    out.append("ram")
    out.append("zram")
    out.append("nbd")
    return out^


def ext4_device_read(device: String) -> Bool:
    """Whether `device`, a name of `/sys/fs/ext4`, is read: a disk's partition, a RAID array or a device mapper volume, none of
    `ext4_not_read()`."""
    if device.byte_length() == 0:
        return False
    var refused = ext4_not_read()
    for i in range(len(refused)):
        if device.startswith(refused[i]):
            return False
    return True


@fieldwise_init
struct Mount(Copyable, Movable):
    """One mount of a block device whose read-only remount is judged."""

    var device: String
    """The device, as the mount table names it (`/dev/sda1`)."""
    var point: String
    """Where it is mounted, as the mount table spells it."""
    var read_only: Bool
    var line: String
    """Its line of the mount table."""


def parse_mounts(text: String) -> List[Mount]:
    """The mounts of `/proc/self/mounts` (`<device> <point> <type> <options> <dump> <pass>`) of a device under `/dev/` with a
    type of `remount_kinds()`; read-only when the first option is `ro`. A line that does not parse is passed over."""
    var out = List[Mount]()
    var kinds = remount_kinds()
    var rows = lines(text)
    for i in range(len(rows)):
        var fields = words(rows[i])
        if len(fields) < 4:
            continue
        if not fields[0].startswith("/dev/"):
            continue
        var known = False
        for k in range(len(kinds)):
            if fields[2] == kinds[k]:
                known = True
        if not known:
            continue
        var options = fields[3]
        var comma = find_from(options, ",", 0)
        var first = options.copy()
        if comma >= 0:
            first = part(options, 0, comma)
        out.append(Mount(fields[0].copy(), fields[1].copy(), first == "ro", rows[i].copy()))
    return out^


@fieldwise_init
struct Asserted(Copyable, Movable):
    """One read-only remount asserted and not yet deasserted."""

    var point: String
    """The mount point it is asserted for."""
    var event_id: String
    """The id of its assertion."""
    var subject: String
    """Its device's subject."""


struct RemountMark(Copyable, Movable):
    """What the read-only remounts of a boot keep between reads."""

    var writable: List[String]
    """The mount points seen read-write in this boot and mounted still, sorted."""
    var read_only: List[Asserted]
    """The mount points asserted read-only, each with the id of its assertion and its device, sorted by point."""

    def __init__(out self):
        self.writable = List[String]()
        self.read_only = List[Asserted]()

    def is_empty(self) -> Bool:
        """Whether it holds nothing."""
        return len(self.writable) == 0 and len(self.read_only) == 0

    def is_writable(self, point: String) -> Bool:
        """Whether `point` is seen read-write."""
        for i in range(len(self.writable)):
            if self.writable[i] == point:
                return True
        return False

    def add_writable(mut self, point: String):
        """Notes `point` as seen read-write, in its place in the order; once."""
        var at = 0
        while at < len(self.writable) and self.writable[at] < point:
            at += 1
        if at < len(self.writable) and self.writable[at] == point:
            return
        self.writable.insert(at, point.copy())

    def asserted_at(self, point: String) -> Int:
        """The place of the assertion of `point` in `read_only`; -1 when there is none."""
        for i in range(len(self.read_only)):
            if self.read_only[i].point == point:
                return i
        return -1

    def assert_read_only(mut self, var asserted: Asserted):
        """Keeps `asserted`, in its place in the order, in the place of the one of its point."""
        var at = 0
        while at < len(self.read_only) and self.read_only[at].point < asserted.point:
            at += 1
        if at < len(self.read_only) and self.read_only[at].point == asserted.point:
            self.read_only[at] = asserted^
            return
        self.read_only.insert(at, asserted^)


def device_subject(device: String) -> String:
    """The subject of a record of `device`: its name without `/dev/` (and `mapper/`)."""
    var name = device.copy()
    var stripped = strip_prefix(device, "/dev/")
    if stripped:
        name = stripped.take()
    var plain = strip_prefix(name, "mapper/")
    if plain:
        return plain.take()
    return name^


def _mounted(mounts: List[Mount], point: String) -> Bool:
    """Whether a mount of `mounts` is at `point`."""
    for i in range(len(mounts)):
        if mounts[i].point == point:
            return True
    return False


def remount_events(
    mounts: List[Mount], mut mark: RemountMark, boot: String, now_unix: UInt64
) -> List[HardwareEvent]:
    """The records of `mounts`, the mount table read at `now_unix` in the boot `boot`, against `mark`, which it brings up to
    date: a mount read-only that `mark` saw read-write is asserted; a mount asserted that is read-write again, or gone, is
    deasserted."""
    var events = List[HardwareEvent]()
    var kept = List[Asserted]()
    for i in range(len(mark.read_only)):
        if _mounted(mounts, mark.read_only[i].point):
            kept.append(mark.read_only[i].copy())
        else:
            events.append(_ended(mark.read_only[i], now_unix, mark.read_only[i].point + " is no longer mounted", ""))
    mark.read_only = kept^
    var writable = List[String]()
    for i in range(len(mark.writable)):
        if _mounted(mounts, mark.writable[i]):
            writable.append(mark.writable[i].copy())
    mark.writable = writable^
    for i in range(len(mounts)):
        var point = mounts[i].point.copy()
        if not mounts[i].read_only:
            var at = mark.asserted_at(point)
            if at >= 0:
                var asserted = mark.read_only.pop(at)
                events.append(
                    _ended(asserted, now_unix, point + " (" + asserted.subject + ") is writable again", mounts[i].line)
                )
            mark.add_writable(point)
        elif mark.is_writable(point) and mark.asserted_at(point) < 0:
            var subject = device_subject(mounts[i].device)
            var event_id = String(SOURCE) + ":ro:" + boot + ":" + digest8(point) + ":" + String(now_unix)
            events.append(
                HardwareEvent(
                    event_id.copy(),
                    now_unix,
                    False,
                    HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
                    subject.copy(),
                    HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL),
                    HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED),
                    String(SOURCE),
                    String("filesystem_read_only"),
                    point + " (" + subject + ") was remounted read-only",
                    mounts[i].line.copy(),
                    String(),
                )
            )
            mark.assert_read_only(Asserted(point.copy(), event_id^, subject^))
    return events^


def remounts_ended(mut mark: RemountMark, now_unix: UInt64) -> List[HardwareEvent]:
    """The deassertions of every remount `mark` holds asserted, at the end of their boot, read at `now_unix`; `mark` is
    emptied."""
    var held = mark.read_only.copy()
    mark.read_only = List[Asserted]()
    mark.writable = List[String]()
    var out = List[HardwareEvent]()
    for i in range(len(held)):
        out.append(_ended(held[i], now_unix, held[i].point + " (" + held[i].subject + "): its boot ended", ""))
    return out^


def _ended(asserted: Asserted, now_unix: UInt64, message: String, raw: String) -> HardwareEvent:
    """The deassertion of `asserted`."""
    return HardwareEvent(
        asserted.event_id + ":end",
        now_unix,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
        asserted.subject.copy(),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED),
        String(SOURCE),
        String("filesystem_read_only"),
        message.copy(),
        raw.copy(),
        asserted.event_id.copy(),
    )


@fieldwise_init
struct Dump(Copyable, Movable):
    """One dump of the kernel's log that pstore kept: its files' text, read as one."""

    var name: String
    """Its name: the first of its files (`dmesg-efi-171234567801001`), or the directory `systemd-pstore` archived it in."""
    var mtime: UInt64
    """When it was written, Unix seconds; 0 when not known."""
    var text: String
    """Its text."""


def dump_id(dump: Dump) -> String:
    """The id of the record of `dump`."""
    return String(SOURCE) + ":pstore:" + String(dump.mtime) + ":" + digest8(dump.name)


def _line_of(text: String, word: String) -> Optional[String]:
    """The first line of `text` that holds `word`."""
    var rows = lines(text)
    for i in range(len(rows)):
        if contains(rows[i], word):
            return Optional[String](rows[i].copy())
    return Optional[String]()


def pstore_event(dump: Dump, boot_unix: UInt64) -> HardwareEvent:
    """The record of `dump`, in a boot that began at `boot_unix` (0: not known, and every dump is of a boot before)."""
    var text = dump.text.copy()
    var panic_line = _line_of(text, "Kernel panic - not syncing")
    var panic = Bool(panic_line) or contains(text, "Panic#")
    var oops = contains(text, "Oops#") or contains(text, "Oops:")
    var hardware = Optional[String]()
    var words_of_hardware = hardware_words()
    for i in range(len(words_of_hardware)):
        hardware = _line_of(text, words_of_hardware[i])
        if hardware:
            break
    var name = dump.name.copy()
    var severity = _INFO
    var code = String("kernel_dump")
    var message = "Kernel log dump kept by pstore (" + name + ")"
    if Bool(hardware) and (panic or oops):
        severity = _CRITICAL
        code = "panic_hardware"
        message = "Kernel crash, suspected hardware fault (pstore " + name + ")"
    elif panic:
        severity = _WARNING
        code = "kernel_panic"
        message = "Kernel panic (pstore " + name + ")"
    elif oops:
        severity = _WARNING
        code = "kernel_oops"
        message = "Kernel oops (pstore " + name + ")"
    var raw = String()
    if panic_line:
        raw = panic_line.take()
    elif hardware:
        raw = hardware.take()
    else:
        var oops_line = _line_of(text, "Oops:")
        if oops_line:
            raw = oops_line.take()
        else:
            var rows = lines(text)
            for i in range(len(rows)):
                if trim(rows[i]).byte_length() != 0:
                    raw = rows[i].copy()
                    break
    return HardwareEvent(
        dump_id(dump),
        dump.mtime,
        boot_unix == 0 or dump.mtime < boot_unix,
        HardwareComponent(_BOARD),
        String("board"),
        HardwareSeverity(severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String(SOURCE),
        code^,
        message^,
        trim(raw),
        String(),
    )
