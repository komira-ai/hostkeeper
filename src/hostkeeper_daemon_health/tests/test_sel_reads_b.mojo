# =============================================================================
# test_sel_reads_b.mojo -- how a `SelReader` reads, the second part: a daemon that may not open the device, refusals and short
# answers, an error asking the last entry, entries gone, an entry of the wrong length, and an SDR that cannot be read.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_reads_tests.rs, the second part (7 tests): a_bmc_that_does_not_answer_is_bmc_missing,
# a_daemon_that_may_not_open_the_device_raises_nothing, refusals_and_short_answers_are_unreadable_with_their_reason,
# a_failure_asking_the_last_entry_is_unreadable, entries_gone_are_read_from_the_first, an_entry_of_the_wrong_length_is_passed_over and
# an_sdr_that_cannot_be_read_names_sensors_by_number. The first part is in `test_sel_reads_a.mojo`, the third in `test_sel_reads_c.mojo`.
# Not ported: none of these.
#
# Where the Mojo differs from the Rust: the keeper's mark of the source is the rig's `mark_text`; the failing port is a `FailingBmc`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi import BmcRequest
from hostkeeper_daemon_health.sel_source import MAX_WAIT_SECS, NOT_PRESENT, SelReader
from hostkeeper_daemon_health.testing_ipmi import bytes_of
from hostkeeper_daemon_health.testing_ipmi_bmc import (
    INCIDENT_BOOT,
    INCIDENT_ERASED,
    INCIDENT_READ,
    INCIDENT_SEL_FILE,
    FailingBmc,
    FakeBmc,
    Rig,
    broken_pipe,
    incident_bmc,
    kinds_records,
    permission_denied,
    read_fixture,
    timed_out,
    with_id,
)


def _codes(events: List[HardwareEvent]) -> String:
    var out = String()
    for i in range(len(events)):
        if i > 0:
            out += ","
        out += events[i].code
    return out^


# Proves a BMC that does not answer `Get Device ID` (a timeout, or an empty answer) is not a BMC, nor a host with no device: the
# source is `unreadable`, and the second such read holds `bmc_missing` with "No BMC answers". Catches a silent BMC read as a BMC,
# or as a host with no device.
def test_a_bmc_that_does_not_answer_is_bmc_missing() raises:
    var bmc = incident_bmc()
    bmc.s[].down = Optional[IoError](timed_out())
    var rig = Rig.new("sel-silent", bmc, INCIDENT_BOOT)
    _ = rig.poll(1_795_700_000)
    assert_equal(rig.state(), "unreadable: the BMC does not answer Get Device ID")
    bmc.s[].down = Optional[IoError]()
    bmc.answer_with(0x06, 0x01, List[UInt8]())
    _ = rig.poll(1_795_700_120)
    var held = rig.held()
    assert_equal(len(held), 1)
    assert_equal(held[0].code, "bmc_missing")
    assert_equal(held[0].message, "No BMC answers; hardware events cannot be read")
    assert_equal(held[0].raw, "Get Device ID: an empty answer")


# Proves a daemon that may not open the device (not root) is not a host with no BMC: the source is `unreadable` with its reason, no
# read holds `bmc_missing`, and no mark is kept. Catches a permission error read as a host with no BMC.
def test_a_daemon_that_may_not_open_the_device_raises_nothing() raises:
    var bmc = incident_bmc()
    bmc.s[].down = Optional[IoError](permission_denied())
    var rig = Rig.new("sel-denied", bmc, INCIDENT_BOOT)
    for at in range(3):
        _ = rig.poll(1_795_700_000 + UInt64(at) * 300)
    assert_equal(rig.state(), "unreadable: the daemon may not open /dev/ipmi0")
    assert_equal(len(rig.held()), 0)
    assert_false(Bool(rig.mark_text))


