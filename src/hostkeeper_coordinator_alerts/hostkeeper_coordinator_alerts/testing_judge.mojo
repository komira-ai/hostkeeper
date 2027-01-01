# =============================================================================
# testing_judge.mojo -- what the tests of the judge of a host's capacity and boot are written with.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/baseline_judge_tests.rs (`slot`, `disk`, `nic`, `confirmed`, `report`,
# `records`, `asserted`, `messages`, `two_modules`, `smbios`, `rebooted`, `boot`). No production module imports this one.
# =============================================================================

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Slot
from hostkeeper_coordinator_alerts.baseline_judge import Judged, judge
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.testing_baseline import NOW, capacity, gib

comptime GIB: UInt64 = 1_048_576
"""A GiB in KiB."""

comptime HOST_KIB: UInt64 = 268_435_456
"""The `MemTotal` of a host of 256 GiB, KiB."""


def slot(locator: String, gibs: UInt64) -> Slot:
    """The memory slot `locator` holding a module of `gibs` GiB."""
    return Slot(locator, gib(gibs))


def disk(name: String, size_bytes: UInt64, serial_digest: UInt64) -> Disk:
    """The disk `name`."""
    return Disk(name, size_bytes, serial_digest)


def nic(name: String, speed_mbps: UInt32) -> Nic:
    """The interface `name`."""
    return Nic(name, speed_mbps)


def confirmed(high: Capacity) -> HostBaseline:
    """A baseline an operator confirmed, whose marks and last report are `high`, in the boot `b1`, a thousand seconds old."""
    var out = HostBaseline()
    out.confirmed = True
    out.last = high.copy()
    out.high = high.copy()
    out.boot_id = "b1"
    out.boot_first_unix = NOW - 1_000
    return out^


def report(said: Capacity) -> Judged:
    """A report of `said`, in the boot `b1`, after a clean shutdown."""
    var out = Judged()
    out.boot_id = "b1"
    out.boot_unix = NOW - 1_000
    out.clean_previous_shutdown = True
    out.capacity = Optional[Capacity](said.copy())
    return out^


def records(prev: HostBaseline, input: Judged) -> List[Record]:
    """The records `input` owes when judged at `NOW` against `prev`."""
    var judged = judge(prev, input, NOW)
    return judged.records.copy()


def asserted(component: String, subject: String, message: String, raw: String) -> Record:
    """The assertion of `capacity_short` in the boot `b1` at `NOW` that the judge writes."""
    var out = Record()
    out.event_id = digest_id("baseline", ["b1", subject.copy()])
    out.time_unix = NOW
    out.boot_id = "b1"
    out.component = component.copy()
    out.subject = subject.copy()
    out.severity = "warning"
    out.state = "asserted"
    out.source = "baseline"
    out.code = "capacity_short"
    out.message = message.copy()
    out.raw = raw.copy()
    return out^


def messages(written: List[Record]) -> List[String]:
    """The messages of `written`."""
    var out = List[String]()
    for i in range(len(written)):
        out.append(written[i].message.copy())
    return out^


def two_modules() -> HostBaseline:
    """A confirmed baseline of a host of 256 GiB whose inventory names two modules of 16 GiB in `DIMM D1` and `DIMM D2`."""
    var both = capacity(HOST_KIB)
    both.memory_devices.append(slot("DIMM D1", 16))
    both.memory_devices.append(slot("DIMM D2", 16))
    var out = confirmed(both)
    out.installed_memory_bytes = gib(32)
    out.memory_modules = 2
    return out^


def smbios(var devices: List[Slot], empty: List[String], smbios_ok: Bool) -> Judged:
    """A report of a host of 256 GiB listing the populated slots `devices` and the empty slots `empty`, whose SMBIOS was read or
    not (`smbios_ok`)."""
    var said = capacity(HOST_KIB)
    said.memory_devices = devices^
    var out = report(said)
    out.empty_slots = empty.copy()
    out.smbios_ok = smbios_ok
    return out^


def rebooted(boot: String, time_unix: UInt64, message: String) -> Record:
    """The `unexpected_reboot` record of the boot `boot`."""
    var out = Record()
    out.event_id = digest_id("shutdown", [boot.copy()])
    out.time_unix = time_unix
    out.boot_id = boot.copy()
    out.component = "host"
    out.subject = "host"
    out.severity = "warning"
    out.state = "event"
    out.source = "shutdown"
    out.code = "unexpected_reboot"
    out.message = message.copy()
    return out^


def boot(boot: String, began: UInt64, clean: Bool) -> Judged:
    """A report of nothing but a boot `boot` that began at `began`, after a clean shutdown or not (`clean`)."""
    var out = Judged()
    out.boot_id = boot.copy()
    out.boot_unix = began
    out.clean_previous_shutdown = clean
    return out^
