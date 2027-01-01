# =============================================================================
# testing_health.mojo -- the host health messages the bounds tests are written with.
# =============================================================================
#
# The helpers of crates/hostkeeper-proto/tests/support/host_health.rs (`sel_record`, `incident`, `record_at_bound`, `fullest`): the
# incident's health (docs/design/host-health-alerts.md section 2.2) and the fullest one within the bounds. No production module
# imports this one.
# =============================================================================

from hostkeeper_proto.host_health import (
    Baseline,
    BaselineDisk,
    BaselineNic,
    FilesystemUse,
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    HostHealth,
    MemoryDevice,
    SourceState,
    SourceStatus,
)

from hostkeeper_coordinator_alerts.health_bounds import (
    MAX_BOOT_ID,
    MAX_CODE,
    MAX_DISK_NAME,
    MAX_EVENT_ID,
    MAX_EVENTS,
    MAX_MESSAGE,
    MAX_NIC_NAME,
    MAX_RAW,
    MAX_SMT,
    MAX_SOURCE,
    MAX_SUBJECT,
)

comptime U64_MAX: UInt64 = 18446744073709551615
comptime U32_MAX: UInt32 = 4294967295


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def sel_record() -> HardwareEvent:
    """The incident's record of DIMM D1, read from the BMC's event log after the reboot, as section 2.2 of the design gives it (less
    what the coordinator adds)."""
    return HardwareEvent(
        "sel:01a4@1790000000",
        1_795_662_012,
        True,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_MEMORY),
        "DIMM D1",
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        "sel",
        "memory_uncorrectable",
        "Uncorrectable ECC error on DIMM D1",
        "01a4 | 11/26/2026 | 03:00:12 | Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted",
        String(),
    )


def incident() -> HostHealth:
    """The incident host's health in the first heartbeats of the new boot: the SEL record, the capacity with D1 empty, and its
    sources."""
    var events = List[HardwareEvent]()
    events.append(sel_record())
    var devices = List[MemoryDevice]()
    devices.append(MemoryDevice("DIMM D1", 0))
    devices.append(MemoryDevice("DIMM D2", UInt64(16) << 30))
    var disks = List[BaselineDisk]()
    disks.append(BaselineDisk("nvme0n1", 1_920_383_410_176, 0x0123_4567_89AB_CDEF))
    var nics = List[BaselineNic]()
    nics.append(BaselineNic("eno1", 25_000))
    var baseline = Baseline(251_543_660, devices^, 64, 64, "on", disks^, nics^)
    var sources = List[SourceState]()
    sources.append(SourceState("sel", SourceStatus(SourceStatus.SOURCE_STATUS_OK), String()))
    sources.append(
        SourceState("rasdaemon", SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), "database is locked")
    )
    var filesystems = List[FilesystemUse]()
    filesystems.append(FilesystemUse("/", 1_888_000_000_000, 1_200_000_000_000))
    return HostHealth(
        events^, Optional[Baseline](baseline^), "b7c1", 1_795_662_060, False, sources^, filesystems^
    )


def record_at_bound(n: Int) -> HardwareEvent:
    """Record `n` with every text at its bound."""
    var digits = String(n)
    var id = "sel:" + repeat("0", 4 - digits.byte_length()) + digits + "@"
    return HardwareEvent(
        id + repeat("0", MAX_EVENT_ID - id.byte_length()),
        U64_MAX,
        True,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_HOST),
        repeat("s", MAX_SUBJECT),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED),
        repeat("e", MAX_SOURCE),
        repeat("c", MAX_CODE),
        repeat("m", MAX_MESSAGE),
        repeat("r", MAX_RAW),
        repeat("a", MAX_EVENT_ID),
    )


def fullest() -> HostHealth:
    """The fullest health the daemon sends in a beat after a boot's first ones: 6 records with every text at its bound, and a
    baseline with no memory devices, 2 disks and 2 interfaces at their bounds; no sources."""
    var events = List[HardwareEvent]()
    for n in range(MAX_EVENTS):
        events.append(record_at_bound(n))
    var disks = List[BaselineDisk]()
    var nics = List[BaselineNic]()
    for _ in range(2):
        disks.append(BaselineDisk(repeat("d", MAX_DISK_NAME), U64_MAX, U64_MAX))
        nics.append(BaselineNic(repeat("n", MAX_NIC_NAME), U32_MAX))
    var baseline = Baseline(U64_MAX, List[MemoryDevice](), U32_MAX, U32_MAX, repeat("t", MAX_SMT), disks^, nics^)
    return HostHealth(
        events^,
        Optional[Baseline](baseline^),
        repeat("0", MAX_BOOT_ID),
        U64_MAX,
        True,
        List[SourceState](),
        List[FilesystemUse](),
    )
