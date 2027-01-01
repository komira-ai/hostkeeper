# =============================================================================
# test_mac_capacity.mojo -- a Mac's capacity read from `sysctl` and `system_profiler -json`: the fixtures give exactly the expected
# baseline, compared whole; each output that is not what the reader expects gives nothing, and the other program's output still
# gives what it can.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_capacity.rs, all 7 tests, over the fixtures of `tests/fixtures/mac_health` staged
# at `fixtures/mac_health`.
#
# Not ported: none.
#
# Where the Mojo differs from the Rust: the fixed argument lists are the functions `capacity_sysctl_argv` and `profiler_argv`,
# which give the whole argv with the program; `check_health` is H18's, and `within_bounds` of `testing_core` holds the health to the
# same bounds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import BaselineDisk, FilesystemUse, HardwareEvent, HostHealth, SourceState

from hostkeeper_daemon_health.health_bounds import MAX_DISK_NAME, MAX_DISKS
from hostkeeper_daemon_health.mac_capacity import (
    Profile,
    Sysctls,
    capacity,
    capacity_sysctl_argv,
    parse_profile,
    parse_sysctls,
    profiler_argv,
    serial_digest,
)
from hostkeeper_daemon_health.testing_core import repeat, within_bounds
from hostkeeper_daemon_health.testing_mac import argv_text, fixture_text

comptime DISK0_SIZE: UInt64 = 500_277_790_720
comptime DISK0_DIGEST: UInt64 = 7_376_501_774_866_624_561
comptime GIB: UInt64 = 1 << 30


def _disk0() -> BaselineDisk:
    return BaselineDisk("disk0", DISK0_SIZE, DISK0_DIGEST)


def _same_disks(actual: List[BaselineDisk], expected: List[BaselineDisk]) raises:
    assert_equal(len(actual), len(expected))
    for i in range(len(actual)):
        assert_equal(actual[i].name, expected[i].name)
        assert_equal(actual[i].size_bytes, expected[i].size_bytes)
        assert_equal(actual[i].serial_digest, expected[i].serial_digest)


def _fixture_profile() raises -> Profile:
    var profile = parse_profile(fixture_text("system-profiler.json"))
    assert_true(Bool(profile), "the fixture parses")
    return profile.take()


# Proves the programs and their arguments are the fixed lists the design names. Catches an argument changed or reordered, which
# would change what `sysctl` prints and how the reader reads it.
def test_the_programs_are_run_with_fixed_arguments() raises:
    assert_equal(argv_text(capacity_sysctl_argv()), "/usr/sbin/sysctl -n hw.memsize hw.physicalcpu hw.logicalcpu")
    assert_equal(argv_text(profiler_argv()), "/usr/sbin/system_profiler -json SPHardwareDataType SPNVMeDataType")


# Proves a Mac's capacity from both programs: `hw.memsize` in KiB, the physical and logical CPUs, the internal NVMe disk by its BSD
# name with its serial's digest, the removable one left out, and no memory devices, SMT or NICs; the health that carries it keeps
# its bounds. Catches a capacity in bytes for KiB, a removable disk counted, or a serial sent whole.
def test_both_programs_give_the_whole_capacity() raises:
    var sysctls = parse_sysctls(fixture_text("sysctl-capacity.txt"))
    assert_true(Bool(sysctls))
    assert_equal(sysctls.value().memsize, UInt64(34_359_738_368))
    assert_equal(sysctls.value().physical_cpus, UInt32(12))
    assert_equal(sysctls.value().logical_cpus, UInt32(12))
    var profile = _fixture_profile()
    assert_equal(profile.memory_bytes, UInt64(34_359_738_368))
    assert_equal(profile.cpus, UInt32(12))
    var one = List[BaselineDisk]()
    one.append(_disk0())
    _same_disks(profile.disks, one)
    var baseline = capacity(sysctls, Optional[Profile](profile.copy()))
    assert_true(Bool(baseline))
    assert_equal(baseline.value().mem_total_kib, UInt64(33_554_432))
    assert_equal(len(baseline.value().memory_devices), 0)
    assert_equal(baseline.value().cpus_present, UInt32(12))
    assert_equal(baseline.value().cpus_online, UInt32(12))
    assert_equal(baseline.value().smt, "")
    assert_equal(len(baseline.value().nics), 0)
    _same_disks(baseline.value().disks, one)
    var health = HostHealth(List[HardwareEvent](), baseline.copy(), "", 0, False, List[SourceState](), List[FilesystemUse]())
    within_bounds(health)


