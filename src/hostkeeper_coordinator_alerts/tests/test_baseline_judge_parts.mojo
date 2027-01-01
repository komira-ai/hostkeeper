# =============================================================================
# test_baseline_judge_parts.mojo -- the judge of a host's CPUs, disks, interfaces and boot (baseline_judge.mojo): the findings, the
# assertions and their ends, the marks, and the boot's `unexpected_reboot`.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/baseline_judge_tests.rs that judge the rest of a capacity: `fewer_cpus_than_the_marks_is_a_cpu_record`,
# `a_disk_gone_or_smaller_is_a_disk_record_matched_by_serial_digest_else_name`, `a_nic_that_lost_its_carrier_is_a_pcie_record`,
# `an_open_assertion_is_not_asserted_again_and_a_short_boot_does_not_lower_the_marks`,
# `a_restored_capacity_ends_its_assertion_with_a_deassertion_about_it`, `a_maintenance_turn_defers_the_judging`,
# `the_marks_hold_the_most_of_each_part`, `a_report_with_no_capacity_keeps_the_capacity_as_it_was`,
# `a_boot_after_no_clean_shutdown_is_one_unexpected_reboot_record` and
# `no_unexpected_reboot_for_a_clean_shutdown_a_first_boot_a_mac_or_a_maintenance_turn`. The judge reads no clock: each test names the
# time it judges at. The memory tests of the file are in test_baseline_judge.mojo.
#
# New: `a_text_the_log_keeps_is_cut_at_its_bound` (a finding whose subject passes the bound of a record's subject is cut at a character
# boundary in the record, and the open assertion keeps the whole name), `a_report_of_slots_with_no_module_adds_no_mark`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Open
from hostkeeper_coordinator_alerts.baseline_judge import Judged, ended_record, judge
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.testing_baseline import AFTER, BEFORE, NOW, capacity
from hostkeeper_coordinator_alerts.testing_health import repeat
from hostkeeper_coordinator_alerts.testing_judge import (
    HOST_KIB,
    asserted,
    boot,
    confirmed,
    disk,
    messages,
    nic,
    records,
    rebooted,
    report,
    slot,
)


def _disks(*disks: Disk) raises -> List[Disk]:
    var out = List[Disk]()
    for one in disks:
        out.append(one.copy())
    return out^


def _nics(*nics: Nic) raises -> List[Nic]:
    var out = List[Nic]()
    for one in nics:
        out.append(one.copy())
    return out^


def _with_disks(var disks: List[Disk]) raises -> Capacity:
    var out = capacity(HOST_KIB)
    out.disks = disks^
    return out^


def _with_nics(var nics: List[Nic]) raises -> Capacity:
    var out = capacity(HOST_KIB)
    out.nics = nics^
    return out^


# Proves: fewer CPUs present than the marks hold is a `cpu` record (`CPUs: 63 present, was 64`, raw `cpus_present 63, high 64`), and
# more CPUs is none.
# Catches: CPUs compared the wrong way, and a finding of the wrong component or subject.
def test_fewer_cpus_than_the_marks_is_a_cpu_record() raises:
    var prev = confirmed(capacity(HOST_KIB))
    var fewer = capacity(HOST_KIB)
    fewer.cpus_present = 63
    var written = records(prev, report(fewer))
    assert_equal(len(written), 1)
    assert_equal(written[0], asserted("cpu", "CPUs", "CPUs: 63 present, was 64", "cpus_present 63, high 64"))
    var more = capacity(HOST_KIB)
    more.cpus_present = 65
    assert_equal(len(records(prev, report(more))), 0)


