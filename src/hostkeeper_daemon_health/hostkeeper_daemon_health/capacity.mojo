# =============================================================================
# capacity.mojo -- a Linux host's capacity as the heartbeat's host health carries it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/capacity.rs (`HostHealth.baseline`, docs/design/host-health-alerts.md sections 3.1
# and 4.3): `MemTotal`, the memory devices of the SMBIOS table, the CPUs present and online and the kernel's SMT control, the
# physical disks and the network interfaces that have a device. The daemon only reports; the coordinator keeps the baseline
# and judges it. Everything is read from files under the host's root (`/` on a host, a scratch directory in the tests), with
# no program run and nothing written:
#
#   * Memory: `MemTotal` of `MEMINFO`, in KiB; the SMBIOS memory devices (type 17) of `SMBIOS_ENTRIES`, the raw entries the
#     kernel exports, decoded by `parse_memory_device`, populated or not, in the order of their instance. Whether the table
#     was read is the source state `SMBIOS_SOURCE`: `unsupported` with no entries directory, `unreadable` when an entry cannot
#     be read or decoded or there are more populated devices than the bound, with the first reason; the devices that decoded
#     are sent either way.
#   * CPUs: the lists of `CPU_PRESENT` and `CPU_ONLINE` counted, and `SMT_CONTROL` as it reads.
#   * Disks of `BLOCK_DIR`, by name, physical only: no `loop`, `ram`, `zram`, `dm-`, `md`, `nbd` or `sr` device, none without a
#     `device`, no removable one and none attached through USB. Each with its size and an 8-byte digest of its serial
#     (`serial_digest`), so the disk is known again and its serial is not sent.
#   * Network interfaces of `NET_DIR`, by name, those with a `device` only and no SR-IOV virtual function (a `device/physfn`);
#     each with its speed while it has carrier, 0 otherwise.
#
# Each list keeps its bound (32 memory devices, the populated ones first when there are more; 16 disks and 8 interfaces, by
# name) and each text its length. A file that cannot be read gives 0 or nothing for its value, never an error of the heartbeat.
# A kdump boot (a `PROC_VMCORE`, or `elfcorehdr=` on the kernel's command line) reports no capacity at all.
#
# Deviations from the Rust:
#   * `Result<MemoryDevice, SmbiosError>` is `raises SmbiosError`; the raw entry is a `Span[UInt8]`.
#   * A directory holding a name that is not UTF-8 cannot be listed by komira's `list_dir` (it refuses the whole directory), so
#     the SMBIOS entries directory is read as absent then, and a `block` or `net` directory as empty; the Rust passes the one
#     name over and reads the rest. A host's kernel names these directories in ASCII.
#   * "Exists" (a `device` link, `proc/vmcore`) is "its path can be resolved" (`real_path`): a link that leads nowhere does not
#     exist, as in Rust's `Path::exists`.
#   * `names` and the disks read what `list_names` lists, whose order is the byte order the Rust sorts to.
# =============================================================================

from crypto import sha256

from hostkeeper_proto.host_health import (
    Baseline,
    BaselineDisk,
    BaselineNic,
    MemoryDevice,
    SourceState,
    SourceStatus,
)
from hostkeeper_steps._sys import join, list_names, read_file, read_text, real_path
from hostkeeper_steps._text import trim, utf8_lossy

from hostkeeper_daemon_health.capacity_text import (
    U32_MAX,
    U64_MAX,
    lines,
    parse_unsigned,
    split_ascii_whitespace,
    split_char,
)
from hostkeeper_daemon_health.health_state import byte_less
from hostkeeper_daemon_health.health_bounds import (
    MAX_DISK_NAME,
    MAX_DISKS,
    MAX_LOCATOR,
    MAX_MEMORY_DEVICES,
    MAX_NIC_NAME,
    MAX_NICS,
    MAX_SMT,
    MAX_SOURCE_REASON,
    cut,
)

comptime MEMINFO = "proc/meminfo"
"""The kernel's memory counters, under the host's root."""

comptime SMBIOS_ENTRIES = "sys/firmware/dmi/entries"
"""The SMBIOS table's entries the kernel exports, one directory `<type>-<instance>` each holding its `raw` bytes, under the
host's root."""

comptime CPU_PRESENT = "sys/devices/system/cpu/present"
"""The CPUs the kernel counts as present, a CPU list, under the host's root."""

comptime CPU_ONLINE = "sys/devices/system/cpu/online"
"""The CPUs online, a CPU list, under the host's root."""

comptime SMT_CONTROL = "sys/devices/system/cpu/smt/control"
"""The kernel's SMT control, under the host's root."""