# Proves `sysctl` decides memory and CPUs when both programs give them, and `system_profiler` stands in for both when `sysctl` gave
# none; with neither, or nothing either reads, there is no capacity. Catches the profiler's memory preferred over `sysctl`'s, or a
# Mac with no readable capacity sent a baseline of zeros.
def test_sysctl_decides_and_system_profiler_stands_in() raises:
    var sysctls = Sysctls(17_179_869_184, 8, 10)
    var profile = _fixture_profile()
    var both = capacity(Optional[Sysctls](sysctls), Optional[Profile](profile.copy()))
    assert_equal(both.value().mem_total_kib, UInt64(16_777_216))
    assert_equal(both.value().cpus_present, UInt32(8))
    assert_equal(both.value().cpus_online, UInt32(10))
    var profiled = capacity(Optional[Sysctls](), Optional[Profile](profile.copy()))
    assert_equal(profiled.value().mem_total_kib, UInt64(33_554_432))
    assert_equal(profiled.value().cpus_present, UInt32(12))
    assert_equal(profiled.value().cpus_online, UInt32(12))
    var one = List[BaselineDisk]()
    one.append(_disk0())
    _same_disks(profiled.value().disks, one)
    var alone = capacity(Optional[Sysctls](sysctls), Optional[Profile]())
    assert_equal(len(alone.value().disks), 0)
    assert_equal(alone.value().mem_total_kib, UInt64(16_777_216))
    assert_false(Bool(capacity(Optional[Sysctls](), Optional[Profile]())))
    assert_false(Bool(capacity(Optional[Sysctls](), Optional[Profile](Profile()))))
    var zero = Sysctls(0, 0, 0)
    assert_false(Bool(capacity(Optional[Sysctls](zero), Optional[Profile]())))
    var disk_only = Profile()
    disk_only.disks = one.copy()
    var with_disk = capacity(Optional[Sysctls](zero), Optional[Profile](disk_only^))
    _same_disks(with_disk.value().disks, one)
    var cpus_only = capacity(Optional[Sysctls](Sysctls(0, 4, 0)), Optional[Profile]())
    assert_equal(cpus_only.value().cpus_present, UInt32(4))


def _bad_sysctls(text: String) raises:
    assert_false(Bool(parse_sysctls(text)), text)


# Proves `sysctl`'s output is read only as exactly three numbers, blank lines and spaces aside. Catches a short or long output read
# as a capacity, or a number that is not one read as zero.
def test_sysctl_output_is_three_numbers_or_nothing() raises:
    var got = parse_sysctls(" 1024 \n\n2\n3\n")
    assert_equal(got.value().memsize, UInt64(1024))
    assert_equal(got.value().physical_cpus, UInt32(2))
    assert_equal(got.value().logical_cpus, UInt32(3))
    _bad_sysctls("")
    _bad_sysctls("1024\n2\n")
    _bad_sysctls("1024\n2\n3\n4\n")
    _bad_sysctls("x\n2\n3\n")
    _bad_sysctls("1\ny\n3")
    _bad_sysctls("1\n2\nz")
    _bad_sysctls("1\n2\n-3")
    _bad_sysctls("1\n2\n4294967296")


def _empty(text: String) raises:
    var profile = parse_profile(text)
    assert_true(Bool(profile), text)
    assert_equal(profile.value().memory_bytes, UInt64(0))
    assert_equal(profile.value().cpus, UInt32(0))
    assert_equal(len(profile.value().disks), 0)


def _unparsed(text: String) raises:
    assert_false(Bool(parse_profile(text)), text)


