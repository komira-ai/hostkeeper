# =============================================================================
# baseline_judge.mojo -- the judging of one report of a host's capacity and boot: a pure function of the baseline as it was kept,
# the report and the time.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/baseline_judge.rs (docs/design/host-health-alerts.md, sections 4.3 and 5.1): `judge`
# answers the baseline the host's baseline becomes and the records the report owes the host's hardware event log
# (`capacity_short`, `unexpected_reboot`). Nothing is read or written here; `baseline_store.judge_health` reads the baseline, calls
# `judge`, writes the records, and then puts the baseline.
#
# A report moves the baseline's high-water marks whenever it carries a capacity, and is judged only when all of these hold: the
# host's baseline is judged (an operator confirmed it, or the inventory gave the host's installed memory; otherwise the report is
# shown and not judged), the host is in no maintenance turn, and the report is at least `DEBOUNCE_SECS` after the first report of
# its boot (early-boot values settle). What a judged report is short of is a finding: each finding with no open `capacity_short`
# assertion is asserted, and each open assertion whose finding is no longer short is ended by a deassertion about it.
#
# A boot the host was not seen in before, whose predecessor did not end with a clean shutdown, is an `unexpected_reboot` record of
# the boot (one per boot, since its id is of the boot): not for a Mac, whose daemon writes its own, not for a host in a maintenance
# turn, and not for the first boot the coordinator sees.
#
# The texts of the records are the Rust's, byte for byte: they are in the log, and an id is made of the boot and the finding.
#
# Differences from the Rust:
# - The answer is a `Judgment` (the baseline and the records), where the Rust returns a tuple.
# - The `u128` widening of the Rust (`mem * 1024 < installed * 95 / 100`) is `UInt128`; the saturating sums, differences and
#   products of `u64` are written out (`saturating_add`, `saturating_sub`, `saturating_mul`), since a `UInt64` wraps.
# - The count of populated slots against the inventory's modules (`u32::try_from(len).ok() != Some(modules)`) is `count_differs`.
# =============================================================================

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Open, Slot
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.health_bounds import MAX_MESSAGE, MAX_RAW, MAX_SUBJECT
from hostkeeper_coordinator_alerts.log_records import (
    CODE_CAPACITY_SHORT,
    CODE_UNEXPECTED_REBOOT,
    SOURCE_BASELINE,
    SOURCE_SHUTDOWN,
    cut,
    digest_id,
)

comptime DEBOUNCE_SECS: UInt64 = 120
"""How long after the first report of a boot a capacity is judged: two reports at least this far apart."""

comptime GIB_KIB: UInt64 = 1_048_576
"""A GiB in KiB."""

comptime U64_MAX: UInt64 = 18446744073709551615
"""The largest `u64`."""

comptime U32_MAX: Int = 4294967295
"""The largest `u32`."""


def saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or the largest `u64` when the sum does not fit."""
    if a > U64_MAX - b:
        return U64_MAX
    return a + b


def saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, or 0 when `b` is the larger."""
    if a < b:
        return 0
    return a - b


def saturating_mul(a: UInt64, b: UInt64) -> UInt64:
    """`a * b`, or the largest `u64` when the product does not fit."""
    if a != 0 and b > U64_MAX // a:
        return U64_MAX
    return a * b


def under_installed(mem_kib: UInt64, installed_bytes: UInt64) -> Bool:
    """Whether `mem_kib` KiB of memory is under 95% of `installed_bytes` bytes: `mem * 1024 < installed * 95 / 100`, in 128 bits
    (neither side wraps, whatever the two are), the division rounding down."""
    return UInt128(mem_kib) * UInt128(1024) < UInt128(installed_bytes) * UInt128(95) // UInt128(100)


def count_differs(count: Int, modules: UInt32) -> Bool:
    """Whether `count` populated slots are not the `modules` the inventory names: a count that is no `u32` is not."""
    if count > U32_MAX:
        return True
    return UInt32(count) != modules


