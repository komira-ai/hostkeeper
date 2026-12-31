# =============================================================================
# testing_core_capacity.mojo -- what the tests of the capacity and filesystem readers share: a tree of files, SMBIOS entries.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/tests/capacity.rs (`plant`, `file`, `type17`, `incident_dimms`, `dimm`, `smbios`,
# `disk`, `nic`) and of tests/filesystems.rs. Production modules never import this one.
#
# Deviations from the Rust: a list of messages is compared as the text `show_*` renders (the generated messages have no
# equality), and the tree's `file` is `put_text` and `put_bytes` of `testing_core`.
# =============================================================================

from hostkeeper_proto.host_health import (
    BaselineDisk,
    BaselineNic,
    FilesystemUse,
    MemoryDevice,
    SourceState,
    SourceStatus,
)
from hostkeeper_steps._sys import join, mkdir_p, symlink

from hostkeeper_daemon_health.capacity import SMBIOS_ENTRIES, SMBIOS_SOURCE
from hostkeeper_daemon_health.capacity_text import lines
from hostkeeper_daemon_health.testing_core import parent_of, put_bytes, put_text

comptime GIB: UInt64 = 1 << 30
"""A gibibyte."""


def plant(root: String, text: String) raises:
    """Builds the tree `text` describes (the fixture's format: one entry a line, `f <path> <text>` a file with `\\n` a newline,
    `l <path> <target>` a link, `d <path>` a directory, every path under `root`) under `root`."""
    var rows = lines(text)
    for i in range(len(rows)):
        var row = rows[i].copy()
        if row.byte_length() == 0 or row.startswith("#"):
            continue
        var first = row.find(" ").or_else(-1)
        var second = row.find(" ", first + 1).or_else(-1)
        var kind = String(row[byte=:first])
        var path = String(row[byte = first + 1 :]) if second < 0 else String(row[byte = first + 1 : second])
        var rest = String() if second < 0 else String(row[byte = second + 1 :])
        var at = join(root, path)
        if kind == "f":
            put_text(at, rest.replace("\\n", "\n"))
        elif kind == "l":
            mkdir_p(parent_of(at))
            symlink(rest, at)
        elif kind == "d":
            mkdir_p(at)
        else:
            raise Error("unknown entry " + kind + " in the tree")


def put_u16(mut raw: List[UInt8], at: Int, value: UInt16):
    """Writes `value` little-endian at `at`."""
    raw[at] = UInt8(value & 0xFF)
    raw[at + 1] = UInt8(value >> 8)


def type17(handle: UInt16, size: UInt16, extended: UInt32, locator: String, bank: String) -> List[UInt8]:
    """One SMBIOS 2.8 memory device (type 17, 0x28 bytes) with the size word `size`, the extended size `extended` (MiB), the
    device locator `locator` and the bank locator `bank`, its strings as a firmware writes them."""
    var raw = List[UInt8](length=0x28, fill=UInt8(0))
    raw[0] = 17
    raw[1] = 0x28
    put_u16(raw, 2, handle)
    put_u16(raw, 0x04, 0x1000)
    put_u16(raw, 0x06, 0xFFFE)
    put_u16(raw, 0x08, 72)
    put_u16(raw, 0x0A, 64)
    put_u16(raw, 0x0C, size)
    raw[0x0E] = 0x09
    raw[0x10] = 1
    raw[0x11] = 2
    raw[0x12] = 0x1A
    raw[0x17] = 3
    raw[0x18] = 4
    put_u16(raw, 0x1C, UInt16(extended & 0xFFFF))
    put_u16(raw, 0x1E, UInt16(extended >> 16))
    var strings = List[String]()
    strings.append(locator)
    strings.append(bank)
    strings.append("Vendor")
    strings.append("00000000")
    for i in range(len(strings)):
        for b in strings[i].as_bytes():
            raw.append(b)
        raw.append(0)
    raw.append(0)
    return raw^


def incident_dimms(root: String, empty: List[String]) raises:
    """The incident host's sixteen slots, `DIMM A1` to `DIMM D4`, each of 16 GiB but those `empty` names, whose slot reads empty as
    its firmware lists a module it mapped out; an entry of another type sits beside them."""
    var instance = 0
    var banks = String("ABCD")
    for bank in banks.as_bytes():
        for slot in range(1, 5):
            var locator = "DIMM " + chr(Int(bank)) + String(slot)
            var size = UInt16(0x4000)
            for k in range(len(empty)):
                if empty[k] == locator:
                    size = 0
            var raw = type17(UInt16(0x1100 + instance), size, 0, locator, "P0_Node0_Channel" + chr(Int(bank)))
            put_bytes(join(root, String(SMBIOS_ENTRIES) + "/17-" + String(instance) + "/raw"), raw)
            instance += 1
    var other = List[UInt8](length=6, fill=UInt8(0))
    other[0] = 16
    other[1] = 4
    put_bytes(join(root, String(SMBIOS_ENTRIES) + "/16-0/raw"), other)


def dimm(locator: String, size_bytes: UInt64) -> MemoryDevice:
    """The memory device of the slot `locator`."""
    return MemoryDevice(locator.copy(), size_bytes)


def smbios(status: Int, reason: String) -> SourceState:
    """The state of the `smbios` source."""
    return SourceState(String(SMBIOS_SOURCE), SourceStatus(status), reason.copy())


def show_state(state: SourceState) -> String:
    """A source state as text: `source/status/reason`."""
    return state.source + "/" + String(state.status.value) + "/" + state.reason


def show_devices(devices: List[MemoryDevice]) -> String:
    """Memory devices as text: `locator=size` joined by commas."""
    var out = String()
    for i in range(len(devices)):
        if i > 0:
            out += ","
        out += devices[i].locator + "=" + String(devices[i].size_bytes)
    return out^


def show_disks(disks: List[BaselineDisk]) -> String:
    """Disks as text: `name=size/digest` joined by commas."""
    var out = String()
    for i in range(len(disks)):
        if i > 0:
            out += ","
        out += disks[i].name + "=" + String(disks[i].size_bytes) + "/" + String(disks[i].serial_digest)
    return out^


def show_nics(nics: List[BaselineNic]) -> String:
    """Interfaces as text: `name=speed` joined by commas."""
    var out = String()
    for i in range(len(nics)):
        if i > 0:
            out += ","
        out += nics[i].name + "=" + String(nics[i].speed_mbps)
    return out^


def show_filesystems(filesystems: List[FilesystemUse]) -> String:
    """Filesystems as text: `mount=size/available` joined by commas."""
    var out = String()
    for i in range(len(filesystems)):
        if i > 0:
            out += ","
        out += filesystems[i].mount + "=" + String(filesystems[i].size_bytes) + "/" + String(filesystems[i].available_bytes)
    return out^