# Proves `system_profiler`'s output is read only as JSON of its shape: not JSON (cut at the output cap), or a list where an object
# is, gives nothing; missing sections and fields give nothing of theirs; a disk with no BSD name, an empty one or no size is left
# out; a section named twice is read as its last. Catches a cut output read as a capacity, or a disk with no name or size sent.
def test_system_profiler_output_is_read_by_its_shape() raises:
    var whole = fixture_text("system-profiler.json")
    _unparsed(String(whole[byte = 0 : whole.byte_length() // 2]))
    _unparsed("[]")
    _unparsed("5")
    _unparsed('{"SPHardwareDataType":5}')
    _unparsed('{"SPNVMeDataType":[{"_items":null}]}')
    _unparsed('{"SPNVMeDataType":[{"_items":[{"bsd_name":5,"size_in_bytes":1}]}]}')
    _unparsed('{"SPNVMeDataType":[{"_items":[{"bsd_name":"disk1","size_in_bytes":-1}]}]}')
    _unparsed('{"SPNVMeDataType":[{"_items":[{"bsd_name":"disk1","size_in_bytes":1.5}]}]}')
    _unparsed('{"SPHardwareDataType":[{"physical_memory":5}]}')
    _empty('{"SPHardwareDataType":5,"SPHardwareDataType":[{}]}')
    _empty("{}")
    _empty('{"SPHardwareDataType":[{}],"SPNVMeDataType":[{}]}')
    var parsed = parse_profile(
        '{"SPNVMeDataType":[{"_items":['
        + '{"size_in_bytes":1},'
        + '{"bsd_name":"","size_in_bytes":1},'
        + '{"bsd_name":"disk1"},'
        + '{"bsd_name":"disk2","size_in_bytes":2},'
        + '{"bsd_name":"disk3","size_in_bytes":3,"device_serial":"  ","removable_media":"no"},'
        + '{"bsd_name":"disk4","size_in_bytes":4,"removable_media":"yes"}'
        + "]}]}"
    )
    assert_true(Bool(parsed))
    var expected = List[BaselineDisk]()
    expected.append(BaselineDisk("disk2", 2, 0))
    expected.append(BaselineDisk("disk3", 3, 0))
    _same_disks(parsed.value().disks, expected)


def _hardware(memory: String, processors: String) raises -> Profile:
    var profile = parse_profile(
        '{"SPHardwareDataType":[{"physical_memory":' + memory + ',"number_processors":' + processors + "}]}"
    )
    assert_true(Bool(profile), memory + " " + processors)
    return profile.take()


def _memory_and_cpus(memory: String, processors: String, bytes: UInt64, cpus: UInt32) raises:
    var profile = _hardware(memory, processors)
    assert_equal(profile.memory_bytes, bytes, memory)
    assert_equal(profile.cpus, cpus, processors)


# Proves the installed memory's words (`GB`, `GiB`, `MB`, `MiB`, `TB`, `TiB`, powers of two) and the processors' forms (`proc` with
# each kind's count, a plain count, a number) are read, and anything else gives none. Catches memory counted in powers of ten, or a
# processor count of another form read as zero or as a wrong count.
def test_memory_and_processor_words_are_read_and_others_refused() raises:
    _memory_and_cpus('"16 GB"', '"proc 10:8:2"', 16 * GIB, 10)
    _memory_and_cpus('"16 GiB"', '"8"', 16 * GIB, 8)
    _memory_and_cpus('"512 MB"', "24", 512 << 20, 24)
    _memory_and_cpus('"512 MiB"', '"proc 6"', 512 << 20, 6)
    _memory_and_cpus('"1 TB"', '"proc x:1"', GIB << 10, 0)
    _memory_and_cpus('"2 TiB"', "-1", 2 * (GIB << 10), 0)
    _memory_and_cpus('"16"', "4294967296", 0, 0)
    _memory_and_cpus('"16 KB"', "1.5", 0, 0)
    _memory_and_cpus('"16 GB extra"', "true", 0, 0)
    _memory_and_cpus('"x GB"', "null", 0, 0)
    _memory_and_cpus('"18446744073709551615 GB"', '""', 0, 0)
    _memory_and_cpus("null", "[]", 0, 0)


# Proves at most `MAX_DISKS` disks are sent, a long BSD name is cut to its bound, and a serial's digest is its SHA-256's first 8
# bytes, the same for the same serial whatever spaces around it. Catches a baseline past its bound, or a serial digested with its
# spaces.
def test_disks_are_bounded_and_serials_digested() raises:
    var items = String()
    for n in range(MAX_DISKS + 3):
        if n > 0:
            items += ","
        items += '{"bsd_name":"disk' + String(n) + repeat("x", 40) + '","size_in_bytes":' + String(n) + "}"
    var profile = parse_profile('{"SPNVMeDataType":[{"_items":[' + items + "]}]}")
    assert_true(Bool(profile))
    assert_equal(len(profile.value().disks), MAX_DISKS + 3)
    for i in range(len(profile.value().disks)):
        assert_equal(profile.value().disks[i].name.byte_length(), MAX_DISK_NAME)
    var baseline = capacity(Optional[Sysctls](), profile)
    assert_true(Bool(baseline), "disks are a capacity")
    assert_equal(len(baseline.value().disks), MAX_DISKS)
    assert_equal(baseline.value().disks[0].size_bytes, UInt64(0))
    assert_equal(serial_digest("0000000000000001"), DISK0_DIGEST)
    assert_equal(serial_digest(" 0000000000000001\n"), DISK0_DIGEST)
    assert_equal(serial_digest(""), UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