comptime BLOCK_DIR = "sys/block"
"""The block devices, under the host's root."""

comptime NET_DIR = "sys/class/net"
"""The network interfaces, under the host's root."""

comptime PROC_VMCORE = "proc/vmcore"
"""The previous kernel's memory, present only in a kdump capture kernel, under the host's root."""

comptime PROC_CMDLINE = "proc/cmdline"
"""The kernel's command line, under the host's root."""

comptime SMBIOS_SOURCE = "smbios"
"""The source state's name of the SMBIOS memory devices."""

comptime MEMORY_DEVICE_TYPE: UInt8 = 17
"""The SMBIOS structure type of a memory device."""


def not_disks() -> List[String]:
    """The block devices that are never a physical disk, by the start of their name."""
    var out = List[String]()
    out.append("loop")
    out.append("ram")
    out.append("zram")
    out.append("dm-")
    out.append("md")
    out.append("nbd")
    out.append("sr")
    return out^


struct Capacity(Copyable, Movable):
    """The host's capacity as one heartbeat reports it."""

    var baseline: Baseline
    """What the heartbeat's `HostHealth.baseline` carries."""
    var smbios: SourceState
    """Whether the SMBIOS memory devices were read (`SMBIOS_SOURCE`)."""

    def __init__(out self, var baseline: Baseline, var smbios: SourceState):
        self.baseline = baseline^
        self.smbios = smbios^


struct SmbiosError(Copyable, Equatable, Movable, Writable):
    """Why one SMBIOS memory device entry was not decoded."""

    comptime NOT_MEMORY_DEVICE: Int = 0
    """The entry is not a memory device: `found` is the type it gives."""
    comptime SHORT: Int = 1
    """The entry is shorter than its header says, or than the fields it is read for: `size` is its length in bytes."""
    comptime UNTERMINATED: Int = 2
    """The entry's strings are not ended by two zero bytes."""
    comptime UNKNOWN_SIZE: Int = 3
    """The device says its size is unknown: `locator` is its slot."""

    var kind: Int
    """Which of the four this is."""
    var found: Int
    """The type of a `NOT_MEMORY_DEVICE` entry."""
    var size: Int
    """The length of a `SHORT` entry."""
    var locator: String
    """The slot of an `UNKNOWN_SIZE` device."""

    def __init__(out self, kind: Int, found: Int, size: Int, locator: String):
        self.kind = kind
        self.found = found
        self.size = size
        self.locator = locator.copy()

    @staticmethod
    def not_memory_device(found: Int) -> Self:
        """The entry is of type `found`, not a memory device."""
        return Self(Self.NOT_MEMORY_DEVICE, found, 0, String())

    @staticmethod
    def short(size: Int) -> Self:
        """The entry of `size` bytes is cut short."""
        return Self(Self.SHORT, 0, size, String())

    @staticmethod
    def unterminated() -> Self:
        """The entry's strings are not terminated."""
        return Self(Self.UNTERMINATED, 0, 0, String())

    @staticmethod
    def unknown_size(locator: String) -> Self:
        """The device in the slot `locator` reports an unknown size."""
        return Self(Self.UNKNOWN_SIZE, 0, 0, locator)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.size == other.size
            and self.locator == other.locator
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The text of Rust's `Display`."""
        if self.kind == Self.NOT_MEMORY_DEVICE:
            writer.write("entry of type ", self.found, ", not a memory device")
        elif self.kind == Self.SHORT:
            writer.write("entry of ", self.size, " bytes is cut short")
        elif self.kind == Self.UNTERMINATED:
            writer.write("entry's strings are not terminated")
        else:
            writer.write(self.locator, " reports an unknown size")


def _exists(path: String) -> Bool:
    """Whether something is at `path`, a link followed (`Path::exists`)."""
    try:
        _ = real_path(path)
        return True
    except:
        return False


def _kdump_boot(root: String) -> Bool:
    """Whether the host whose root is `root` runs a kdump capture kernel."""
    if _exists(join(root, PROC_VMCORE)):
        return True
    try:
        var words = split_ascii_whitespace(read_text(join(root, PROC_CMDLINE)))
        for i in range(len(words)):
            if words[i].startswith("elfcorehdr="):
                return True
    except:
        pass
    return False


def parse_mem_total(meminfo: String) -> UInt64:
    """`MemTotal` of a `/proc/meminfo`, in KiB; 0 when it has none."""
    var rows = lines(meminfo)
    for i in range(len(rows)):
        if rows[i].startswith("MemTotal:"):
            var words = split_ascii_whitespace(String(rows[i][byte=9:]))
            if len(words) == 0:
                return 0
            var kib = parse_unsigned(words[0], U64_MAX)
            if kib:
                return kib.value()
            return 0
    return 0


