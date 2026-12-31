# =============================================================================
# test_kernel_log_fixtures.mojo -- the kernel log fixtures, read and classified: an Intel host's `/dev/kmsg`, an AMD host's, and
# the journal of the boot before.
# =============================================================================
#
# The port of the six fixture tests of crates/hostkeeper-daemon/src/kernel_log_tests.rs (of its 39 tests):
# intel_kmsg_fixture_parses_every_record_and_undoes_escapes, intel_kmsg_fixture_classifies_into_thirteen_records,
# classify_marks_every_record_of_the_previous_boot_when_asked, amd_kmsg_fixture_classifies_decoder_lines,
# journal_fixture_parses_sorted_lines_with_the_stamp_fallback and journal_fixture_classifies_as_records_of_the_previous_boot.
# Not ported: none.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/kernel/kmsg-intel.txt`, `kmsg-amd.txt` and
# `journal-previous-boot.json`, from //crates/hostkeeper-daemon:tests/fixtures/kernel (the Rust tests include the same files).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_health.kernel_classify import classify
from hostkeeper_daemon_health.kernel_log import digest8, parse_journal, parse_kmsg
from hostkeeper_daemon_health.testing_kernel import (
    CPU,
    CRITICAL,
    DISK,
    INFO,
    MEMORY,
    PCIE,
    WARNING,
    assert_events,
    assert_kmsgs,
    events_of,
    fixture,
    fixture_bytes,
    kmsg,
    kmsg_lines,
    previous,
    rec,
)


# Proves the Intel fixture parses to 33 records in order, its continuation lines passed over and its escapes undone. Catches a
# continuation line read as a record, or a `\x09` that is left as text.
def test_intel_kmsg_fixture_parses_every_record_and_undoes_escapes() raises:
    var text = fixture("kmsg-intel.txt")
    var records = parse_kmsg(text.as_bytes())
    assert_equal(len(records), 33)
    for i in range(33):
        assert_equal(records[i].seq, UInt64(i))
    assert_equal(records[1], kmsg(1, 523_000, "BERT: Error records from previous boot:"))
    assert_equal(records[30], kmsg(30, 42_000_000, "systemd[1]: a tab\tand a backslash \\ in a line"))


# Proves the Intel fixture's 33 lines are 13 records: BERT's memory error of the boot before, machine checks, coalesced EDAC
# corrected errors, AER, an APEI PCIe error, coalesced I/O errors of one disk (not the loop device), and the panic and memory
# machine check at the end. Catches a record that is lost, folded into the wrong one, or given the wrong severity.
def test_intel_kmsg_fixture_classifies_into_thirteen_records() raises:
    var lines = kmsg_lines(fixture("kmsg-intel.txt"))
    var expected = events_of(
        previous(
            rec(
                lines[2],
                "[Hardware Error]: event severity: fatal | [Hardware Error]:   section_type: memory error | "
                "[Hardware Error]:   DIMM location: DIMM D1",
                MEMORY,
                CRITICAL,
                "DIMM D1",
                "memory_uncorrectable",
                "Uncorrectable memory error on DIMM D1 (BERT)",
            )
        ),
        rec(
            lines[7], lines[7].text, CPU, INFO, "CPU", "cpu_corrected", "Corrected machine check events logged"
        ),
        rec(
            lines[8],
            lines[8].text,
            CPU,
            INFO,
            "CPU 3",
            "cpu_corrected",
            "Corrected machine check on CPU 3, bank 7",
        ),
        rec(
            lines[11],
            lines[11].text,
            CPU,
            CRITICAL,
            "CPU 12",
            "cpu_machine_check",
            "Uncorrected machine check on CPU 12, bank 4",
        ),
        rec(
            lines[12],
            lines[13].text,
            MEMORY,
            INFO,
            "CPU_SrcID#0_MC#0_Chan#1_DIMM#0",
            "memory_corrected",
            "Corrected memory error on CPU_SrcID#0_MC#0_Chan#1_DIMM#0 (EDAC), 4 times",
        ),
        rec(
            lines[14],
            lines[14].text,
            MEMORY,
            CRITICAL,
            "CPU_SrcID#1_MC#1_Chan#2_DIMM#0",
            "memory_uncorrectable",
            "Uncorrectable memory error on CPU_SrcID#1_MC#1_Chan#2_DIMM#0 (EDAC)",
        ),
        rec(
            lines[15],
            lines[15].text,
            PCIE,
            INFO,
            "0000:3b:00.0",
            "pcie_corrected",
            "Corrected PCIe error on 0000:3b:00.0 (AER)",
        ),
        rec(
            lines[17],
            lines[17].text,
            PCIE,
            CRITICAL,
            "0000:af:00.0",
            "pcie_fatal",
            "Fatal PCIe error on 0000:af:00.0 (AER)",
        ),
        rec(
            lines[18],
            lines[18].text,
            PCIE,
            CRITICAL,
            "0000:af:00.1",
            "pcie_uncorrected",
            "Uncorrected PCIe error on 0000:af:00.1 (AER)",
        ),
        rec(
            lines[19],
            "{1}[Hardware Error]: event severity: corrected | {1}[Hardware Error]:   section_type: PCIe error | "
            "{1}[Hardware Error]:   device_id: 0000:5e:00.0",
            PCIE,
            INFO,
            "0000:5e:00.0",
            "pcie_corrected",
            "Corrected PCIe error on 0000:5e:00.0 (APEI)",
        ),
        rec(
            lines[25], lines[26].text, DISK, WARNING, "sdb", "io_error", "I/O error on disk sdb, 2 times"
        ),
        rec(
            lines[31],
            lines[31].text,
            CPU,
            CRITICAL,
            "CPU",
            "cpu_machine_check",
            "Kernel panic on a fatal machine check",
        ),
        rec(
            lines[32],
            lines[32].text,
            MEMORY,
            CRITICAL,
            "memory",
            "memory_uncorrectable",
            "Uncorrected hardware memory error (machine check)",
        ),
    )
    assert_events(classify(lines, False), expected)


