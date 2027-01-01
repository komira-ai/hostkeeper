# =============================================================================
# test_baseline_judge.mojo -- the judge of a host's memory (baseline_judge.mojo): the comparisons and their boundaries, the debounce,
# the baselines that are not judged, the SMBIOS slots, and the arithmetic under them at its edges.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/baseline_judge_tests.rs that judge memory: `the_incident_is_one_capacity_short_record_naming_16_gib`,
# `the_tolerance_is_one_percent_or_one_gib_and_exactly_it_is_no_shortage`, `a_loss_of_2_5_gib_on_a_256_gib_host_is_none_and_2_6_gib_is_a_record`,
# `a_report_is_judged_from_120_seconds_after_the_first_of_its_boot`, `the_first_report_of_a_boot_starts_the_debounce`,
# `an_unconfirmed_host_is_shown_and_not_judged`, `the_installed_memory_judges_a_host_nobody_confirmed_at_95_percent`,
# `a_mem_total_that_was_not_read_is_not_a_shortage`, `the_smbios_slots_must_number_and_sum_to_the_inventory`,
# `a_finding_with_no_slot_of_the_marks_is_named_by_an_empty_slot_or_by_memory`, `an_unread_smbios_or_an_empty_device_list_is_not_judged`,
# `a_slot_is_named_only_when_the_report_lists_slots` and `the_message_says_only_what_is_known`. The judge reads no clock: each test
# names the time it judges at. The rest of the file's tests (CPUs, disks, interfaces, assertions, the marks and the boot) are in
# test_baseline_judge_parts.mojo.
#
# Not ported: the gRPC test `the_incident_is_one_capacity_short_record_naming_16_gib` of grpc/tests/host_health.rs (the transport is
# step H11's).
#
# New: the arithmetic the Rust leaves to the compiler, at its edges: `the_saturating_sums_differences_and_products_stop_at_the_ends_of_u64`,
# `the_95_percent_of_the_installed_memory_is_compared_in_128_bits`, `a_count_of_slots_that_is_no_u32_is_not_the_inventorys`,
# `a_count_of_gib_is_told_to_a_tenth_and_never_wraps`, `a_host_whose_installed_memory_is_the_largest_number_is_judged_without_wrapping`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.baseline import Capacity, HostBaseline, Open, Slot
from hostkeeper_coordinator_alerts.baseline_judge import (
    DEBOUNCE_SECS,
    Judged,
    count_differs,
    gib,
    judge,
    saturating_add,
    saturating_mul,
    saturating_sub,
    under_installed,
)
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.testing_baseline import AFTER, BEFORE, INSTALLED, NOW, capacity
from hostkeeper_coordinator_alerts.testing_judge import (
    GIB,
    HOST_KIB,
    asserted,
    confirmed,
    messages,
    records,
    report,
    slot,
    smbios,
    two_modules,
)

comptime U64_MAX: UInt64 = 18446744073709551615


