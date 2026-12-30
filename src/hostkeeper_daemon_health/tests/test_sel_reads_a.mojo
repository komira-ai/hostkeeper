# =============================================================================
# test_sel_reads_a.mojo -- how a `SelReader` reads, over the fake BMC of `testing_ipmi_bmc`, the first half: what it asks while the
# SEL is unchanged and after it grows, a transport failure, an erase, the hours of corrected errors, a missing BMC.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_reads_tests.rs, the first part (6 tests): nothing_is_asked_past_sel_info_while_the_sel_is_unchanged,
# new_entries_are_read_after_the_last_one, transport_failures_of_sel_info_and_the_sdr_say_what_failed,
# an_erased_sel_is_read_again_from_its_first_entry, corrected_errors_are_counted_until_their_hour_is_over and
# a_host_with_no_bmc_device_is_bmc_missing_until_one_answers. The rest are in `test_sel_reads_b.mojo` and `test_sel_reads_c.mojo`.
# Not ported: none of these.
#
# Where the Mojo differs from the Rust: the rig keeps what the keeper would (`testing_ipmi_bmc`); the requests asked are compared as
# one line of their Debug texts; a transport failure is a `FailingBmc` over the fake.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi import BmcRequest
from hostkeeper_daemon_health.sel_source import POLL_SECS, SelReader
from hostkeeper_daemon_health.testing_ipmi_bmc import (
    ASSERTED,
    DEASSERTED,
    HOST,
    INCIDENT_BOOT,
    INCIDENT_ERASED,
    INCIDENT_READ,
    INFO,
    KINDS_BOOT,
    KINDS_ERASED,
    KINDS_T,
    WARNING,
    FailingBmc,
    Rig,
    asked_text,
    describe,
    incident_bmc,
    kinds_bmc,
    kinds_records,
    not_found,
    sel_record,
    timed_out,
    with_id,
    with_time,
)
from hostkeeper_daemon_health.testing_ipmi import bytes_of


def _sum_corrected(rig: Rig) -> UInt64:
    var total = UInt64(0)
    var mark = rig.mark()
    for i in range(len(mark.corrected)):
        total += mark.corrected[i].count
    return total


# Proves a SEL read again in full at every read is not: while its count, last addition and erase are those of the read before, the
# reader asks `Get Device ID` and `Get SEL Info` and nothing else, and holds nothing new. Catches the SEL read again at every read.
def test_nothing_is_asked_past_sel_info_while_the_sel_is_unchanged() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-unchanged", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    assert_equal(len(rig.take_held()), 3)
    _ = bmc.asked()
    assert_equal(rig.poll(INCIDENT_READ + 60), POLL_SECS)
    assert_equal(asked_text(bmc.asked()), "DeviceId, SelInfo")
    assert_equal(len(rig.held()), 0)


# Proves the read after an addition asks the last entry read for the id after it, reads from there, and holds only the new entry; an
# addition with no entry after the last one read asks no more and holds nothing. Catches new entries read from the first again (and
# so the records written already held again), or the SDR read again though it did not change.
def test_new_entries_are_read_after_the_last_one() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-new", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    _ = rig.take_held()
    bmc.s[].sel.append(with_id(kinds_records()[1], 0x01A6))
    bmc.s[].added += 1
    _ = bmc.asked()
    _ = rig.poll(INCIDENT_READ + 60)
    assert_equal(asked_text(bmc.asked()), "DeviceId, SelInfo, SelEntry(421), SdrInfo, SelEntry(422)")
    var held = rig.held()
    assert_equal(len(held), 1)
    assert_equal(held[0].event_id, "sel:01a6@1790000000")
    assert_equal(held[0].code, "cpu_ierr")
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A6))

    # An addition with no entry after the last one read: nothing more is asked, nothing held.
    _ = rig.take_held()
    bmc.s[].added += 1
    _ = bmc.asked()
    _ = rig.poll(INCIDENT_READ + 120)
    assert_equal(asked_text(bmc.asked()), "DeviceId, SelInfo, SelEntry(422)")
    assert_equal(len(rig.held()), 0)
    assert_equal(rig.mark().added, INCIDENT_ERASED + 3)