# Proves: a disk the marks hold and the report lacks is a `disk` record and so is one it holds smaller; a disk is the same disk by the
# digest of its serial when the marks' disk has one (a renamed disk is the same) and by its name when it has none; a disk of the report
# the marks do not hold is not a loss.
# Catches: a renamed disk reported as lost, a disk with no serial matched by a digest of 0, and a smaller disk not noticed.
def test_a_disk_gone_or_smaller_is_a_disk_record_matched_by_serial_digest_else_name() raises:
    var prev = confirmed(_with_disks(_disks(disk("nvme0n1", 1_000, 7), disk("sda", 2_000, 0))))
    var healthy = _with_disks(_disks(disk("nvme3n1", 1_000, 7), disk("sda", 2_000, 0)))
    assert_equal(len(records(prev, report(healthy))), 0)

    var lost = _with_disks(_disks(disk("nvme3n1", 1_000, 9), disk("sdb", 2_000, 0)))
    var written = records(prev, report(lost))
    assert_equal(len(written), 2)
    assert_equal(
        written[0],
        asserted(
            "disk", "nvme0n1", "Disk nvme0n1 missing, was 1000 bytes", "Disk nvme0n1 missing, was 1000 bytes"
        ),
    )
    assert_equal(
        written[1], asserted("disk", "sda", "Disk sda missing, was 2000 bytes", "Disk sda missing, was 2000 bytes")
    )

    var smaller = _with_disks(_disks(disk("nvme0n1", 900, 7), disk("sda", 2_000, 0)))
    assert_equal(messages(records(prev, report(smaller))), ["Disk nvme0n1 smaller: 900 bytes, was 1000 bytes"])


# Proves: an interface the marks hold with a carrier is a `pcie` record when the report lacks it or holds it with no carrier, and none
# when it holds it at a lower speed.
# Catches: a slower link taken for a lost one, and an interface with a speed of 0 taken for present.
def test_a_nic_that_lost_its_carrier_is_a_pcie_record() raises:
    var prev = confirmed(_with_nics(_nics(nic("eno1", 10_000))))
    assert_equal(len(records(prev, report(_with_nics(_nics(nic("eno1", 10_000)))))), 0)
    assert_equal(len(records(prev, report(_with_nics(_nics(nic("eno1", 1_000)))))), 0)
    var want = asserted(
        "pcie", "eno1", "NIC eno1 lost its link, was 10000 Mb/s", "nic eno1: no carrier, was 10000 Mb/s"
    )
    var gone = records(prev, report(_with_nics(List[Nic]())))
    assert_equal(len(gone), 1)
    assert_equal(gone[0], want)
    var dark = records(prev, report(_with_nics(_nics(nic("eno1", 0)))))
    assert_equal(len(dark), 1)
    assert_equal(dark[0], want)


def records_at(prev: HostBaseline, input: Judged, now: UInt64) -> List[Record]:
    """The records `input` owes when judged at `now` against `prev`."""
    var judged = judge(prev, input, now)
    return judged.records.copy()


def _short_and_open() raises -> Tuple[HostBaseline, Record]:
    """The baseline of the incident after the judging that found the memory short, and the record it wrote."""
    var prev = confirmed(capacity(BEFORE))
    var judged = judge(prev, report(capacity(AFTER)), NOW)
    return (judged.next.copy(), judged.records[0].copy())


# Proves: an assertion that is open is not asserted again by the next report, a reboot into a short boot does not lower the marks, and
# the assertion stays open across the boots with its first id.
# Catches: the same shortage written at every report or every boot, and marks that follow the host down.
def test_an_open_assertion_is_not_asserted_again_and_a_short_boot_does_not_lower_the_marks() raises:
    var held = _short_and_open()
    ref open = held[0]
    ref first = held[1]
    assert_equal(len(open.open), 1)
    assert_equal(len(records(open, report(capacity(AFTER)))), 0)

    var rebooted_input = report(capacity(AFTER))
    rebooted_input.boot_id = "b2"
    var next = judge(open, rebooted_input, NOW + 600)
    assert_equal(len(next.records), 0)
    assert_equal(next.next.boot_id, "b2")
    var later = judge(next.next, rebooted_input, NOW + 720)
    assert_equal(len(later.records), 0)
    assert_equal(later.next.high, capacity(BEFORE))
    assert_equal(later.next.open[0].event_id, first.event_id)


