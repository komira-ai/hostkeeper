# =============================================================================
# test_kernel_log_lines.mojo -- single kernel log lines classified: EDAC, AER, machine checks, APEI and BERT groups, coalescing, and
# I/O errors.
# =============================================================================
#
# The port of the sixteen single-line tests of crates/hostkeeper-daemon/src/kernel_log_tests.rs (of its 39 tests):
# edac_label_count_and_kind_edge_cases, edac_lines_that_do_not_say_a_count_and_a_kind_give_nothing,
# aer_subject_fallbacks_and_unknown_kinds, machine_check_severity_from_status_or_wording,
# machine_check_without_a_bank_has_no_bank_in_its_message, machine_check_detail_lines_and_other_panics_give_nothing,
# apei_processor_unknown_and_missing_sections, apei_and_bert_errors_without_a_severity_give_nothing,
# apei_second_severity_line_of_one_source_begins_another_record, apei_recoverable_pcie_is_uncorrected_and_fatal_pcie_is_fatal,
# apei_pcie_device_that_is_no_address_is_about_pcie, bert_memory_error_without_a_location_is_about_memory_of_the_previous_boot,
# coalescing_keeps_apart_records_of_different_boots, coalescing_keeps_apart_records_of_different_subjects,
# a_storm_of_io_errors_is_one_record_with_its_count and io_errors_of_virtual_devices_give_nothing.
#
# Added here (the Rust has no test of them): a_group_that_is_open_at_the_end_gives_its_record_in_the_order_of_its_first_line,
# a_line_that_is_not_an_apei_line_does_not_begin_a_group_of_another_source and
# a_count_that_reaches_the_most_of_a_u64_stays_there.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_health.kernel_classify import classify
from hostkeeper_daemon_health.kernel_log import KernelLine, line_id
from hostkeeper_daemon_health.testing_kernel import (
    BOARD,
    CPU,
    CRITICAL,
    DISK,
    INFO,
    MEMORY,
    PCIE,
    WARNING,
    assert_events,
    brief,
    check_none,
    check_one,
    events_of,
    lines_of,
    previous,
    read,
    rec,
    strs,
)


# Proves EDAC lines with no ` on <label>` are about `memory`, a count of 0 counts as one error (no count in the message), and the
# first of ` UE ` and ` CE ` decides the kind. Catches a missing label that gives an empty subject, or a `CE` named in a `UE` line.
def test_edac_label_count_and_kind_edge_cases() raises:
    check_one(
        strs("EDAC MC0: 1 CE memory read error (channel:1 slot:0)"),
        MEMORY,
        INFO,
        "memory",
        "memory_corrected",
        "Corrected memory error on memory (EDAC)",
    )
    check_one(
        strs("EDAC MC0: 0 CE memory read error on DIMM_A1 (channel:1)"),
        MEMORY,
        INFO,
        "DIMM_A1",
        "memory_corrected",
        "Corrected memory error on DIMM_A1 (EDAC)",
    )
    check_one(
        strs("EDAC MC0: 1 UE memory error on DIMM_B2 (note: 1 CE logged)"),
        MEMORY,
        CRITICAL,
        "DIMM_B2",
        "memory_uncorrectable",
        "Uncorrectable memory error on DIMM_B2 (EDAC)",
    )
    check_one(
        strs("EDAC MC0: 1 CE memory read error on  (x)"),
        MEMORY,
        INFO,
        "memory",
        "memory_corrected",
        "Corrected memory error on memory (EDAC)",
    )
    check_one(
        strs("EDAC MC0: 2 CE memory read error on DIMM_C3"),
        MEMORY,
        INFO,
        "DIMM_C3",
        "memory_corrected",
        "Corrected memory error on DIMM_C3 (EDAC), 2 times",
    )


# Proves an EDAC line with no count, with neither kind, or that does not begin with `EDAC ` gives nothing. Catches a record made
# of an EDAC line that says no count.
def test_edac_lines_that_do_not_say_a_count_and_a_kind_give_nothing() raises:
    check_none(strs("EDAC MC0: CE memory read error on DIMM_A1 (x)"))
    check_none(strs("EDAC MC0: 1 XX memory read error on DIMM_A1 (x)"))
    check_none(strs("xEDAC MC0: 1 CE memory read error on DIMM_A1 (x)"))
    check_none(strs("EDAC MC0: Giving out device to module sb_edac controller"))