def _listed(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _slots(*slots: Slot) -> List[Slot]:
    var out = List[Slot]()
    for slot in slots:
        out.append(slot.copy())
    return out^


# Proves: the incident is judged as one `capacity_short` record naming 16 GiB short of 268320876 kB with the inventory's 16 modules of
# 16 GiB, whose id is of the boot and the finding, and the baseline it becomes holds that assertion open and the marks at the higher
# report.
# Catches: a shortage told in the wrong unit, a record with another id than the Rust's (a second record for one shortage), and marks
# that fall with the report.
def test_the_incident_is_one_capacity_short_record_naming_16_gib() raises:
    var prev = confirmed(capacity(BEFORE))
    prev.installed_memory_bytes = INSTALLED
    prev.memory_modules = 16
    var judged = judge(prev, report(capacity(AFTER)), NOW)
    assert_equal(len(judged.records), 1)
    assert_equal(
        judged.records[0],
        asserted(
            "memory",
            "memory",
            "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB (inventory: 16 x 16 GiB)",
            "MemTotal: 251543660 kB",
        ),
    )
    assert_equal(len(judged.next.open), 1)
    assert_equal(judged.next.open[0], Open("memory", "memory", judged.records[0].event_id))
    assert_equal(judged.next.high, capacity(BEFORE))
    assert_equal(judged.next.last, capacity(AFTER))


# Proves: a memory loss of exactly 1% (or exactly 1 GiB, whichever is larger) of the high-water mark is no shortage and one KiB more is.
# Catches: a tolerance compared with `<=` for `<`, or taken of the wrong mark.
def test_the_tolerance_is_one_percent_or_one_gib_and_exactly_it_is_no_shortage() raises:
    var big = confirmed(capacity(HOST_KIB))
    assert_equal(HOST_KIB // 100, 2_684_354)
    assert_equal(len(records(big, report(capacity(HOST_KIB - 2_684_354)))), 0)
    assert_equal(len(records(big, report(capacity(HOST_KIB - 2_684_355)))), 1)
    var small_kib = 50 * GIB
    var small = confirmed(capacity(small_kib))
    assert_equal(len(records(small, report(capacity(small_kib - GIB)))), 0)
    assert_equal(len(records(small, report(capacity(small_kib - GIB - 1)))), 1)


# Proves: a loss of 2.5 GiB on a 256 GiB host is none and a loss of a little over 2.6 GiB is one, told as `2.6 GiB` to a tenth.
# Catches: a shortage told to the GiB, and the tolerance read in the wrong unit.
def test_a_loss_of_2_5_gib_on_a_256_gib_host_is_none_and_2_6_gib_is_a_record() raises:
    var prev = confirmed(capacity(HOST_KIB))
    assert_equal(len(records(prev, report(capacity(HOST_KIB - 2_621_440)))), 0)
    var written = records(prev, report(capacity(HOST_KIB - 2_726_298)))
    assert_equal(messages(written), ["Memory 2.6 GiB short: MemTotal 265709158 kB, was 268435456 kB"])


# Proves: a report is judged from 120 seconds after the first report of its boot: at 119 seconds it is not, at 120 it is.
# Catches: a debounce off by one, or one measured from the host's own boot time.
def test_a_report_is_judged_from_120_seconds_after_the_first_of_its_boot() raises:
    var prev = confirmed(capacity(BEFORE))
    var short = report(capacity(AFTER))
    assert_equal(DEBOUNCE_SECS, 120)
    assert_equal(len(judge(prev, short, prev.boot_first_unix + 119).records), 0)
    assert_equal(len(judge(prev, short, prev.boot_first_unix + 120).records), 1)


# Proves: the first report of a boot starts the debounce: it is not judged, the baseline takes the boot and the time, and a report 120
# seconds later is judged.
# Catches: a new boot judged at its first report, when early-boot values have not settled.
def test_the_first_report_of_a_boot_starts_the_debounce() raises:
    var prev = HostBaseline()
    prev.installed_memory_bytes = INSTALLED
    prev.memory_modules = 16
    var first = judge(prev, report(capacity(AFTER)), NOW)
    assert_equal(len(first.records), 0)
    assert_equal(first.next.boot_id, "b1")
    assert_equal(first.next.boot_first_unix, NOW)
    assert_equal(first.next.high, capacity(AFTER))
    var later = judge(first.next, report(capacity(AFTER)), NOW + 120)
    assert_equal(len(later.records), 1)


# Proves: a host nobody confirmed and whose inventory names no memory is shown (its marks and last report move) and not judged; one
# whose inventory names its memory, or that an operator confirmed, is judged.
# Catches: a host judged against marks nobody vouched for, and one never judged though its inventory says what it should have.
def test_an_unconfirmed_host_is_shown_and_not_judged() raises:
    var prev = HostBaseline()
    prev.high = capacity(BEFORE)
    prev.last = capacity(BEFORE)
    prev.boot_id = "b1"
    prev.boot_first_unix = NOW - 1_000
    var judged = judge(prev, report(capacity(AFTER)), NOW)
    assert_equal(len(judged.records), 0)
    assert_equal(judged.next.high, capacity(BEFORE))
    assert_equal(judged.next.last, capacity(AFTER))
    assert_equal(len(judged.next.open), 0)
    var seeded = prev.copy()
    seeded.installed_memory_bytes = INSTALLED
    seeded.memory_modules = 16
    assert_equal(len(records(seeded, report(capacity(AFTER)))), 1)
    var vouched = prev.copy()
    vouched.confirmed = True
    assert_equal(len(records(vouched, report(capacity(AFTER)))), 1)


# Proves: a host nobody confirmed is judged from its installed memory at 95%: exactly 95% of 20 GiB is no shortage, one KiB less is,
# told as 1 GiB short of the inventory's 2 modules of 10 GiB.
# Catches: the 95% taken of the wrong unit or rounded up, and a shortage told against marks a host that was never confirmed does not have.
def test_the_installed_memory_judges_a_host_nobody_confirmed_at_95_percent() raises:
    var installed = UInt64(20) << 30
    var prev = HostBaseline()
    prev.installed_memory_bytes = installed
    prev.memory_modules = 2
    prev.boot_id = "b1"
    prev.boot_first_unix = NOW - 1_000
    var floor = installed * 95 // 100 // 1024
    assert_equal(floor, 19_922_944)
    assert_equal(len(records(prev, report(capacity(floor)))), 0)
    var written = records(prev, report(capacity(floor - 1)))
    assert_equal(messages(written), ["Memory 1 GiB short: MemTotal 19922943 kB (inventory: 2 x 10 GiB)"])


# Proves: a `MemTotal` of 0 (not read) is not a shortage.
# Catches: a report that could not read the memory taken for a host that lost all of it.
def test_a_mem_total_that_was_not_read_is_not_a_shortage() raises:
    var prev = confirmed(capacity(BEFORE))
    prev.installed_memory_bytes = INSTALLED
    prev.memory_modules = 16
    assert_equal(len(records(prev, report(capacity(0)))), 0)


# Proves: the populated SMBIOS slots of a report must number the inventory's modules and sum to its installed memory: a report that
# lists both slots is no shortage; a slot that is empty is named `empty` (with the SMBIOS line `no module`), one that is missing
# `missing`, and one that holds a smaller module `smaller` (`smaller module`).
# Catches: a shortage the SMBIOS shows that the memory total does not (a module lost in a host with memory to spare), and a slot named by
# the wrong state.
def test_the_smbios_slots_must_number_and_sum_to_the_inventory() raises:
    var prev = two_modules()
    assert_equal(len(records(prev, smbios(_slots(slot("DIMM D1", 16), slot("DIMM D2", 16)), List[String](), True))), 0)
    var empty = records(prev, smbios(_slots(slot("DIMM D1", 16)), _listed("DIMM D2"), True))
    assert_equal(len(empty), 1)
    assert_equal(
        empty[0],
        asserted(
            "memory",
            "DIMM D2",
            "Memory short: MemTotal 268435456 kB; DIMM D2 empty (inventory: 2 x 16 GiB)",
            "MemTotal: 268435456 kB | SMBIOS DIMM D2: no module",
        ),
    )
    var missing = records(prev, smbios(_slots(slot("DIMM D1", 16)), List[String](), True))
    assert_equal(messages(missing), ["Memory short: MemTotal 268435456 kB; DIMM D2 missing (inventory: 2 x 16 GiB)"])
    var smaller = records(prev, smbios(_slots(slot("DIMM D1", 16), slot("DIMM D2", 8)), List[String](), True))
    assert_equal(smaller[0].subject, "DIMM D2")
    assert_equal(smaller[0].raw, "MemTotal: 268435456 kB | SMBIOS DIMM D2: smaller module")
    assert_true("DIMM D2 smaller" in smaller[0].message)


# Proves: a finding whose marks hold no slot is named by the first empty slot the report lists, else by `memory`.
# Catches: a finding named after a slot nothing knows.
def test_a_finding_with_no_slot_of_the_marks_is_named_by_an_empty_slot_or_by_memory() raises:
    var no_marks = confirmed(capacity(HOST_KIB))
    no_marks.installed_memory_bytes = UInt64(32) << 30
    no_marks.memory_modules = 2
    var named = records(no_marks, smbios(_slots(slot("DIMM D1", 16)), _listed("DIMM D2"), True))
    assert_equal(named[0].subject, "DIMM D2")
    var unnamed = records(no_marks, smbios(_slots(slot("DIMM D1", 16)), List[String](), True))
    assert_equal(unnamed[0].subject, "memory")


# Proves: a report whose SMBIOS was not read, or that lists no slots, or a host whose inventory names no memory, is not judged by its slots.
# Catches: slots trusted when the table could not be read, and a host with no inventory judged by slots.
def test_an_unread_smbios_or_an_empty_device_list_is_not_judged() raises:
    var prev = two_modules()
    assert_equal(len(records(prev, smbios(_slots(slot("DIMM D1", 16)), _listed("DIMM D2"), False))), 0)
    assert_equal(len(records(prev, smbios(List[Slot](), List[String](), True))), 0)
    var no_inventory = confirmed(capacity(HOST_KIB))
    assert_equal(len(records(no_inventory, smbios(_slots(slot("DIMM D1", 16)), List[String](), True))), 0)


def _short_of_half(prev: HostBaseline, var devices: List[Slot], empty: List[String], smbios_ok: Bool) -> List[Record]:
    """The records of a report that lists `devices` and `empty` and half of the memory."""
    var input = smbios(devices^, empty, smbios_ok)
    input.capacity.value().mem_total_kib = HOST_KIB // 2
    return records(prev, input)


# Proves: a slot is named only when the report lists slots: with a list of empty slots and the SMBIOS read, the first slot of the marks
# the report lacks is named `missing`; with no list, or the SMBIOS unread, the finding is `memory` and names no slot.
# Catches: a slot named out of a report that said nothing of slots.
def test_a_slot_is_named_only_when_the_report_lists_slots() raises:
    var prev = two_modules()
    var listed = _short_of_half(prev, List[Slot](), _listed("DIMM D2"), True)
    assert_equal(listed[0].subject, "DIMM D1")
    assert_true("DIMM D1 missing" in listed[0].message)
    var none = _short_of_half(prev, List[Slot](), List[String](), True)
    var unread = _short_of_half(prev, List[Slot](), _listed("DIMM D2"), False)
    assert_equal(none[0].subject, "memory")
    assert_true("DIMM" not in none[0].message)
    assert_equal(unread[0].subject, "memory")
    assert_true("DIMM" not in unread[0].message)


# Proves: a message says only what is known: no count of modules tells the inventory's GiB whole; a `MemTotal` of 0 tells the whole of
# the marks short and `0 kB`; with marks and no inventory it names neither the inventory nor a slot.
# Catches: a division by a module count of 0, a shortage told of an unread memory total as none, and an inventory told when there is none.
def test_the_message_says_only_what_is_known() raises:
    var no_count = two_modules()
    no_count.memory_modules = 0
    var written = records(no_count, smbios(_slots(slot("DIMM D1", 32)), List[String](), True))
    assert_equal(messages(written), ["Memory short: MemTotal 268435456 kB; DIMM D2 missing (inventory: 32 GiB)"])

    var said = capacity(0)
    said.memory_devices.append(slot("DIMM D1", 16))
    var unread = report(Capacity())
    unread.capacity = Optional[Capacity](said^)
    unread.smbios_ok = True
    var told = records(two_modules(), unread)
    assert_equal(told[0].subject, "DIMM D2")
    assert_true(
        told[0].message.startswith("Memory 256 GiB short: MemTotal 0 kB, was 268435456 kB; DIMM D2 missing"),
        told[0].message,
    )

    var marks_only = confirmed(capacity(BEFORE))
    var plain = records(marks_only, report(capacity(AFTER)))
    assert_equal(messages(plain), ["Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB"])


# Proves: a sum, a difference and a product of two `u64` stop at the ends of the type: a sum past the largest is the largest, a
# difference below 0 is 0, a product past the largest is the largest, and ordinary values are as they are.
# Catches: an arithmetic that wraps, which would turn a huge report into a tiny one.
def test_the_saturating_sums_differences_and_products_stop_at_the_ends_of_u64() raises:
    assert_equal(saturating_add(1, 2), 3)
    assert_equal(saturating_add(U64_MAX, 1), U64_MAX)
    assert_equal(saturating_add(U64_MAX - 1, 1), U64_MAX)
    assert_equal(saturating_add(U64_MAX, U64_MAX), U64_MAX)
    assert_equal(saturating_sub(5, 3), 2)
    assert_equal(saturating_sub(3, 5), 0)
    assert_equal(saturating_sub(0, U64_MAX), 0)
    assert_equal(saturating_sub(U64_MAX, U64_MAX), 0)
    assert_equal(saturating_mul(6, 7), 42)
    assert_equal(saturating_mul(0, U64_MAX), 0)
    assert_equal(saturating_mul(U64_MAX, 0), 0)
    assert_equal(saturating_mul(U64_MAX, 1), U64_MAX)
    assert_equal(saturating_mul(U64_MAX, 2), U64_MAX)
    assert_equal(saturating_mul(UInt64(1) << 32, UInt64(1) << 32), U64_MAX)
    assert_equal(saturating_mul(UInt64(1) << 32, (UInt64(1) << 32) - 1), U64_MAX - (UInt64(1) << 32) + 1)


# Proves: the memory is compared with 95% of the installed bytes in 128 bits: exactly 95% is not under and one KiB less is; with the
# largest installed memory and the largest report (whose bytes do not fit 64 bits) the report is not under, and a report of 0 is.
# Catches: a product that wraps in 64 bits, which would judge a huge report short (or a tiny one whole), and a percentage rounded up.
def test_the_95_percent_of_the_installed_memory_is_compared_in_128_bits() raises:
    var installed = UInt64(20) << 30
    assert_true(not under_installed(19_922_944, installed))
    assert_true(under_installed(19_922_943, installed))
    assert_true(not under_installed(U64_MAX, U64_MAX))
    assert_true(not under_installed(U64_MAX, 1))
    assert_true(under_installed(0, U64_MAX))
    assert_true(under_installed(1, U64_MAX))
    # 95% of the largest u64 is 17_524_406_870_024_074_034 bytes, which is 17_113_678_584_007_884.x KiB: that count is the last one under it.
    assert_true(under_installed(17_113_678_584_007_884, U64_MAX))
    assert_true(not under_installed(17_113_678_584_007_885, U64_MAX))
    # A report whose bytes (`mem * 1024`) pass 64 bits against an installed memory that does not.
    assert_true(not under_installed(UInt64(1) << 55, UInt64(1) << 60))


# Proves: a count of populated slots that is no `u32` is not the inventory's count of modules, and any other is compared with it.
# Catches: a count narrowed to 32 bits that wraps to the inventory's number.
def test_a_count_of_slots_that_is_no_u32_is_not_the_inventorys() raises:
    assert_true(not count_differs(16, 16))
    assert_true(count_differs(15, 16))
    assert_true(count_differs(0, 16))
    assert_true(not count_differs(4_294_967_295, 4_294_967_295))
    assert_true(count_differs(4_294_967_296, 0))
    assert_true(count_differs(4_294_967_296 + 16, 16))


# Proves: a count of KiB is told in GiB to a tenth, rounded down, whole numbers without a decimal, and a count so large that its tenths
# pass 64 bits is told as the saturated value and not a wrapped one.
# Catches: a shortage told as a few GiB when it is the largest the type holds.
def test_a_count_of_gib_is_told_to_a_tenth_and_never_wraps() raises:
    assert_equal(gib(0), "0")
    assert_equal(gib(GIB), "1")
    assert_equal(gib(GIB - 1), "0.9")
    assert_equal(gib(GIB + GIB // 2), "1.5")
    assert_equal(gib(16 * GIB), "16")
    assert_equal(gib(2_726_297), "2.5")
    assert_equal(gib(2_726_298), "2.6")
    assert_equal(gib(U64_MAX), "1759218604441.5")
    assert_equal(gib(U64_MAX // 10 + 1), "1759218604441.5")


# Proves: a host whose inventory names the largest installed memory a `u64` holds, reporting 17_113_678_584_007_884 KiB (the last
# count under 95% of it), is judged short with a message that names the installed memory by its GiB without wrapping, and one
# reporting the next KiB is not judged.
# Catches: the 95% product wrapping in the judge itself (not only in its helper), and a message built of a wrapped count.
def test_a_host_whose_installed_memory_is_the_largest_number_is_judged_without_wrapping() raises:
    var prev = HostBaseline()
    prev.installed_memory_bytes = U64_MAX
    prev.memory_modules = 0
    prev.boot_id = "b1"
    prev.boot_first_unix = NOW - 1_000
    assert_equal(len(records(prev, report(capacity(17_113_678_584_007_885)))), 0)
    var written = records(prev, report(capacity(17_113_678_584_007_884)))
    assert_equal(len(written), 1)
    assert_equal(
        written[0].message,
        "Memory 858993459.1 GiB short: MemTotal 17113678584007884 kB (inventory: 17179869183.9 GiB)",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