# Proves: a capacity restored ends its assertion with one `deasserted` record about it (info, source `baseline`, its id made of the
# assertion's), the baseline holds none open; a host in a maintenance turn, or a report before the debounce, ends nothing.
# Catches: an alert that stays up after the host is whole, a deassertion with another id than the Rust's, and an end written during a
# maintenance turn.
def test_a_restored_capacity_ends_its_assertion_with_a_deassertion_about_it() raises:
    var held = _short_and_open()
    ref open = held[0]
    ref first = held[1]
    var restored = report(capacity(BEFORE))
    var judged = judge(open, restored, NOW)
    assert_equal(len(judged.next.open), 0)
    var want = Record()
    want.event_id = digest_id("baseline-end", [first.event_id.copy()])
    want.time_unix = NOW
    want.boot_id = "b1"
    want.component = "memory"
    want.subject = "memory"
    want.severity = "info"
    want.state = "deasserted"
    want.source = "baseline"
    want.code = "capacity_short"
    want.message = "Capacity restored: memory"
    want.about = first.event_id.copy()
    assert_equal(len(judged.records), 1)
    assert_equal(judged.records[0], want)

    var turn = report(capacity(BEFORE))
    turn.maintenance = True
    assert_equal(len(judge(open, turn, NOW).records), 0)
    assert_equal(judge(open, turn, NOW).next.open, open.open)
    assert_equal(len(records_at(open, restored, open.boot_first_unix + 119)), 0)


# Proves: a host in a maintenance turn is not judged: a shortage writes no record and opens no assertion, though the last report is kept.
# Catches: an alert raised for a host whose memory is out of its slots for a repair.
def test_a_maintenance_turn_defers_the_judging() raises:
    var prev = confirmed(capacity(BEFORE))
    var turn = report(capacity(AFTER))
    turn.maintenance = True
    var judged = judge(prev, turn, NOW)
    assert_equal(len(judged.records), 0)
    assert_equal(len(judged.next.open), 0)
    assert_equal(judged.next.last, capacity(AFTER))


# Proves: the marks hold the most of each part across reports: the most memory and CPUs, each memory slot at its largest, each disk at
# its largest (matched by serial digest, else name), each interface with a carrier at its fastest, and an interface with no carrier is not
# held.
# Catches: marks that take the last report, and a slot or disk that shrinks the mark.
def test_the_marks_hold_the_most_of_each_part() raises:
    var first = capacity(1_000)
    first.memory_devices.append(slot("DIMM D1", 16))
    first.disks = _disks(disk("nvme0n1", 100, 7), disk("sda", 50, 0))
    first.nics = _nics(nic("eno1", 1_000))
    var prev = confirmed(first)
    var second = Capacity()
    second.mem_total_kib = 900
    second.memory_devices.append(slot("DIMM D1", 8))
    second.memory_devices.append(slot("DIMM D2", 16))
    second.cpus_present = 96
    second.disks = _disks(disk("nvme4n1", 200, 7), disk("sda", 60, 0), disk("sdb", 10, 0))
    second.nics = _nics(nic("eno1", 10_000), nic("eno2", 0), nic("eno3", 100))
    var judged = judge(prev, report(second), NOW)
    var want = Capacity()
    want.mem_total_kib = 1_000
    want.memory_devices.append(slot("DIMM D1", 16))
    want.memory_devices.append(slot("DIMM D2", 16))
    want.cpus_present = 96
    want.disks = _disks(disk("nvme0n1", 200, 7), disk("sda", 60, 0), disk("sdb", 10, 0))
    want.nics = _nics(nic("eno1", 10_000), nic("eno3", 100))
    assert_equal(judged.next.high, want)


# Proves: a report of slots that hold no module (size 0) adds no slot to the marks.
# Catches: an empty slot held as a module the host then lost.
def test_a_report_of_slots_with_no_module_adds_no_mark() raises:
    var prev = confirmed(capacity(HOST_KIB))
    var said = capacity(HOST_KIB)
    said.memory_devices.append(slot("DIMM D1", 0))
    var judged = judge(prev, report(said), NOW)
    assert_equal(len(judged.next.high.memory_devices), 0)