# Proves an AER line that names no PCI address falls back to the port that logged it, and with no address at all is about `pcie`;
# unknown kinds and other AER lines give nothing. Catches an AER error with no device that is dropped.
def test_aer_subject_fallbacks_and_unknown_kinds() raises:
    check_one(
        strs("pcieport 0000:00:1c.0: AER: Corrected error received: id=00e0"),
        PCIE,
        INFO,
        "0000:00:1c.0",
        "pcie_corrected",
        "Corrected PCIe error on 0000:00:1c.0 (AER)",
    )
    check_one(
        strs("AER: Corrected error received: id=00e0"),
        PCIE,
        INFO,
        "pcie",
        "pcie_corrected",
        "Corrected PCIe error on pcie (AER)",
    )
    check_none(strs("pcieport 0000:00:1c.0: AER: Multiple error received: 0000:3b:00.0"))
    check_none(strs("pcieport 0000:00:1c.0: AER: aer_status: 0x00000001, aer_mask: 0x0"))


def _mce(rest: String) -> String:
    return "mce: [Hardware Error]: CPU 4: Machine Check" + rest


# Proves a status that does not parse is judged by the word `Exception`; a status that parses decides by its UC bit (with or
# without `0x`) over the wording. Catches a status read in decimal, or a wording that overrides the bit.
def test_machine_check_severity_from_status_or_wording() raises:
    check_one(
        strs(_mce(" Exception: 5 Bank 2: zzzz")),
        CPU,
        CRITICAL,
        "CPU 4",
        "cpu_machine_check",
        "Uncorrected machine check on CPU 4, bank 2",
    )
    check_one(
        strs(_mce(": 0 Bank 2: zzzz")),
        CPU,
        INFO,
        "CPU 4",
        "cpu_corrected",
        "Corrected machine check on CPU 4, bank 2",
    )
    check_one(
        strs(_mce(": 0 Bank 1: 0x2000000000000000")),
        CPU,
        CRITICAL,
        "CPU 4",
        "cpu_machine_check",
        "Uncorrected machine check on CPU 4, bank 1",
    )
    check_one(
        strs(_mce(" Exception: 5 Bank 1: 0000000000000001")),
        CPU,
        INFO,
        "CPU 4",
        "cpu_corrected",
        "Corrected machine check on CPU 4, bank 1",
    )


# Proves a machine check line with no `Bank` has a message with no bank, and a status with no text after the bank is judged by the
# wording. Catches a bank number made up for a line that has none.
def test_machine_check_without_a_bank_has_no_bank_in_its_message() raises:
    check_one(
        strs("mce: [Hardware Error]: CPU 5: Machine Check Exception: 4"),
        CPU,
        CRITICAL,
        "CPU 5",
        "cpu_machine_check",
        "Uncorrected machine check on CPU 5",
    )
    check_one(
        strs("mce: [Hardware Error]: CPU 6: Machine Check: 0"),
        CPU,
        INFO,
        "CPU 6",
        "cpu_corrected",
        "Corrected machine check on CPU 6",
    )
    check_one(
        strs("mce: [Hardware Error]: CPU 7 Machine Check Bank 3"),
        CPU,
        INFO,
        "CPU 7 Machine Check Bank 3",
        "cpu_corrected",
        "Corrected machine check on CPU 7 Machine Check Bank 3, bank 3",
    )


# Proves the other `mce:` lines, a CPU line that is no machine check, and a panic that names none give nothing. Catches a detail
# line of one machine check that makes a record of its own.
def test_machine_check_detail_lines_and_other_panics_give_nothing() raises:
    check_none(strs("mce: [Hardware Error]: TSC 0 ADDR 4a2b3c4000 MISC 2140040486"))
    check_none(strs("mce: [Hardware Error]: PROCESSOR 0:50654 TIME 1 SOCKET 0 APIC 6"))
    check_none(strs("mce: [Hardware Error]: CPU 5: something else entirely"))
    check_none(strs("Kernel panic - not syncing: VFS: Unable to mount root fs"))


# Proves a fatal general processor error is a critical `cpu_machine_check` of `CPU`; a recoverable error of an unknown section is a
# critical `board` record naming the section as written; a corrected one with no section has no section in its message. Catches a
# section named in the wrong case, or a missing section that leaves empty parentheses.
def test_apei_processor_unknown_and_missing_sections() raises:
    check_one(
        strs(
            "{2}[Hardware Error]: event severity: fatal",
            "{2}[Hardware Error]:   section_type: general processor error",
        ),
        CPU,
        CRITICAL,
        "CPU",
        "cpu_machine_check",
        "Uncorrected processor error on CPU (APEI)",
    )
    check_one(
        strs(
            "{3}[Hardware Error]: event severity: recoverable",
            "{3}[Hardware Error]:   section_type: Vendor Specific",
        ),
        BOARD,
        CRITICAL,
        "board",
        "hardware_error",
        "Uncorrected hardware error (Vendor Specific) (APEI)",
    )
    check_one(
        strs("{4}[Hardware Error]: event severity: corrected"),
        BOARD,
        INFO,
        "board",
        "hardware_corrected",
        "Corrected hardware error (APEI)",
    )
    check_one(
        strs(
            "{10}[Hardware Error]: event severity: corrected",
            "{10}[Hardware Error]:   section_type: general processor error",
        ),
        CPU,
        INFO,
        "CPU",
        "cpu_corrected",
        "Corrected processor error on CPU (APEI)",
    )


