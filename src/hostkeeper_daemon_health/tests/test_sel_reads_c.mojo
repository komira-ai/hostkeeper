# =============================================================================
# test_sel_reads_c.mojo -- how a `SelReader` reads, the third part: the bounds of a read, the open conditions, the first read's
# history after a missing BMC, a boot not known, and a corrupt mark.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sel_reads_tests.rs, the third part (5 of 6 tests): reads_are_bounded,
# open_conditions_are_bounded, an_old_sel_first_read_after_a_missing_bmc_is_history, a_boot_not_known_marks_nothing_as_before_it and
# a_corrupt_mark_reads_the_sel_from_its_first_entry. The first two parts are in `test_sel_reads_a.mojo` and `test_sel_reads_b.mojo`.
# Not ported: the_reader_reads_at_each_wait_until_stopped, which runs the reader through the daemon's worker
# (`hardware_sources::run`, a scripted sleeper), which belongs to the health core group that imports this one; the reader's name and
# its wait are asserted below.
#
# Where the Mojo differs from the Rust: the corrupt mark is passed to the reader as its text (the Rust records it in the keeper).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX, HISTORY_SECS
from hostkeeper_daemon_health.ipmi import BmcRequest
from hostkeeper_daemon_health.sel_source import MAX_OPEN, MAX_SDR, MAX_WALK, POLL_SECS, Failed
from hostkeeper_daemon_health.testing_ipmi_bmc import (
    INCIDENT_BOOT,
    INCIDENT_ERASED,
    INCIDENT_READ,
    INCIDENT_SEL_FILE,
    KINDS_BOOT,
    KINDS_ERASED,
    KINDS_T,
    NAMES_SDR_FILE,
    CRITICAL,
    INFO,
    FakeBmc,
    Rig,
    incident_bmc,
    kinds_bmc,
    kinds_records,
    not_found,
    read_fixture,
    with_id,
    with_time,
)


def _hex2(n: Int) -> String:
    var alphabet = "0123456789abcdef"
    return String(alphabet[byte = (n >> 4) & 15]) + String(alphabet[byte = n & 15])


# Proves a record whose next id is its own ends the read, and a read asks for at most `MAX_SDR` records and `MAX_WALK` entries,
# the rest at the next read. Catches an SDR or a SEL whose next id loops, or that has more records than a read may ask for,
# holding the reader.
def test_reads_are_bounded() raises:
    var bmc = incident_bmc()
    var template = read_fixture(NAMES_SDR_FILE)[1].copy()
    bmc.s[].sdr = List[List[UInt8]]()
    for id in range(1, MAX_SDR + 2):
        bmc.s[].sdr.append(with_id(template, UInt16(id)))
    var entry = read_fixture(INCIDENT_SEL_FILE)[3].copy()
    bmc.s[].sel = List[List[UInt8]]()
    for id in range(1, MAX_WALK + 2):
        bmc.s[].sel.append(with_id(entry, UInt16(id)))
    var rig = Rig.new("sel-bounded", bmc, INCIDENT_BOOT)
    _ = rig.poll(INCIDENT_READ)
    var asked = bmc.asked()
    var sdrs = 0
    var entries = 0
    for i in range(len(asked)):
        if asked[i].kind == BmcRequest.SDR:
            sdrs += 1
        elif asked[i].kind == BmcRequest.SEL_ENTRY:
            entries += 1
    assert_equal(sdrs, MAX_SDR)
    assert_equal(entries, MAX_WALK)
    assert_true(rig.mark().last_id == Optional[UInt16](UInt16(MAX_WALK)))
    assert_equal(Int(rig.mark().entries), 0)
    _ = rig.poll(INCIDENT_READ + 60)
    assert_equal(Int(rig.mark().entries), MAX_WALK + 1)

    # A SEL entry and an SDR record whose next id is their own.
    var looping = FakeBmc()
    var same = with_id(read_fixture(INCIDENT_SEL_FILE)[2], 0)
    looping.s[].sel.append(same.copy())
    looping.s[].sel.append(same^)
    var record = with_id(template, 0)
    looping.s[].sdr.append(record.copy())
    looping.s[].sdr.append(record^)
    looping.s[].erased = INCIDENT_ERASED
    looping.s[].added = INCIDENT_ERASED
    var again = Rig.new("sel-looping", looping, INCIDENT_BOOT)
    _ = again.poll(INCIDENT_READ)
    assert_equal(len(looping.asked()), 5, "Device ID, SEL Info, SDR Info, one SDR, one entry")
    assert_equal(again.held()[0].subject, "DIMM D1")
    assert_equal(Int(again.mark().entries), 2)