def parse_cpu_list(list: String) -> UInt32:
    """How many CPUs a kernel CPU list (`0-27`, `0-3,8-11`, `0`) names; 0 for an empty or malformed list."""
    var count = UInt64(0)
    var parts = split_char(trim(list), UInt8(ord(",")))
    for i in range(len(parts)):
        var first = parts[i].copy()
        var last = parts[i].copy()
        var dash = parts[i].find("-").or_else(-1)
        if dash >= 0:
            first = String(parts[i][byte=:dash])
            last = String(parts[i][byte = dash + 1 :])
        var low = parse_unsigned(first, U32_MAX)
        var high = parse_unsigned(last, U32_MAX)
        if not low or not high or low.value() > high.value():
            return 0
        count = min(count + (high.value() - low.value() + 1), U32_MAX)
    return UInt32(count)


def _cpu_count(root: String, list: String) -> UInt32:
    try:
        return parse_cpu_list(read_text(join(root, list)))
    except:
        return 0


def _u16_at(raw: Span[UInt8, _], at: Int) -> UInt16:
    """The little-endian `u16` at `at`."""
    return UInt16(raw[at]) | (UInt16(raw[at + 1]) << 8)


def _strings(area: Span[UInt8, _]) raises SmbiosError -> List[String]:
    """The strings that follow an SMBIOS entry's formatted area: each ended by a zero byte, the set by a second one (two zero
    bytes for an entry with none)."""
    var end = -1
    for i in range(len(area) - 1):
        if area[i] == 0 and area[i + 1] == 0:
            end = i
            break
    if end < 0:
        raise SmbiosError.unterminated()
    var out = List[String]()
    if end == 0:
        return out^
    var start = 0
    for i in range(end + 1):
        if area[i] == 0:
            out.append(utf8_lossy(area[start:i]))
            start = i + 1
    return out^


def _hex4(value: UInt16) -> String:
    """`value` as four upper-case hexadecimal digits."""
    var digits = "0123456789ABCDEF".as_bytes()
    var out = List[UInt8]()
    for k in range(4):
        out.append(digits[Int((value >> UInt16((3 - k) * 4)) & 0xF)])
    return String(unsafe_from_utf8=Span(out))


def parse_memory_device(raw: Span[UInt8, _]) raises SmbiosError -> MemoryDevice:
    """The memory device of one raw SMBIOS type 17 entry: its slot (the device locator, or the bank locator when it gives none,
    or the entry's handle) and its size in bytes, 0 for an empty slot. Raises `SmbiosError`: the entry is not of type 17, is cut
    short, its strings are not terminated, or its size is unknown."""
    if len(raw) < 2:
        raise SmbiosError.short(len(raw))
    if raw[0] != MEMORY_DEVICE_TYPE:
        raise SmbiosError.not_memory_device(Int(raw[0]))
    var header = Int(raw[1])
    # The device locator's string index is the last field read in every version (offset 0x10); the extended size (0x1C, four
    # bytes) only when the size says so.
    if header < 0x11 or len(raw) < header:
        raise SmbiosError.short(len(raw))
    var strings = _strings(raw[header:])
    var locator = String()
    var found = False
    var slots = List[Int]()
    slots.append(0x10)
    if header > 0x11:
        slots.append(0x11)
    for k in range(len(slots)):
        var index = Int(raw[slots[k]])
        if not found and index >= 1 and index - 1 < len(strings):
            var text = trim(strings[index - 1])
            if text.byte_length() > 0:
                locator = text^
                found = True
    if not found:
        locator = "handle 0x" + _hex4(_u16_at(raw, 2))
    locator = cut(locator, MAX_LOCATOR)
    var size = _u16_at(raw, 0x0C)
    var size_bytes = UInt64(0)
    if size == 0:
        size_bytes = 0
    elif size == 0xFFFF:
        raise SmbiosError.unknown_size(locator)
    elif size == 0x7FFF:
        if header < 0x20 or len(raw) < 0x20:
            raise SmbiosError.short(len(raw))
        var mib = UInt64(_u16_at(raw, 0x1C)) | (UInt64(_u16_at(raw, 0x1E)) << 16)
        size_bytes = (mib & 0x7FFF_FFFF) << 20
    elif (size & 0x8000) != 0:
        size_bytes = UInt64(size & 0x7FFF) << 10
    else:
        size_bytes = UInt64(size) << 20
    return MemoryDevice(locator^, size_bytes)