# Proves a refusal or a short answer is `unreadable` with its reason (not an empty SEL), a refused `Get Device ID` is still a BMC
# that answers (no `bmc_missing`), and an entry refused in the middle keeps the records before it, the next read going on from the
# last one read. Catches a refusal or a short answer read as an empty SEL, or a failed read that keeps what it read before the
# failure from being held.
def test_refusals_and_short_answers_are_unreadable_with_their_reason() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-refusals", bmc, INCIDENT_BOOT)

    bmc.refuse_with(0x06, 0x01, 0xC1)
    _ = rig.poll(1_795_700_000)
    _ = rig.poll(1_795_700_120)
    assert_equal(rig.state(), "unreadable: the BMC refused Get Device ID (0xc1)")
    assert_equal(len(rig.held()), 0)

    bmc.s[].refuse.clear()
    bmc.refuse_with(0x0A, 0x40, 0xD5)
    _ = rig.poll(1_795_700_240)
    assert_equal(rig.state(), "unreadable: the BMC refused Get SEL Info (0xd5)")

    bmc.s[].refuse.clear()
    bmc.answer_with(0x0A, 0x40, bytes_of(0, 0x51, 4, 0))
    _ = rig.poll(1_795_700_360)
    assert_equal(rig.state(), "unreadable: a short answer to Get SEL Info")

    bmc.s[].answer.clear()
    bmc.s[].refuse_entry.append((UInt16(0x01A4), UInt8(0xC5)))
    assert_equal(rig.poll(1_795_700_480), MAX_WAIT_SECS, "the fifth failure in a row")
    assert_equal(rig.state(), "unreadable: the BMC refused Get SEL Entry 0x01a4 (0xc5)")
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A3))
    assert_equal(Int(rig.mark().entries), 0, "a read cut short is not the SEL's")
    assert_equal(len(rig.take_held()), 1, "the hour of corrected errors is over and held")

    bmc.s[].refuse_entry.clear()
    bmc.answer_with(0x0A, 0x43, bytes_of(0, 0xA5))
    _ = rig.poll(1_795_700_600)
    assert_equal(rig.state(), "unreadable: a short answer to Get SEL Entry 0x01a3")

    bmc.s[].answer.clear()
    bmc.s[].down = Optional[IoError](broken_pipe())
    _ = rig.poll(1_795_700_720)
    _ = rig.poll(1_795_700_840)
    bmc.s[].down = Optional[IoError]()
    _ = rig.poll(1_795_700_960)
    assert_equal(
        _codes(rig.take_held()),
        "bmc_missing,bmc_missing,memory_uncorrectable,system_boot",
        "a missing BMC, its return, and the entries after the last one read",
    )
    assert_equal(rig.state(), "ok")


# Proves an error of the transport while the last entry read is asked for is not a SEL to read from its first entry: the read fails
# `unreadable`, naming the entry, and holds nothing.
def test_a_failure_asking_the_last_entry_is_unreadable() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-last-fails", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    _ = rig.take_held()
    bmc.s[].added += 1
    var failing = SelReader(FailingBmc(bmc, BmcRequest.sel_entry(0x01A5)), rig.stat)
    rig.absorb(failing.read(rig.mark_text.copy(), INCIDENT_READ + 60))
    assert_equal(rig.state(), "unreadable: Get SEL Entry 0x01a5: timed out")
    assert_equal(len(rig.held()), 0)