# Proves an APEI or BERT error with no `event severity:` line gives nothing. Catches an error with no severity that is called
# corrected.
def test_apei_and_bert_errors_without_a_severity_give_nothing() raises:
    check_none(
        strs(
            "{5}[Hardware Error]: Hardware error from APEI Generic Hardware Error Source: 5",
            "{5}[Hardware Error]:   section_type: memory error",
        )
    )
    check_none(strs("[Hardware Error]:   section_type: memory error"))


# Proves a second `event severity:` line of the same `{n}` begins another error, so two errors are two records, each with its own
# lines as raw text and its own first line's id. Catches two errors of one source that are folded into one.
def test_apei_second_severity_line_of_one_source_begins_another_record() raises:
    var texts = strs(
        "{6}[Hardware Error]: event severity: corrected",
        "{6}[Hardware Error]:   section_type: memory error",
        "{6}[Hardware Error]:   DIMM location: DIMM A1",
        "{6}[Hardware Error]: event severity: fatal",
        "{6}[Hardware Error]:   section_type: memory error",
        "{6}[Hardware Error]:   DIMM location: DIMM A2",
    )
    var lines = lines_of(texts)
    var events = classify(lines, False)
    assert_equal(
        brief(events),
        "DIMM A1 | memory_corrected | Corrected memory error on DIMM A1 (APEI)\n"
        "DIMM A2 | memory_uncorrectable | Uncorrectable memory error on DIMM A2 (APEI)\n",
    )
    assert_equal(events[0].raw, texts[0] + " | " + texts[1] + " | " + texts[2])
    assert_equal(events[1].raw, texts[3] + " | " + texts[4] + " | " + texts[5])
    assert_equal(events[0].event_id, line_id(lines[0]))
    assert_equal(events[1].event_id, line_id(lines[3]))


# Proves a recoverable PCIe error is `pcie_uncorrected` and a fatal one `pcie_fatal`. Catches a recoverable error called fatal.
def test_apei_recoverable_pcie_is_uncorrected_and_fatal_pcie_is_fatal() raises:
    check_one(
        strs(
            "{7}[Hardware Error]: event severity: recoverable",
            "{7}[Hardware Error]:   section_type: PCIe error",
            "{7}[Hardware Error]:   device_id: 0000:5e:00.0",
        ),
        PCIE,
        CRITICAL,
        "0000:5e:00.0",
        "pcie_uncorrected",
        "Uncorrected PCIe error on 0000:5e:00.0 (APEI)",
    )
    check_one(
        strs(
            "{8}[Hardware Error]: event severity: fatal",
            "{8}[Hardware Error]:   section_type: PCIe error",
            "{8}[Hardware Error]:   device_id: 0000:5e:00.1",
        ),
        PCIE,
        CRITICAL,
        "0000:5e:00.1",
        "pcie_fatal",
        "Fatal PCIe error on 0000:5e:00.1 (APEI)",
    )


# Proves a `device_id:` that is no PCI address is passed over: the subject is `pcie`, and the line is not in `raw`. Catches a
# device name that is not an address made the subject.
def test_apei_pcie_device_that_is_no_address_is_about_pcie() raises:
    var texts = strs(
        "{9}[Hardware Error]: event severity: corrected",
        "{9}[Hardware Error]:   section_type: PCIe error",
        "{9}[Hardware Error]:   device_id: bogus",
    )
    var events = read(texts)
    assert_equal(brief(events), "pcie | pcie_corrected | Corrected PCIe error on pcie (APEI)\n")
    assert_equal(events[0].raw, texts[0] + " | " + texts[1])


# Proves a BERT memory error with no DIMM location, severity and section in any case, is about `memory` and of the boot before.
# Catches a BERT record that is called of this boot.
def test_bert_memory_error_without_a_location_is_about_memory_of_the_previous_boot() raises:
    var texts = strs(
        "[Hardware Error]: event severity: Corrected", "[Hardware Error]:   section_type: Memory Error"
    )
    var lines = lines_of(texts)
    var expected = rec(
        lines[0],
        texts[0] + " | " + texts[1],
        MEMORY,
        INFO,
        "memory",
        "memory_corrected",
        "Corrected memory error on memory (BERT)",
    )
    assert_events(classify(lines, False), events_of(previous(expected^)))


