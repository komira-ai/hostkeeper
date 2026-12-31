# =============================================================================
# test_capacity_smbios.mojo -- the SMBIOS memory devices of a Linux host's capacity: the decoder of a type 17 entry and the table the
# kernel exports.
# =============================================================================
#
# The port of three tests of crates/hostkeeper-daemon/tests/capacity.rs: smbios_memory_devices_decode_sizes_and_locators_and_refuse_malformed_ones,
# an_smbios_table_with_a_bad_entry_is_unreadable_and_keeps_the_rest and past_32_memory_devices_the_populated_ones_go_first. The file's
# other tests are in test_capacity.mojo, test_capacity_devices.mojo and test_capacity_keeper.mojo.
#
# Changes from the Rust: an entry's error is compared with `SmbiosError`'s own equality and its `Display` text; the entry named
# `17-\xff` (a name that is not UTF-8) is not made: a Mojo path is a `String` and komira's `list_dir` refuses a directory that holds
# such a name, so the reader reads the entries directory as absent there (the module's header), which the last test holds in its place
# with an entries directory that is not a directory.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus
from hostkeeper_steps._sys import join, mkdir_p, remove_tree

from hostkeeper_daemon_health.capacity import SMBIOS_ENTRIES, SmbiosError, parse_memory_device, read
from hostkeeper_daemon_health.testing_core import put_bytes, put_text, repeat
from hostkeeper_daemon_health.testing_core_capacity import GIB, show_devices, show_state, smbios, type17
from hostkeeper_daemon_health.testing_scratch import Scratch


def _decoded(raw: List[UInt8]) raises -> String:
    """The slot and the size of the device `raw` decodes to, as `slot=size`."""
    var device = parse_memory_device(Span(raw))
    return device.locator + "=" + String(device.size_bytes)


def _refused(raw: List[UInt8]) -> SmbiosError:
    """The error `raw` is refused with; a decoded entry is not refused."""
    try:
        _ = parse_memory_device(Span(raw))
    except e:
        return e.copy()
    return SmbiosError.unterminated()


def _prefix(raw: List[UInt8], size: Int) -> List[UInt8]:
    """The first `size` bytes of `raw`."""
    var out = List[UInt8]()
    for i in range(size):
        out.append(raw[i])
    return out^


# Proves the decoder of a type 17 entry: a size in MiB, in KiB (bit 15), through the extended size, 0 for an empty slot; the slot named
# by its device locator, else its bank locator, else its handle; and each malformed entry refused by name. Catches a 32 GiB or larger
# module (the extended size) read as 32 GiB minus 1 MiB, or a slot with no locator sent with an empty name.
def test_smbios_memory_devices_decode_sizes_and_locators_and_refuse_malformed_ones() raises:
    assert_equal(_decoded(type17(1, 0x4000, 0, "DIMM D1", "B")), "DIMM D1=" + String(16 * GIB))
    assert_equal(_decoded(type17(1, 0x8000 | 512, 0, "DIMM D1", "B")), "DIMM D1=" + String(512 * 1024))
    assert_equal(_decoded(type17(1, 0x7FFF, 0x80010000, "DIMM D1", "B")), "DIMM D1=" + String(64 * GIB))
    assert_equal(_decoded(type17(1, 0, 0, "DIMM D1", "B")), "DIMM D1=0")
    assert_equal(_decoded(type17(1, 0x4000, 0, "   ", "P0 CHANNEL A")), "P0 CHANNEL A=" + String(16 * GIB))
    var no_index = type17(0x2A, 0x4000, 0, "DIMM D1", "B")
    no_index[0x10] = 0
    no_index[0x11] = 9
    assert_equal(_decoded(no_index), "handle 0x002A=" + String(16 * GIB))
    # An SMBIOS 2.1 entry (0x11 bytes read, no bank locator byte) with no strings at all.
    var v21 = _prefix(type17(0x2B, 0x4000, 0, "", ""), 0x11)
    v21[1] = 0x11
    v21.append(0)
    v21.append(0)
    assert_equal(_decoded(v21), "handle 0x002B=" + String(16 * GIB))
    assert_equal(_decoded(type17(1, 0x4000, 0, repeat("L", 40), "B")), repeat("L", 32) + "=" + String(16 * GIB))
    var hexed = type17(0xBEEF, 0x4000, 0, "", "")
    hexed[0x10] = 0
    hexed[0x11] = 0
    assert_equal(_decoded(hexed), "handle 0xBEEF=" + String(16 * GIB))

    var not17 = type17(1, 0x4000, 0, "DIMM D1", "B")
    not17[0] = 16
    var header_long = type17(1, 0x4000, 0, "DIMM D1", "B")
    header_long[1] = 0xF0
    var too_short = v21.copy()
    too_short[1] = 0x10
    var v26 = _prefix(type17(1, 0x7FFF, 0, "DIMM D1", "B"), 0x1C)
    v26[1] = 0x1C
    for b in "DIMM D1".as_bytes():
        v26.append(b)
    v26.append(0)
    v26.append(0)
    var unterminated = _prefix(type17(1, 0x4000, 0, "DIMM D1", "B"), 0x2C)
    var unknown = type17(1, 0xFFFF, 0, "DIMM D1", "B")
    assert_true(_refused(List[UInt8]()) == SmbiosError.short(0))
    var one = List[UInt8]()
    one.append(17)
    assert_true(_refused(one) == SmbiosError.short(1))
    assert_true(_refused(not17) == SmbiosError.not_memory_device(16))
    assert_true(_refused(header_long) == SmbiosError.short(len(header_long)))
    assert_true(_refused(too_short) == SmbiosError.short(len(too_short)))
    assert_true(_refused(v26) == SmbiosError.short(len(v26)))
    assert_true(_refused(unterminated) == SmbiosError.unterminated())
    assert_true(_refused(unknown) == SmbiosError.unknown_size("DIMM D1"))
    assert_false(_refused(unknown) == SmbiosError.unknown_size("DIMM D2"))
    assert_true(_refused(unknown) != SmbiosError.unterminated())
    # An extended size an entry whose header ends before 0x20 cannot hold, though its bytes reach there.
    var v26_long = type17(1, 0x7FFF, 0, "DIMM D1", "B")
    v26_long[1] = 0x1C
    assert_true(_refused(v26_long) == SmbiosError.short(len(v26_long)))
    assert_equal(String(SmbiosError.unknown_size("DIMM D1")), "DIMM D1 reports an unknown size")
    assert_equal(String(SmbiosError.short(3)), "entry of 3 bytes is cut short")
    assert_equal(String(SmbiosError.not_memory_device(16)), "entry of type 16, not a memory device")
    assert_equal(String(SmbiosError.unterminated()), "entry's strings are not terminated")