# Proves every record of a read of the boot before is marked, BERT's and the others, and the ids do not change. Catches a read of
# the boot before whose records are called this boot's.
def test_classify_marks_every_record_of_the_previous_boot_when_asked() raises:
    var lines = kmsg_lines(fixture("kmsg-intel.txt"))
    var current = classify(lines, False)
    var before = classify(lines, True)
    assert_equal(len(before), 13)
    for i in range(len(before)):
        assert_true(before[i].of_previous_boot)
    var marked = 0
    for i in range(len(current)):
        if current[i].of_previous_boot:
            marked += 1
        assert_equal(current[i].event_id, before[i].event_id)
    assert_equal(marked, 1)


# Proves AMD's decoder lines are records: the corrected line folds into the machine check events line before it, the uncorrected
# line is critical, and the decoder's detail lines give nothing. Catches a decoder line that is lost or that makes a record of its
# own for every detail line.
def test_amd_kmsg_fixture_classifies_decoder_lines() raises:
    var lines = kmsg_lines(fixture("kmsg-amd.txt"))
    var expected = events_of(
        rec(
            lines[0],
            lines[1].text,
            CPU,
            INFO,
            "CPU",
            "cpu_corrected",
            "Corrected machine check events logged, 2 times",
        ),
        rec(
            lines[6],
            lines[6].text,
            CPU,
            CRITICAL,
            "CPU",
            "cpu_machine_check",
            "Uncorrected machine check error (MCE decoder)",
        ),
    )
    assert_events(classify(lines, False), expected)


# Proves the journal fixture parses to six lines in stamp order, the object with no source stamp using the journal's own stamp.
# Catches lines left in the order of `--reverse`, or an object lost for its missing source stamp.
def test_journal_fixture_parses_sorted_lines_with_the_stamp_fallback() raises:
    var bytes = fixture_bytes("journal-previous-boot.json")
    var lines = parse_journal(Span(bytes))
    assert_equal(len(lines), 6)
    assert_equal(lines[0].usec, UInt64(85_900_000_000))
    assert_equal(lines[1].usec, UInt64(86_000_000_000))
    assert_equal(lines[2].usec, UInt64(86_250_000_000))
    assert_equal(lines[0].boot_id, "0f1e2d3c4b5a69788796a5b4c3d2e1f0")
    assert_equal(lines[0].time_unix, UInt64(1_795_661_500))
    assert_equal(lines[3].text, "I/O error, dev nvme1n1, sector 2048 op 0x1:(WRITE) flags 0x0 phys_seg 1 prio class 2")


# Proves the journal of the boot before is five records, all of the previous boot: the NIC line and the null message give nothing.
# Catches a journal line that is not hardware made a record, or a record that is not marked as of the boot before.
def test_journal_fixture_classifies_as_records_of_the_previous_boot() raises:
    var bytes = fixture_bytes("journal-previous-boot.json")
    var lines = parse_journal(Span(bytes))
    var expected = events_of(
        previous(
            rec(
                lines[0],
                lines[0].text,
                PCIE,
                INFO,
                "0000:3b:00.0",
                "pcie_corrected",
                "Corrected PCIe error on 0000:3b:00.0 (AER)",
            )
        ),
        previous(
            rec(
                lines[1],
                lines[1].text,
                MEMORY,
                INFO,
                "DIMM_D1",
                "memory_corrected",
                "Corrected memory error on DIMM_D1 (EDAC)",
            )
        ),
        previous(
            rec(lines[3], lines[3].text, DISK, WARNING, "nvme1n1", "io_error", "I/O error on disk nvme1n1")
        ),
        previous(
            rec(
                lines[4],
                lines[4].text,
                CPU,
                CRITICAL,
                "CPU 0",
                "cpu_machine_check",
                "Uncorrected machine check on CPU 0, bank 13",
            )
        ),
        previous(
            rec(
                lines[5],
                lines[5].text,
                MEMORY,
                CRITICAL,
                "DIMM_D1",
                "memory_uncorrectable",
                "Uncorrectable memory error on DIMM_D1 (EDAC)",
            )
        ),
    )
    var got = classify(lines, True)
    assert_events(got, expected)
    assert_equal(got[0].event_id, "journal:0f1e2d3c4b5a6978:85900000000:" + digest8(lines[0].text))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