def gib(kib: UInt64) -> String:
    """`kib` KiB in GiB, to one decimal when it is not a whole number of them (rounded down, saturating)."""
    var tenths = saturating_mul(kib, 10) // GIB_KIB
    if tenths % 10 == 0:
        return String(tenths // 10)
    return String(tenths // 10) + "." + String(tenths % 10)


struct Judged(Copyable, Movable):
    """What one heartbeat's health says, as the judge reads it."""

    var boot_id: String
    """The boot the host is in; empty when it says none."""
    var boot_unix: UInt64
    """When that boot began by the host's clock; 0 when it says none."""
    var clean_previous_shutdown: Bool
    """Whether the host's daemon found its clean-shutdown marker of the boot before."""
    var capacity: Optional[Capacity]
    """The capacity it reported; none when the report carries none."""
    var empty_slots: List[String]
    """The locators of the memory slots the report lists with no module."""
    var smbios_ok: Bool
    """Whether the host's `smbios` source was read."""
    var mac: Bool
    """Whether the host is a Mac."""
    var maintenance: Bool
    """Whether the host is in a turn of a maintenance run."""

    def __init__(out self):
        """A report of nothing (the Rust's `Default`)."""
        self.boot_id = String()
        self.boot_unix = 0
        self.clean_previous_shutdown = False
        self.capacity = Optional[Capacity]()
        self.empty_slots = List[String]()
        self.smbios_ok = False
        self.mac = False
        self.maintenance = False


struct Judgment(Movable):
    """What `judge` answers: the baseline to keep and the records to write, in the order to write them."""

    var next: HostBaseline
    """The baseline the host's baseline becomes."""
    var records: List[Record]
    """The records the report owes the host's log."""

    def __init__(out self, var next: HostBaseline, var records: List[Record]):
        self.next = next^
        self.records = records^


struct _Finding(Copyable, Movable):
    """One part of a host's capacity that is short."""

    var component: String
    """The record's component."""
    var subject: String
    """The record's subject, and the finding's name while it is open."""
    var message: String
    var raw: String

    def __init__(out self, component: String, subject: String, message: String, raw: String):
        self.component = component.copy()
        self.subject = subject.copy()
        self.message = message.copy()
        self.raw = raw.copy()


struct _Culprit(Copyable, Movable):
    """A memory slot a report holds against the baseline."""

    var locator: String
    var state: String
    """How the slot is: `empty`, `missing` or `smaller`."""
    var raw: String
    """What the raw line says of it."""

    def __init__(out self, locator: String, state: String, raw: String):
        self.locator = locator.copy()
        self.state = state.copy()
        self.raw = raw.copy()


def judge(prev: HostBaseline, input: Judged, now_unix: UInt64) -> Judgment:
    """The baseline `prev` becomes with `input`, heard at `now_unix`, and the records it owes the host's log, in the order to
    write them."""
    var next = prev.copy()
    var records = List[Record]()
    if input.boot_id.byte_length() > 0 and input.boot_id != prev.boot_id:
        if (
            prev.boot_id.byte_length() > 0
            and not input.clean_previous_shutdown
            and not input.mac
            and not input.maintenance
        ):
            records.append(_reboot_record(input, now_unix))
        next.boot_id = input.boot_id.copy()
        next.boot_first_unix = now_unix
    if not input.capacity:
        return Judgment(next^, records^)
    ref report = input.capacity.value()
    next.high = _high_water(prev.high, report)
    next.last = report.copy()
    var judged = next.confirmed or next.installed_memory_bytes > 0
    var settled = now_unix >= saturating_add(next.boot_first_unix, DEBOUNCE_SECS)
    if not judged or not settled or input.maintenance:
        return Judgment(next^, records^)
    var short = _findings(next, input, report)
    var held = next.open.copy()
    next.open = List[Open]()
    for i in range(len(held)):
        if _is_short(short, held[i].finding):
            next.open.append(held[i].copy())
        else:
            records.append(ended_record(held[i], next.boot_id, now_unix))
    for i in range(len(short)):
        var open = False
        for j in range(len(next.open)):
            if next.open[j].finding == short[i].subject:
                open = True
        if not open:
            var record = _asserted_record(short[i], next.boot_id, now_unix)
            next.open.append(Open(short[i].subject, short[i].component, record.event_id))
            records.append(record^)
    return Judgment(next^, records^)


def _is_short(short: List[_Finding], finding: String) -> Bool:
    """Whether one of `short` is the finding named `finding`."""
    for i in range(len(short)):
        if short[i].subject == finding:
            return True
    return False


def _reboot_record(input: Judged, now_unix: UInt64) -> Record:
    """The `unexpected_reboot` record of the boot `input` names."""
    var boot = String()
    var taken = 0
    for c in input.boot_id.codepoints():
        if taken == 8:
            break
        boot += chr(Int(c.to_u32()))
        taken += 1
    var out = Record()
    out.event_id = digest_id(String(SOURCE_SHUTDOWN), [input.boot_id.copy()])
    out.time_unix = now_unix if input.boot_unix == 0 else input.boot_unix
    out.boot_id = input.boot_id.copy()
    out.component = "host"
    out.subject = "host"
    out.severity = "warning"
    out.state = "event"
    out.source = String(SOURCE_SHUTDOWN)
    out.code = String(CODE_UNEXPECTED_REBOOT)
    out.message = cut("Rebooted with no clean shutdown (boot " + boot + ")", MAX_MESSAGE)
    return out^


def _asserted_record(found: _Finding, boot_id: String, now_unix: UInt64) -> Record:
    """The `capacity_short` assertion of `found`, in the boot `boot_id`."""
    var out = Record()
    out.event_id = digest_id(String(SOURCE_BASELINE), [boot_id.copy(), found.subject.copy()])
    out.time_unix = now_unix
    out.boot_id = boot_id.copy()
    out.component = found.component.copy()
    out.subject = cut(found.subject, MAX_SUBJECT)
    out.severity = "warning"
    out.state = "asserted"
    out.source = String(SOURCE_BASELINE)
    out.code = String(CODE_CAPACITY_SHORT)
    out.message = cut(found.message, MAX_MESSAGE)
    out.raw = cut(found.raw, MAX_RAW)
    return out^


def ended_record(open: Open, boot_id: String, now_unix: UInt64) -> Record:
    """The deassertion that ends the `capacity_short` assertion `open`, written in the boot `boot_id`."""
    var out = Record()
    out.event_id = digest_id("baseline-end", [open.event_id.copy()])
    out.time_unix = now_unix
    out.boot_id = boot_id.copy()
    out.component = open.component.copy()
    out.subject = cut(open.finding, MAX_SUBJECT)
    out.severity = "info"
    out.state = "deasserted"
    out.source = String(SOURCE_BASELINE)
    out.code = String(CODE_CAPACITY_SHORT)
    out.message = cut("Capacity restored: " + open.finding, MAX_MESSAGE)
    out.about = open.event_id.copy()
    return out^


def _findings(base: HostBaseline, input: Judged, report: Capacity) -> List[_Finding]:
    """Everything `report` is short of against the baseline `base`, whose high-water marks already hold the report."""
    var found = List[_Finding]()
    var mem = _memory(base, input, report)
    if mem:
        found.append(mem.take())
    var cpu = _cpus(base.high, report)
    if cpu:
        found.append(cpu.take())
    var gone = _disks(base.high, report)
    for i in range(len(gone)):
        found.append(gone[i].copy())
    var lost = _nics(base.high, report)
    for i in range(len(lost)):
        found.append(lost[i].copy())
    return found^


def _memory(base: HostBaseline, input: Judged, report: Capacity) -> Optional[_Finding]:
    """The memory finding: `MemTotal` more than 1% or 1 GiB (the larger) under the high-water mark, under 95% of the installed
    memory, or the populated SMBIOS slots that are not the inventory's count of modules or do not sum to its installed memory. A
    `MemTotal` of 0 was not read and is judged by neither of the first two."""
    var high = base.high.mem_total_kib
    var mem = report.mem_total_kib
    var installed = base.installed_memory_bytes
    var fell = mem > 0 and mem < saturating_sub(high, max(high // 100, GIB_KIB))
    var under = mem > 0 and installed > 0 and under_installed(mem, installed)
    var populated = 0
    var sum = UInt64(0)
    for i in range(len(report.memory_devices)):
        if report.memory_devices[i].size_bytes > 0:
            populated += 1
            sum = saturating_add(sum, report.memory_devices[i].size_bytes)
    var unlike = (
        input.smbios_ok
        and populated > 0
        and installed > 0
        and (count_differs(populated, base.memory_modules) or sum != installed)
    )
    if not fell and not under and not unlike:
        return Optional[_Finding]()
    var listed = input.smbios_ok and (populated > 0 or len(input.empty_slots) > 0)
    var slot_at = Optional[_Culprit]()
    if listed:
        slot_at = _culprit(base.high.memory_devices, report, input.empty_slots)
    var was = high if high > mem else installed // 1024
    var short = saturating_sub(was, mem)
    var head = String("Memory short")
    if short > 0:
        head = "Memory " + gib(short) + " GiB short"
    var before = String()
    if high > mem:
        before = ", was " + String(high) + " kB"
    var slot = String()
    var tail = String()
    var subject = String("memory")
    if slot_at:
        ref culprit = slot_at.value()
        slot = "; " + culprit.locator + " " + culprit.state
        tail = " | SMBIOS " + culprit.locator + ": " + culprit.raw
        subject = culprit.locator.copy()
    var inventory = String()
    if installed != 0:
        if base.memory_modules == 0:
            inventory = " (inventory: " + gib(installed // 1024) + " GiB)"
        else:
            inventory = (
                " (inventory: "
                + String(base.memory_modules)
                + " x "
                + gib(installed // 1024 // UInt64(base.memory_modules))
                + " GiB)"
            )
    return Optional[_Finding](
        _Finding(
            "memory",
            subject,
            head + ": MemTotal " + String(mem) + " kB" + before + slot + inventory,
            "MemTotal: " + String(mem) + " kB" + tail,
        )
    )


def _culprit(high: List[Slot], report: Capacity, empty: List[String]) -> Optional[_Culprit]:
    """The first slot the high-water mark holds that the report lacks or holds smaller, else the first slot the report lists with
    no module."""
    for i in range(len(high)):
        var at = -1
        for j in range(len(report.memory_devices)):
            if report.memory_devices[j].locator == high[i].locator:
                at = j
                break
        if at < 0:
            var is_empty = False
            for j in range(len(empty)):
                if empty[j] == high[i].locator:
                    is_empty = True
            if is_empty:
                return Optional[_Culprit](_Culprit(high[i].locator, "empty", "no module"))
            return Optional[_Culprit](_Culprit(high[i].locator, "missing", "no module"))
        if report.memory_devices[at].size_bytes < high[i].size_bytes:
            return Optional[_Culprit](_Culprit(high[i].locator, "smaller", "smaller module"))
    if len(empty) > 0:
        return Optional[_Culprit](_Culprit(empty[0], "empty", "no module"))
    return Optional[_Culprit]()


def _cpus(high: Capacity, report: Capacity) -> Optional[_Finding]:
    """The CPUs finding: fewer present than the high-water mark."""
    if report.cpus_present >= high.cpus_present:
        return Optional[_Finding]()
    var now = String(report.cpus_present)
    var was = String(high.cpus_present)
    return Optional[_Finding](_Finding("cpu", "CPUs", "CPUs: " + now + " present, was " + was, "cpus_present " + now + ", high " + was))


def _same_disk(was: Disk, now: Disk) -> Bool:
    """Whether the disk `was` of the baseline is the disk `now` of a report: by the digest of their serial when the baseline's
    disk has one, else by name."""
    if was.serial_digest == 0:
        return was.name == now.name
    return was.serial_digest == now.serial_digest


def _disks(high: Capacity, report: Capacity) -> List[_Finding]:
    """The disk findings: a disk of the high-water mark that the report lacks or holds smaller."""
    var out = List[_Finding]()
    for i in range(len(high.disks)):
        ref was = high.disks[i]
        var at = -1
        for j in range(len(report.disks)):
            if _same_disk(was, report.disks[j]):
                at = j
                break
        var message: String
        if at < 0:
            message = "Disk " + was.name + " missing, was " + String(was.size_bytes) + " bytes"
        elif report.disks[at].size_bytes < was.size_bytes:
            message = (
                "Disk "
                + was.name
                + " smaller: "
                + String(report.disks[at].size_bytes)
                + " bytes, was "
                + String(was.size_bytes)
                + " bytes"
            )
        else:
            continue
        out.append(_Finding("disk", was.name, message, message))
    return out^


def _nics(high: Capacity, report: Capacity) -> List[_Finding]:
    """The NIC findings: an interface of the high-water mark (it had a carrier) that the report lacks or holds with no carrier."""
    var out = List[_Finding]()
    for i in range(len(high.nics)):
        ref was = high.nics[i]
        var carrier = False
        for j in range(len(report.nics)):
            if report.nics[j].name == was.name:
                carrier = report.nics[j].speed_mbps != 0
                break
        if carrier:
            continue
        out.append(
            _Finding(
                "pcie",
                was.name,
                "NIC " + was.name + " lost its link, was " + String(was.speed_mbps) + " Mb/s",
                "nic " + was.name + ": no carrier, was " + String(was.speed_mbps) + " Mb/s",
            )
        )
    return out^


def _high_water(high: Capacity, report: Capacity) -> Capacity:
    """The high-water marks `high` holds with `report`'s: the most memory and CPUs, each memory slot at its largest, each disk at
    its largest (by the digest of its serial, else its name), each interface with a carrier at its fastest."""
    var next = high.copy()
    next.mem_total_kib = max(high.mem_total_kib, report.mem_total_kib)
    next.cpus_present = max(high.cpus_present, report.cpus_present)
    for i in range(len(report.memory_devices)):
        ref slot = report.memory_devices[i]
        if slot.size_bytes == 0:
            continue
        var at = -1
        for j in range(len(next.memory_devices)):
            if next.memory_devices[j].locator == slot.locator:
                at = j
                break
        if at >= 0:
            next.memory_devices[at].size_bytes = max(next.memory_devices[at].size_bytes, slot.size_bytes)
        else:
            next.memory_devices.append(slot.copy())
    for i in range(len(report.disks)):
        ref disk = report.disks[i]
        var at = -1
        for j in range(len(next.disks)):
            if _same_disk(next.disks[j], disk):
                at = j
                break
        if at >= 0:
            next.disks[at].size_bytes = max(next.disks[at].size_bytes, disk.size_bytes)
        else:
            next.disks.append(disk.copy())
    for i in range(len(report.nics)):
        ref nic = report.nics[i]
        if nic.speed_mbps == 0:
            continue
        var at = -1
        for j in range(len(next.nics)):
            if next.nics[j].name == nic.name:
                at = j
                break
        if at >= 0:
            next.nics[at].speed_mbps = max(next.nics[at].speed_mbps, nic.speed_mbps)
        else:
            next.nics.append(Nic(nic.name, nic.speed_mbps))
    return next^