# Proves a table with an entry that does not decode, and one whose `raw` cannot be read, is `unreadable` with the first reason while the
# devices that decoded are still sent; entries of other types and names that are not `17-<n>` are passed over; the entries go in the
# order of their instance, not of their names. Catches one bad entry hiding every module, or `17-10` sorted before `17-2`.
def test_an_smbios_table_with_a_bad_entry_is_unreadable_and_keeps_the_rest() raises:
    var dir = Scratch.new("capacity-smbios-bad")
    var root = dir.path
    var entries = String(SMBIOS_ENTRIES)
    var instances: List[Int] = [0, 2, 10]
    for i in range(len(instances)):
        var raw = type17(UInt16(instances[i]), 0x4000, 0, "DIMM " + String(instances[i]), "B")
        put_bytes(join(root, entries + "/17-" + String(instances[i]) + "/raw"), raw)
    var short = List[UInt8]()
    short.append(17)
    short.append(0x28)
    short.append(0)
    put_bytes(join(root, entries + "/17-3/raw"), short)
    mkdir_p(join(root, entries + "/17-4/raw"))
    mkdir_p(join(root, entries + "/17-x"))
    var other = List[UInt8]()
    other.append(127)
    other.append(4)
    for _ in range(4):
        other.append(0)
    put_bytes(join(root, entries + "/127-0/raw"), other)
    var found = read(root).value().copy()
    assert_equal(
        show_devices(found.baseline.memory_devices),
        "DIMM 0=" + String(16 * GIB) + ",DIMM 2=" + String(16 * GIB) + ",DIMM 10=" + String(16 * GIB),
    )
    assert_equal(
        show_state(found.smbios),
        show_state(smbios(SourceStatus.SOURCE_STATUS_UNREADABLE, "17-3: entry of 3 bytes is cut short")),
    )
    remove_tree(join(root, entries + "/17-3"))
    assert_equal(
        show_state(read(root).value().smbios),
        show_state(smbios(SourceStatus.SOURCE_STATUS_UNREADABLE, "17-4: Is a directory (os error 21)")),
    )
    _ = dir^


# Proves a board of more than 32 slots sends its populated slots first, each in its order, up to 32 and stays `ok`; with more than 32
# modules installed the source is `unreadable`, as the coordinator could not count them. Catches the populated slots of a 48-slot board
# cut off behind its empty ones, so its memory reads short.
def test_past_32_memory_devices_the_populated_ones_go_first() raises:
    var dir = Scratch.new("capacity-smbios-many")
    var root = dir.path
    var entries = String(SMBIOS_ENTRIES)
    for instance in range(48):
        var size = UInt16(0x4000) if instance % 2 == 1 else UInt16(0)
        put_bytes(
            join(root, entries + "/17-" + String(instance) + "/raw"),
            type17(UInt16(instance), size, 0, "S" + String(instance), "B"),
        )
    var found = read(root).value().copy()
    var expected = List[String]()
    for n in range(48):
        if n % 2 == 1:
            expected.append("S" + String(n) + "=" + String(16 * GIB))
    for n in range(8):
        expected.append("S" + String(n * 2) + "=0")
    assert_equal(show_devices(found.baseline.memory_devices), ",".join(expected))
    assert_equal(show_state(found.smbios), show_state(smbios(SourceStatus.SOURCE_STATUS_OK, "")))

    for instance in range(48):
        put_bytes(
            join(root, entries + "/17-" + String(instance) + "/raw"),
            type17(UInt16(instance), 0x4000, 0, "S" + String(instance), "B"),
        )
    var full = read(root).value().copy()
    assert_equal(len(full.baseline.memory_devices), 32)
    assert_equal(
        show_state(full.smbios),
        show_state(smbios(SourceStatus.SOURCE_STATUS_UNREADABLE, "48 memory devices, more than 32")),
    )
    _ = dir^


# Proves an entries directory the reader cannot list is read as absent: `unsupported`, no devices. Catches a table that cannot be
# listed failing the heartbeat, or read as a table with no module in it.
def test_an_entries_directory_that_is_not_a_directory_is_absent() raises:
    var dir = Scratch.new("capacity-smbios-file")
    put_text(join(dir.path, SMBIOS_ENTRIES), "not a directory")
    var found = read(dir.path).value().copy()
    assert_equal(len(found.baseline.memory_devices), 0)
    assert_equal(
        show_state(found.smbios),
        show_state(smbios(SourceStatus.SOURCE_STATUS_UNSUPPORTED, "/sys/firmware/dmi/entries is absent")),
    )
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