# Proves a transport error of `Get SEL Info` or of the SDR's reads is not an empty SEL or a failed read of the SEL: `Get SEL Info`
# timing out is `unreadable` naming it; the SDR's state timing out leaves the SEL read, its sensors named by number.
def test_transport_failures_of_sel_info_and_the_sdr_say_what_failed() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-transport", bmc, INCIDENT_BOOT)
    var info = SelReader(FailingBmc(bmc, BmcRequest.sel_info()), rig.stat)
    rig.absorb(info.read(Optional[String](), INCIDENT_READ))
    assert_equal(rig.state(), "unreadable: Get SEL Info: timed out")
    assert_equal(len(rig.held()), 0)
    var sdr = SelReader(FailingBmc(bmc, BmcRequest.sdr_info()), rig.stat)
    rig.absorb(sdr.read(Optional[String](), INCIDENT_READ))
    assert_equal(rig.state(), "ok")
    assert_equal(rig.held()[0].subject, "Memory #0x53")


# Proves after an erase the SEL is read from its first entry, each record's id names the new erase time, the conditions open before
# are forgotten, and a deassertion after it names no assertion; an erase whose time does not move but whose count falls is read from
# the first again. Catches an erased SEL whose ids start again read as nothing new, or its records given the ids of the entries
# before the erase.
def test_an_erased_sel_is_read_again_from_its_first_entry() raises:
    var bmc = kinds_bmc()
    var rig = Rig.new("sel-erased", bmc, KINDS_BOOT)
    _ = rig.poll(INCIDENT_READ)
    _ = rig.take_held()
    assert_true(len(rig.mark().open_keys) > 0)
    # The SEL erased, then one entry: the power supply's deassertion, at the id of its failure.
    var ended = with_id(kinds_records()[5], 0x0014)
    bmc.s[].sel = List[List[UInt8]]()
    bmc.s[].sel.append(ended^)
    bmc.s[].erased = KINDS_ERASED + 100
    bmc.s[].added = KINDS_ERASED + 101
    _ = rig.poll(INCIDENT_READ + 60)
    var held = rig.held()
    assert_equal(len(held), 1)
    assert_equal(held[0].event_id, "sel:0014@" + String(KINDS_ERASED + 100))
    assert_equal(held[0].about, "")
    assert_equal(len(rig.mark().open_keys), 0)

    # Erased again with the same erase time but fewer entries (a BMC whose erase time does not move): read from the first again.
    _ = rig.take_held()
    bmc.s[].sel = List[List[UInt8]]()
    bmc.s[].added += 1
    _ = bmc.asked()
    _ = rig.poll(INCIDENT_READ + 120)
    assert_equal(asked_text(bmc.asked()), "DeviceId, SelInfo")
    assert_false(Bool(rig.mark().last_id))
    assert_equal(Int(rig.mark().entries), 0)