def _state(status: Int, reason: String) -> SourceState:
    return SourceState(String(SMBIOS_SOURCE), SourceStatus(status), cut(reason, MAX_SOURCE_REASON))


def _names(dir: String) -> List[String]:
    """The names of the entries of `dir`, in order; none when it cannot be read."""
    try:
        return list_names(dir)
    except:
        return List[String]()


def _line(path: String) -> Optional[String]:
    """The file at `path`, trimmed; none when it cannot be read."""
    try:
        return Optional[String](trim(read_text(path)))
    except:
        return None


struct _Instance(Copyable, Movable):
    """One `17-<instance>` entry of the SMBIOS table."""

    var number: UInt64
    var name: String

    def __init__(out self, number: UInt64, name: String):
        self.number = number
        self.name = name.copy()


struct _Table(Movable):
    """The memory devices read, and the source state of reading them."""

    var devices: List[MemoryDevice]
    var state: SourceState

    def __init__(out self, var devices: List[MemoryDevice], var state: SourceState):
        self.devices = devices^
        self.state = state^


def _memory_devices(root: String) -> _Table:
    """The memory devices of the SMBIOS table under `root`, and the source state of reading them."""
    var dir = join(root, SMBIOS_ENTRIES)
    var entries: List[String]
    try:
        entries = list_names(dir)
    except:
        return _Table(
            List[MemoryDevice](),
            _state(SourceStatus.SOURCE_STATUS_UNSUPPORTED, "/" + String(SMBIOS_ENTRIES) + " is absent"),
        )
    var instances = List[_Instance]()
    for i in range(len(entries)):
        if not entries[i].startswith("17-"):
            continue
        var number = parse_unsigned(String(entries[i][byte=3:]), U32_MAX)
        if not number:
            continue
        # By instance, then by name.
        var at = len(instances)
        while at > 0 and (
            instances[at - 1].number > number.value()
            or (instances[at - 1].number == number.value() and byte_less(entries[i], instances[at - 1].name))
        ):
            at -= 1
        instances.insert(at, _Instance(number.value(), entries[i]))
    var devices = List[MemoryDevice]()
    var failure = Optional[String]()
    for i in range(len(instances)):
        var name = instances[i].name.copy()
        try:
            var raw = read_file(join(join(dir, name), "raw"))
            try:
                devices.append(parse_memory_device(Span(raw)))
            except e:
                if not failure:
                    failure = Optional[String](name + ": " + String(e))
        except e:
            if not failure:
                failure = Optional[String](name + ": " + String(e))
    if len(devices) > MAX_MEMORY_DEVICES:
        # The populated ones first, each kept in its order, so that the modules installed are all sent when the empty slots are
        # past the bound.
        var ordered = List[MemoryDevice]()
        for i in range(len(devices)):
            if devices[i].size_bytes != 0:
                ordered.append(devices[i].copy())
        var populated = len(ordered)
        for i in range(len(devices)):
            if devices[i].size_bytes == 0:
                ordered.append(devices[i].copy())
        if populated > MAX_MEMORY_DEVICES and not failure:
            failure = Optional[String](String(populated) + " memory devices, more than " + String(MAX_MEMORY_DEVICES))
        devices = List[MemoryDevice]()
        for i in range(MAX_MEMORY_DEVICES):
            devices.append(ordered[i].copy())
    if failure:
        return _Table(devices^, _state(SourceStatus.SOURCE_STATUS_UNREADABLE, failure.value()))
    return _Table(devices^, _state(SourceStatus.SOURCE_STATUS_OK, String()))


def _through_usb(root: String, at: String) -> Bool:
    """Whether the device at `at`, under the host's root `root`, its links followed, passes through a `usb` bus or port."""
    try:
        var path = real_path(at)
        var base = real_path(root)
        var prefix = base if base.endswith("/") else base + "/"
        if not path.startswith(prefix):
            return False
        var parts = split_char(String(path[byte = prefix.byte_length() :]), UInt8(ord("/")))
        for i in range(len(parts)):
            if parts[i].startswith("usb"):
                return True
    except:
        pass
    return False


def _is_disk(root: String, dir: String, name: String) -> Bool:
    """Whether the block device `name` of `dir`, under the host's root `root`, is a physical disk (the module's doc)."""
    var prefixes = not_disks()
    for i in range(len(prefixes)):
        if name.startswith(prefixes[i]):
            return False
    var at = join(dir, name)
    if not _exists(join(at, "device")):
        return False
    var removable = _line(join(at, "removable"))
    if removable and removable.value() == "1":
        return False
    return not _through_usb(root, at)


