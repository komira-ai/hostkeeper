# =============================================================================
# mac_capacity.mojo -- a Mac's capacity, as the heartbeat's `HostHealth.baseline` carries it: the memory, the CPUs and the internal
# disks, read from `sysctl` and from `system_profiler -json`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_capacity.rs (docs/host-health-alerts.md sections 3.2 and 4.1), which the coordinator
# compares with the host's baseline. Nothing here runs a program: `capacity` judges what the reader of `mac_health` got.
#   * Memory (`mem_total_kib`): `hw.memsize` (bytes) in KiB; when `sysctl` gave none, the `physical_memory` of `SPHardwareDataType`
#     (`16 GB`, read as GiB: Apple's `GB` here counts 2^30 bytes).
#   * CPUs (`cpus_present`, `cpus_online`): `hw.physicalcpu` and `hw.logicalcpu`; when `sysctl` gave none, the total of
#     `SPHardwareDataType`'s `number_processors` (`proc 10:8:2`, the total first, or a plain count) for both.
#   * Disks (`disks`, at most `MAX_DISKS`): each device of `SPNVMeDataType` that has a BSD name and a size and is not removable: its
#     BSD name (`disk0`), its `size_in_bytes`, and the first 8 bytes of the SHA-256 of its `device_serial` (0 with none), so the
#     serial is never sent.
# A Mac has no memory devices to list (Apple silicon has no SMBIOS table), no `smt/control` and no NIC the compare reads, so those
# stay empty: a capacity compare, not a memory error watch (decision 5 of the design).
#
# `sysctl -n hw.memsize hw.physicalcpu hw.logicalcpu` prints one value a line, in that order; its output is read only when it has
# exactly three numbers. `system_profiler`'s output is read only when it parses as JSON of its shape; one that does not (cut at the
# output cap, or another program's words) gives nothing, and the `sysctl`s alone still give memory and CPUs.
#
# Deviations from the Rust:
#   * The fixed argument lists (`CAPACITY_SYSCTL_ARGS`, `PROFILER_ARGS`) are the functions `capacity_sysctl_argv` and
#     `profiler_argv`, which give the whole argv with the program first, as the runner takes it.
#   * The JSON is read with komira's `json`, by the shape serde's derive reads (a member of the wrong type, `null` for a list, or
#     an element that is not an object refuses the whole output; a member named twice reads its last value).
#   * Text splits at ASCII white space and `\n`.
#
# Not ported: none.
# =============================================================================

from crypto import sha256
from json import JsonValue, parse_json_bytes

from hostkeeper_proto.host_health import Baseline, BaselineDisk, BaselineNic, MemoryDevice
from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.health_bounds import MAX_DISK_NAME, MAX_DISKS, cut
from hostkeeper_daemon_health.kernel_text import lines, parse_u64, words
from hostkeeper_daemon_health.mac_json import list_member, member, text_member, uint_member, uint_of

comptime SYSCTL = "/usr/sbin/sysctl"
"""The program that prints the memory and the CPUs."""

comptime SYSTEM_PROFILER = "/usr/sbin/system_profiler"
"""The program that prints the hardware inventory."""

comptime _GIB: UInt64 = 1 << 30
"""Bytes in a GiB."""


def capacity_sysctl_argv() -> List[String]:
    """`sysctl -n hw.memsize hw.physicalcpu hw.logicalcpu`: the memory and the CPUs, one value a line."""
    var out = List[String]()
    out.append(String(SYSCTL))
    out.append("-n")
    out.append("hw.memsize")
    out.append("hw.physicalcpu")
    out.append("hw.logicalcpu")
    return out^


def profiler_argv() -> List[String]:
    """`system_profiler -json SPHardwareDataType SPNVMeDataType`: the hardware overview and the NVMe disks, as JSON."""
    var out = List[String]()
    out.append(String(SYSTEM_PROFILER))
    out.append("-json")
    out.append("SPHardwareDataType")
    out.append("SPNVMeDataType")
    return out^


@fieldwise_init
struct Sysctls(ImplicitlyCopyable, Movable):
    """What `sysctl` printed, read."""

    var memsize: UInt64
    """`hw.memsize`, bytes."""
    var physical_cpus: UInt32
    """`hw.physicalcpu`."""
    var logical_cpus: UInt32
    """`hw.logicalcpu`."""


def _u32(text: String) -> Optional[UInt32]:
    var value = parse_u64(text)
    if value and value.value() <= UInt64(UInt32.max):
        return Optional[UInt32](UInt32(value.value()))
    return Optional[UInt32]()


def parse_sysctls(text: String) -> Optional[Sysctls]:
    """The output of `capacity_sysctl_argv`; none unless it is exactly three numbers, one a line."""
    var values = List[String]()
    for line in lines(text):
        var trimmed = trim(line)
        if trimmed.byte_length() > 0:
            values.append(trimmed^)
    if len(values) != 3:
        return Optional[Sysctls]()
    var memsize = parse_u64(values[0])
    var physical = _u32(values[1])
    var logical = _u32(values[2])
    if not memsize or not physical or not logical:
        return Optional[Sysctls]()
    return Optional[Sysctls](Sysctls(memsize.value(), physical.value(), logical.value()))