# Proves conditions are not kept without bound in the mark: past `MAX_OPEN` the first by key is forgotten, and a condition asserted
# again while the mark is full is kept once.
def test_open_conditions_are_bounded() raises:
    var bmc = FakeBmc()
    bmc.s[].erased = KINDS_ERASED
    bmc.s[].added = KINDS_ERASED + 1
    bmc.s[].sdr_added = 1
    var failure = kinds_records()[4].copy()
    for n in range(MAX_OPEN + 1):
        var entry = with_id(failure, UInt16(n + 1))
        entry[11] = UInt8(n)
        bmc.s[].sel.append(entry^)
    bmc.s[].sel.append(with_id(bmc.s[].sel[MAX_OPEN], 0x0FFF))
    var rig = Rig.new("sel-open-bound", bmc, KINDS_BOOT)
    _ = rig.poll(INCIDENT_READ)
    var mark = rig.mark()
    assert_equal(len(mark.open_keys), MAX_OPEN)
    assert_equal(mark.open_index("20.0:00:6f:1"), -1, "the first by key is forgotten")
    var at = mark.open_index("20.0:" + _hex2(MAX_OPEN) + ":6f:1")
    assert_true(at >= 0)
    assert_equal(mark.open_ids[at], "sel:0fff@" + String(KINDS_ERASED))


# Proves the SEL's entries older than seven days, read at the first read that reaches the BMC after a host with none, are history,
# and a recent one is not. Catches the first read on a host that had no BMC at first consuming the SEL's first read, so an old SEL
# read later would raise as news.
def test_an_old_sel_first_read_after_a_missing_bmc_is_history() raises:
    var bmc = kinds_bmc()
    var later = KINDS_T + 30 * 24 * 3600
    bmc.s[].down = Optional[IoError](not_found())
    bmc.s[].sel.append(with_time(with_id(read_fixture(INCIDENT_SEL_FILE)[2], 0x0300), later + 100))
    var rig = Rig.new("sel-history", bmc, later - 60)
    _ = rig.poll(later)
    _ = rig.poll(later + 120)
    assert_equal(len(rig.take_held()), 1, "bmc_missing")
    bmc.s[].down = Optional[IoError]()
    _ = rig.poll(later + 360)
    var seen = 0
    for event in rig.held():
        if event.code == "bmc_missing" or event.time_unix == 0:
            continue
        seen += 1
        var old = event.time_unix + HISTORY_SECS < later + 360
        assert_equal(event.message.startswith(HISTORY_PREFIX), old, event.event_id)
        if old:
            assert_equal(event.severity.value, INFO, event.event_id)
        else:
            assert_equal(event.code, "memory_uncorrectable")
            assert_equal(event.severity.value, CRITICAL)
    assert_true(seen > 1)


# Proves a record of a boot whose start is not known is not marked as before it. Catches the opposite. The reader's name and wait,
# which the worker uses, are asserted here too.
def test_a_boot_not_known_marks_nothing_as_before_it() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-no-boot", bmc, 0)
    assert_equal(rig.poll(INCIDENT_READ), POLL_SECS)
    assert_equal(rig.reader.name(), "sel")
    assert_equal(rig.reader.every_secs(), POLL_SECS)
    var held = rig.held()
    assert_true(len(held) > 0)
    for e in held:
        assert_false(e.of_previous_boot)


# Proves a corrupt mark is read as no mark, and the SEL read from its first entry. Catches a corrupt mark failing the read.
def test_a_corrupt_mark_reads_the_sel_from_its_first_entry() raises:
    var bmc = incident_bmc()
    var rig = Rig.new("sel-corrupt-mark", bmc, INCIDENT_BOOT)
    rig.mark_text = Optional[String]("{not json")
    _ = rig.poll(INCIDENT_READ)
    assert_equal(len(rig.held()), 3)
    assert_true(rig.mark().last_id == Optional[UInt16](0x01A5))


# Proves a failure that stops a read writes its reason alone, and that `unreadable` is the state of a BMC that cannot be read.
# Catches a reason that is written with another text around it (a source state's reason is shown to people as it is).
def test_a_failure_writes_its_reason() raises:
    var failed = Failed.unreadable("the BMC refused Get SEL Info (0xc1)")
    assert_equal(String(failed), "the BMC refused Get SEL Info (0xc1)")
    assert_equal(failed.status.number(), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