def _trim_serial(text: String) -> String:
    """`text` without the white space and zero bytes at its start and its end."""
    var current = text.copy()
    while True:
        var trimmed = trim(current)
        var bytes = trimmed.as_bytes()
        var start = 0
        var end = len(bytes)
        while start < end and bytes[start] == 0:
            start += 1
        while end > start and bytes[end - 1] == 0:
            end -= 1
        var inner = String(trimmed[byte=start:end])
        if inner.byte_length() == current.byte_length():
            return inner^
        current = inner^


def _vpd_serial(at: String) -> Optional[String]:
    """The serial after the four-byte header of the SCSI unit serial number page of the disk at `at`; none when there is no
    page or it is shorter than its header."""
    try:
        var page = read_file(join(at, "device/vpd_pg80"))
        if len(page) < 4:
            return None
        var body = len(page) - 4
        var size = (Int(page[2]) << 8) | Int(page[3])
        var take = size if size <= body else body
        return Optional[String](utf8_lossy(Span(page)[4 : 4 + take]))
    except:
        return None


def _disk_serial(at: String) -> Optional[String]:
    """The serial of the disk whose block directory is `at`: its device's `serial` (NVMe, and SCSI where the driver gives one),
    its own `serial` (virtio), or the unit serial number page of its SCSI device; none when it reports none."""
    var paths = List[String]()
    paths.append(join(at, "device/serial"))
    paths.append(join(at, "serial"))
    for i in range(len(paths)):
        try:
            var serial = _trim_serial(read_text(paths[i]))
            if serial.byte_length() > 0:
                return Optional[String](serial^)
        except:
            pass
    var vpd = _vpd_serial(at)
    if vpd:
        var serial = _trim_serial(vpd.value())
        if serial.byte_length() > 0:
            return Optional[String](serial^)
    return None


def serial_digest(serial: String) -> UInt64:
    """The first 8 bytes of the SHA-256 of `serial`, as a big-endian integer."""
    var digest = sha256(serial.as_bytes())
    var value = UInt64(0)
    for i in range(8):
        value = (value << 8) | UInt64(Span(digest)[i])
    return value


def _disks(root: String) -> List[BaselineDisk]:
    var dir = join(root, BLOCK_DIR)
    var names = _names(dir)
    var out = List[BaselineDisk]()
    for i in range(len(names)):
        if len(out) >= MAX_DISKS:
            break
        if not _is_disk(root, dir, names[i]):
            continue
        var at = join(dir, names[i])
        var size_bytes = UInt64(0)
        var sectors = _line(join(at, "size"))
        if sectors:
            var count = parse_unsigned(sectors.value(), U64_MAX)
            if count:
                size_bytes = U64_MAX if count.value() > U64_MAX // 512 else count.value() * 512
        var digest = UInt64(0)
        var serial = _disk_serial(at)
        if serial:
            digest = serial_digest(serial.value())
        out.append(BaselineDisk(cut(names[i], MAX_DISK_NAME), size_bytes, digest))
    return out^


def _nics(root: String) -> List[BaselineNic]:
    var dir = join(root, NET_DIR)
    var names = _names(dir)
    var out = List[BaselineNic]()
    for i in range(len(names)):
        if len(out) >= MAX_NICS:
            break
        var device = join(join(dir, names[i]), "device")
        if not _exists(device) or _exists(join(device, "physfn")):
            continue
        var at = join(dir, names[i])
        var speed = UInt32(0)
        var carrier = _line(join(at, "carrier"))
        if carrier and carrier.value() == "1":
            var text = _line(join(at, "speed"))
            if text:
                var parsed = parse_unsigned(text.value(), U32_MAX)
                if parsed:
                    speed = UInt32(parsed.value())
        out.append(BaselineNic(cut(names[i], MAX_NIC_NAME), speed))
    return out^


def read(root: String) -> Optional[Capacity]:
    """The capacity of the host whose root is `root`, read now (the module's doc); none in a kdump boot."""
    if _kdump_boot(root):
        return None
    var found = _memory_devices(root)
    var mem_total = UInt64(0)
    try:
        mem_total = parse_mem_total(read_text(join(root, MEMINFO)))
    except:
        pass
    var smt = String()
    try:
        smt = cut(trim(read_text(join(root, SMT_CONTROL))), MAX_SMT)
    except:
        pass
    var baseline = Baseline(
        mem_total,
        found.devices.copy(),
        _cpu_count(root, CPU_PRESENT),
        _cpu_count(root, CPU_ONLINE),
        smt^,
        _disks(root),
        _nics(root),
    )
    return Optional[Capacity](Capacity(baseline^, found.state.copy()))