# Proves a last entry gone is read from the first entry (its records held once more, under the same ids, which the log writes
# once), and an entry gone in the middle of a walk ends the read, to be read again at the next. Catches the walk read again from an
# entry the BMC no longer has, or a SEL whose last entry read is gone read as unchanged.
def test_entries_gone_are_read_from_the_first() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-gone", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    _ = rig.take_held()
    # The last entry deleted by another tool, and one added.
    _ = bmc.s[].sel.pop()
    bmc.s[].sel.append(with_id(kinds_records()[1], 0x01A6))
    bmc.s[].added += 1
    bmc.s[].refuse_entry.append((UInt16(0x01A3), NOT_PRESENT))
    _ = rig.poll(INCIDENT_READ + 60)
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A2))
    assert_equal(rig.mark().added, INCIDENT_ERASED + 1, "the walk ended at the entry gone, and the SEL is not taken as read")
    bmc.s[].refuse_entry.clear()
    _ = rig.poll(INCIDENT_READ + 120)
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A6))
    assert_equal(Int(rig.mark().entries), 4)
    var found = False
    for e in rig.held():
        if e.event_id == "sel:01a6@1790000000":
            found = True
    assert_true(found, "the new entry is held")


# Proves an entry that is not 16 bytes is passed over, and the entries after it are read. Catches an entry of the wrong length
# decoded from what it has, or ending the read.
def test_an_entry_of_the_wrong_length_is_passed_over() raises:
    var bmc = incident_bmc()
    bmc.s[].sel.insert(1, bytes_of(0x07, 0x00, 0x02, 0x00))
    var rig = Rig.new("sel-short-entry", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    assert_equal(len(rig.held()), 3)
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A5))


def _add(mut rig: Rig, bmc: FakeBmc, at: UInt64) raises -> List[HardwareEvent]:
    """One more entry of the incident's (a corrected error of another id), then a read at `INCIDENT_READ + at`: the records held."""
    var entry = with_id(read_fixture(INCIDENT_SEL_FILE)[2], UInt16(0x0200 + Int(at % 1000)))
    bmc.s[].sel.append(entry^)
    bmc.s[].added += 1
    _ = rig.poll(INCIDENT_READ + at)
    return rig.take_held()


# Proves an SDR that cannot be read does not fail the SEL's read, and an SDR read cut short does not replace the names of a whole one:
# the SEL is read and its sensors named by type and number; a short or refused record ends the SDR's read, which is read again at the
# next change of the SEL; an SDR whose state is unchanged is not read again.
def test_an_sdr_that_cannot_be_read_names_sensors_by_number() raises:
    var bmc = incident_bmc()
    bmc.refuse_with(0x0A, 0x20, 0xC1)
    var rig = Rig.new("sel-no-sdr", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    var held = rig.take_held()
    assert_equal(held[0].subject, "Memory #0x53")
    assert_equal(held[0].raw, "01a4 | 11/26/2026 | 03:00:12 | Memory #0x53 | Uncorrectable ECC | Asserted")
    assert_equal(rig.state(), "ok")

    # A record refused in the middle: the names read before it serve.
    bmc.s[].refuse.clear()
    bmc.s[].refuse_sdr.append((UInt16(0x0003), UInt8(0xC5)))
    assert_equal(_add(rig, bmc, 60)[0].subject, "DIMM D1")

    # Read whole, then not again while its state is unchanged.
    bmc.s[].refuse_sdr.clear()
    _ = _add(rig, bmc, 120)
    _ = bmc.asked()
    _ = _add(rig, bmc, 180)
    var asked = bmc.asked()
    for i in range(len(asked)):
        assert_false(asked[i].kind == BmcRequest.SDR, "the SDR is not read again")

    # Changed, and cut short: the whole SDR's names are kept.
    bmc.s[].sdr_added += 1
    bmc.answer_with(0x0A, 0x23, bytes_of(0))
    assert_equal(_add(rig, bmc, 240)[0].subject, "DIMM D1")

    # A short SDR state: the SDR is read again at every change of the SEL.
    bmc.s[].answer.clear()
    bmc.answer_with(0x0A, 0x20, bytes_of(0, 0x51))
    _ = _add(rig, bmc, 300)
    _ = bmc.asked()
    _ = _add(rig, bmc, 360)
    var again = False
    asked = bmc.asked()
    for i in range(len(asked)):
        if asked[i].kind == BmcRequest.SDR:
            again = True
    assert_true(again, "the SDR is read again")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