# Proves: a report that carries no capacity keeps the capacity, the marks and the open assertions as they were, and takes only the new
# boot and the time it was first heard.
# Catches: a heartbeat with no capacity that blanks the baseline.
def test_a_report_with_no_capacity_keeps_the_capacity_as_it_was() raises:
    var held = _short_and_open()
    ref open = held[0]
    var input = Judged()
    input.boot_id = "b2"
    input.clean_previous_shutdown = True
    var judged = judge(open, input, NOW + 5)
    assert_equal(len(judged.records), 0)
    var want = open.copy()
    want.boot_id = "b2"
    want.boot_first_unix = NOW + 5
    assert_equal(judged.next, want)


# Proves: a boot after no clean shutdown is one `unexpected_reboot` record of the boot (dated by the host's boot time, or the time heard
# when it gives none; its message names the first 8 characters of the boot), written once: the same boot again writes none.
# Catches: a reboot written at every report of the boot, and a boot id cut at 8 bytes instead of 8 characters.
def test_a_boot_after_no_clean_shutdown_is_one_unexpected_reboot_record() raises:
    var prev = HostBaseline()
    prev.boot_id = "b1"
    prev.boot_first_unix = NOW - 5_000
    var judged = judge(prev, boot("b2", NOW - 60, False), NOW)
    assert_equal(len(judged.records), 1)
    assert_equal(judged.records[0], rebooted("b2", NOW - 60, "Rebooted with no clean shutdown (boot b2)"))
    assert_equal(judged.next.boot_id, "b2")
    assert_equal(judged.next.boot_first_unix, NOW)
    assert_equal(len(judge(judged.next, boot("b2", NOW - 60, False), NOW + 30).records), 0)

    var long = "0123456789abcdef"
    var written = records(prev, boot(long, 0, False))
    assert_equal(len(written), 1)
    assert_equal(written[0], rebooted(long, NOW, "Rebooted with no clean shutdown (boot 01234567)"))
    var wide = records(prev, boot("éééééééééé", NOW, False))
    assert_equal(wide[0].message, "Rebooted with no clean shutdown (boot éééééééé)")


# Proves: no `unexpected_reboot` is written for a clean shutdown, for the first boot the coordinator sees, for a Mac, or for a host in a
# maintenance turn; and a report that names no boot leaves the baseline's boot as it is.
# Catches: a reboot written for a host that was shut down by an operator, a Mac's written twice, and one written for the first heartbeat
# of a coordinator that has not seen the host.
def test_no_unexpected_reboot_for_a_clean_shutdown_a_first_boot_a_mac_or_a_maintenance_turn() raises:
    var prev = HostBaseline()
    prev.boot_id = "b1"
    assert_equal(len(records(prev, boot("b2", NOW, True))), 0)
    assert_equal(len(records(HostBaseline(), boot("b2", NOW, False))), 0)
    var mac = boot("b2", NOW, False)
    mac.mac = True
    assert_equal(len(records(prev, mac)), 0)
    var turn = boot("b2", NOW, False)
    turn.maintenance = True
    assert_equal(len(records(prev, turn)), 0)
    var none = judge(prev, boot("", NOW, False), NOW)
    assert_equal(len(none.records), 0)
    assert_equal(none.next, prev)


# Proves: the texts of a record a finding makes are cut at the bound of a record's subject (32 bytes, at a character boundary) while the
# open assertion keeps the finding's whole name, and the deassertion that ends it is cut the same way.
# Catches: a subject over the log's bound that the log would refuse, and an open assertion that no longer matches its finding.
def test_a_text_the_log_keeps_is_cut_at_its_bound() raises:
    var long = repeat("é", 20)
    var prev = confirmed(_with_disks(_disks(disk(long, 1_000, 0))))
    var judged = judge(prev, report(_with_disks(List[Disk]())), NOW)
    assert_equal(len(judged.records), 1)
    assert_equal(judged.records[0].subject, repeat("é", 16))
    assert_equal(judged.next.open[0].finding, long)
    var ended = ended_record(judged.next.open[0], "b1", NOW)
    assert_equal(ended.subject, repeat("é", 16))
    assert_equal(ended.message, "Capacity restored: " + long)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