# Proves a BERT error and an APEI error of the same DIMM are two records, since one is of the boot before. Catches two boots' errors
# folded into one.
def test_coalescing_keeps_apart_records_of_different_boots() raises:
    var events = read(
        strs(
            "[Hardware Error]: event severity: corrected",
            "[Hardware Error]:   section_type: memory error",
            "[Hardware Error]:   DIMM location: DIMM A1",
            "{1}[Hardware Error]: event severity: corrected",
            "{1}[Hardware Error]:   section_type: memory error",
            "{1}[Hardware Error]:   DIMM location: DIMM A1",
        )
    )
    assert_equal(len(events), 2)
    assert_true(events[0].of_previous_boot)
    assert_true(not events[1].of_previous_boot)
    assert_equal(events[0].message, "Corrected memory error on DIMM A1 (BERT)")
    assert_equal(events[1].message, "Corrected memory error on DIMM A1 (APEI)")


# Proves corrected errors of one DIMM fold into the first record even with another DIMM's between them; each DIMM is its own record,
# and the folded one has the last line as raw text. Catches errors of two DIMMs counted as one.
def test_coalescing_keeps_apart_records_of_different_subjects() raises:
    var texts = strs(
        "EDAC MC0: 1 CE memory read error on DIMM_A (x)",
        "EDAC MC0: 1 CE memory read error on DIMM_B (x)",
        "EDAC MC0: 1 CE memory read error on DIMM_A (y)",
    )
    var events = read(texts)
    assert_equal(
        brief(events),
        "DIMM_A | memory_corrected | Corrected memory error on DIMM_A (EDAC), 2 times\n"
        "DIMM_B | memory_corrected | Corrected memory error on DIMM_B (EDAC)\n",
    )
    assert_equal(events[0].raw, texts[2])


# Proves a storm of I/O errors of one disk is one record: the first line's id, the last line's text, and the number of errors.
# Catches a record for each error of a storm.
def test_a_storm_of_io_errors_is_one_record_with_its_count() raises:
    var texts = List[String]()
    for n in range(100):
        texts.append("I/O error, dev sda, sector " + String(n) + " op 0x0:(READ) flags 0x0")
    var lines = lines_of(texts)
    var events = classify(lines, False)
    assert_equal(brief(events), "sda | io_error | I/O error on disk sda, 100 times\n")
    assert_equal(events[0].raw, texts[99])
    assert_equal(events[0].event_id, line_id(lines[0]))


# Proves I/O errors of virtual block devices, and a line with no device, give nothing. Catches a loop device's error called a disk's.
def test_io_errors_of_virtual_devices_give_nothing() raises:
    check_none(strs("I/O error, dev loop3, sector 0"))
    check_none(strs("I/O error, dev zram0, sector 0"))
    check_none(strs("I/O error, dev dm-1, sector 0"))
    check_none(strs("I/O error, dev , sector 0"))


# Proves an APEI error still open at the end of the lines gives its record, in the order of its first line among the records of
# lines that came after it. Catches a group closed at the end that is put after the records of later lines.
def test_a_group_that_is_open_at_the_end_gives_its_record_in_the_order_of_its_first_line() raises:
    var events = read(
        strs(
            "{2}[Hardware Error]: event severity: corrected",
            "{2}[Hardware Error]:   section_type: memory error",
            "I/O error, dev sdc, sector 5",
            "{2}[Hardware Error]:   DIMM location: DIMM Z1",
        )
    )
    assert_equal(
        brief(events),
        "DIMM Z1 | memory_corrected | Corrected memory error on DIMM Z1 (APEI)\n"
        "sdc | io_error | I/O error on disk sdc\n",
    )


# Proves a `[Hardware Error]` line of another source key does not close the open error of a source, and a `mce:` line with the
# mark inside it is not an APEI line. Catches two sources that share one error.
def test_a_line_that_is_not_an_apei_line_does_not_begin_a_group_of_another_source() raises:
    var events = read(
        strs(
            "{1}[Hardware Error]: event severity: fatal",
            "{2}[Hardware Error]: event severity: corrected",
            "{1}[Hardware Error]:   section_type: memory error",
            "{2}[Hardware Error]:   section_type: memory error",
            "mce: [Hardware Error]: Machine check events logged",
        )
    )
    assert_equal(
        brief(events),
        "memory | memory_uncorrectable | Uncorrectable memory error on memory (APEI)\n"
        "memory | memory_corrected | Corrected memory error on memory (APEI)\n"
        "CPU | cpu_corrected | Corrected machine check events logged\n",
    )


# Proves a count that would pass the most of a `u64` stays at it: two EDAC lines of the most errors a line can say are one record
# of that many. Catches a count that wraps to a small number.
def test_a_count_that_reaches_the_most_of_a_u64_stays_there() raises:
    var events = read(
        strs(
            "EDAC MC0: 18446744073709551615 CE memory read error on DIMM_A (x)",
            "EDAC MC0: 5 CE memory read error on DIMM_A (y)",
        )
    )
    assert_equal(len(events), 1)
    assert_equal(events[0].message, "Corrected memory error on DIMM_A (EDAC), 18446744073709551615 times")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