# Proves the hour's count of corrected errors stays in the mark until the hour is over, an entry of a later hour holds the earlier
# hour's count at once, and an erase holds every count open. Catches corrected errors held one record each, a count held before its
# hour is over (and so held again, short, when the hour goes on), or an hour's count lost when the SEL is erased.
def test_corrected_errors_are_counted_until_their_hour_is_over() raises:
    var kinds = kinds_records()
    var bmc = kinds_bmc()
    bmc.s[].sel = List[List[UInt8]]()
    bmc.s[].sel.append(with_time(with_id(kinds[19], 1), KINDS_T))
    bmc.s[].sel.append(with_time(with_id(kinds[19], 2), KINDS_T + 60))
    var rig = Rig.new("sel-corrected", bmc, KINDS_BOOT)
    _ = rig.poll(KINDS_T + 120)
    assert_equal(len(rig.held()), 0)
    assert_equal(_sum_corrected(rig), UInt64(2))

    # A third in the same hour, read in a later read: still one count.
    bmc.s[].sel.append(with_time(with_id(kinds[19], 3), KINDS_T + 600))
    bmc.s[].added += 1
    _ = rig.poll(KINDS_T + 700)
    assert_equal(len(rig.held()), 0)

    # One of the next hour: the first hour's three are held, the next hour's one is open.
    bmc.s[].sel.append(with_time(with_id(kinds[19], 4), KINDS_T + 3600))
    bmc.s[].added += 1
    _ = rig.poll(KINDS_T + 3610)
    var held = rig.take_held()
    assert_equal(len(held), 1)
    assert_equal(held[0].message, "3 corrected ECC errors on DIMM D1 in the hour")
    assert_equal(held[0].event_id, "sel:0001@" + String(KINDS_ERASED))
    assert_equal(String(held[0].raw[byte=0:4]), "0003")

    # The SEL unchanged, the next hour over: its one is held, in the singular.
    _ = rig.poll(KINDS_T + 7200)
    held = rig.take_held()
    assert_equal(len(held), 1)
    assert_equal(held[0].message, "1 corrected ECC error on DIMM D1 in the hour")

    # An hour open when the SEL is erased is held at the erase.
    bmc.s[].sel.append(with_time(with_id(kinds[19], 5), KINDS_T + 7300))
    bmc.s[].added += 1
    _ = rig.poll(KINDS_T + 7400)
    assert_equal(len(rig.held()), 0)
    bmc.s[].sel = List[List[UInt8]]()
    bmc.s[].erased += 1
    _ = rig.poll(KINDS_T + 7500)
    held = rig.held()
    assert_equal(len(held), 1)
    assert_equal(held[0].event_id, "sel:0005@" + String(KINDS_ERASED))


# Proves a host with no BMC device is `unsupported` at once, the second read in a row with no device holds one `bmc_missing` record,
# later misses none, the waits grow to their bound, and the first read that a BMC answers holds its deassertion and reads the SEL.
# Catches a host with no BMC device read as one with nothing wrong, `bmc_missing` held at the first miss (a BMC slow at start) or at
# every miss, never ended, or ended without naming its assertion.
def test_a_host_with_no_bmc_device_is_bmc_missing_until_one_answers() raises:
    var bmc = incident_bmc()
    bmc.s[].down = Optional[IoError](not_found())
    var rig = Rig.new("sel-no-device", bmc, INCIDENT_BOOT)
    assert_equal(rig.poll(1_795_700_000), 120)
    assert_equal(rig.state(), "unsupported: /dev/ipmi0 is absent")
    assert_equal(len(rig.held()), 0)
    assert_equal(rig.poll(1_795_700_120), 240)
    var missing = sel_record(
        "bmc_missing@1795700120",
        1_795_700_120,
        False,
        HOST,
        "BMC",
        WARNING,
        ASSERTED,
        "bmc_missing",
        "No BMC device (/dev/ipmi0 is absent); hardware events cannot be read",
        "/dev/ipmi0: entity not found",
        "",
    )
    var taken = rig.take_held()
    assert_equal(len(taken), 1)
    assert_equal(describe(taken[0]), describe(missing))
    assert_equal(rig.poll(1_795_700_360), 300)
    assert_equal(rig.poll(1_795_700_660), 300)
    assert_equal(len(rig.held()), 0)

    bmc.s[].down = Optional[IoError]()
    assert_equal(rig.poll(1_795_700_960), POLL_SECS)
    var held = rig.held()
    assert_equal(len(held), 4, "the deassertion and the SEL's three")
    assert_equal(
        describe(held[0]),
        describe(
            sel_record(
                "bmc_missing@1795700120:end",
                1_795_700_960,
                False,
                HOST,
                "BMC",
                INFO,
                DEASSERTED,
                "bmc_missing",
                "A BMC answers again",
                "Get Device ID answered",
                "bmc_missing@1795700120",
            )
        ),
    )
    assert_equal(rig.state(), "ok")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