struct Profile(Copyable, Movable):
    """What `system_profiler` printed, as much of it as the capacity reads."""

    var memory_bytes: UInt64
    """`physical_memory`, bytes; 0 when not given or not read."""
    var cpus: UInt32
    """The total of `number_processors`; 0 when not given or not read."""
    var disks: List[BaselineDisk]
    """The disks, in the order printed, removable ones left out."""

    def __init__(out self):
        self.memory_bytes = 0
        self.cpus = 0
        self.disks = List[BaselineDisk]()


def parse_profile(text: String) -> Optional[Profile]:
    """The output of `system_profiler` with `profiler_argv`; none when it is not JSON of that shape."""
    var json = JsonValue.null()
    try:
        json = parse_json_bytes(List[UInt8](text.as_bytes()))
    except:
        return Optional[Profile]()
    if not json.is_object():
        return Optional[Profile]()
    var ok = True
    var hardware = list_member(json, "SPHardwareDataType", ok)
    var controllers = list_member(json, "SPNVMeDataType", ok)
    var memory = Optional[String]()
    var processors = JsonValue.null()
    for i in range(len(hardware)):
        if not hardware[i].is_object():
            return Optional[Profile]()
        var this_memory = text_member(hardware[i], "physical_memory", ok)
        if i == 0:
            memory = this_memory^
            processors = member(hardware[i], "number_processors")
    var disks = List[BaselineDisk]()
    for c in range(len(controllers)):
        if not controllers[c].is_object():
            return Optional[Profile]()
        var items = list_member(controllers[c], "_items", ok)
        for d in range(len(items)):
            if not items[d].is_object():
                return Optional[Profile]()
            var name = text_member(items[d], "bsd_name", ok)
            var size = uint_member(items[d], "size_in_bytes", ok)
            var serial = text_member(items[d], "device_serial", ok)
            var removable = text_member(items[d], "removable_media", ok)
            if not ok:
                return Optional[Profile]()
            if removable and removable.value() == "yes":
                continue
            if not name or name.value().byte_length() == 0 or not size:
                continue
            var digest = UInt64(0)
            if serial:
                digest = serial_digest(serial.value())
            disks.append(BaselineDisk(cut(name.value(), MAX_DISK_NAME), size.value(), digest))
    if not ok:
        return Optional[Profile]()
    var profile = Profile()
    if memory:
        var bytes = _parse_memory(memory.value())
        if bytes:
            profile.memory_bytes = bytes.value()
    var cpus = _parse_processors(processors)
    if cpus:
        profile.cpus = cpus.value()
    profile.disks = disks^
    return Optional[Profile](profile^)


def _parse_memory(text: String) -> Optional[UInt64]:
    """`16 GB` (or `16 GiB`, `512 MB`) as bytes, `GB` and `MB` counted in powers of two as macOS counts installed memory."""
    var w = words(text)
    if len(w) != 2:
        return Optional[UInt64]()
    var amount = parse_u64(w[0])
    if not amount:
        return Optional[UInt64]()
    var unit: UInt64
    if w[1] == "GB" or w[1] == "GiB":
        unit = _GIB
    elif w[1] == "MB" or w[1] == "MiB":
        unit = 1 << 20
    elif w[1] == "TB" or w[1] == "TiB":
        unit = _GIB << 10
    else:
        return Optional[UInt64]()
    if amount.value() > UInt64.max // unit:
        return Optional[UInt64]()
    return Optional[UInt64](amount.value() * unit)


def _parse_processors(value: JsonValue) -> Optional[UInt32]:
    """`number_processors`: `proc 10:8:2` (the total, then each kind's count) or a plain count, as a string or a number; its
    total."""
    if value.is_number():
        var number = uint_of(value)
        if number and number.value() <= UInt64(UInt32.max):
            return Optional[UInt32](UInt32(number.value()))
        return Optional[UInt32]()
    if not value.is_string():
        return Optional[UInt32]()
    var text = String()
    try:
        text = value.as_string()
    except:
        return Optional[UInt32]()
    var counts = text.copy()
    if text.startswith("proc "):
        counts = String(text[byte=5 : text.byte_length()])
    return _u32(trim(String(counts.split(":")[0])))


def serial_digest(serial: String) -> UInt64:
    """The first 8 bytes of the SHA-256 of `serial` (trimmed), as a big-endian integer; 0 for an empty serial."""
    var trimmed = trim(serial)
    if trimmed.byte_length() == 0:
        return 0
    var digest = sha256(trimmed.as_bytes())
    var value = UInt64(0)
    for i in range(8):
        value = (value << 8) | UInt64(digest[i])
    return value


def capacity(sysctls: Optional[Sysctls], profile: Optional[Profile]) -> Optional[Baseline]:
    """The capacity of the Mac from what `sysctl` and `system_profiler` gave (either may be none); none when neither gave anything
    the capacity reads."""
    var memsize: UInt64
    var physical: UInt32
    var logical: UInt32
    if sysctls:
        memsize = sysctls.value().memsize
        physical = sysctls.value().physical_cpus
        logical = sysctls.value().logical_cpus
    elif profile:
        memsize = profile.value().memory_bytes
        physical = profile.value().cpus
        logical = profile.value().cpus
    else:
        return Optional[Baseline]()
    var disks = List[BaselineDisk]()
    if profile:
        for i in range(min(len(profile.value().disks), MAX_DISKS)):
            disks.append(profile.value().disks[i].copy())
    if memsize == 0 and physical == 0 and len(disks) == 0:
        return Optional[Baseline]()
    return Optional[Baseline](
        Baseline(memsize // 1024, List[MemoryDevice](), physical, logical, String(), disks^, List[BaselineNic]())
    )
