# =============================================================================
# test_smart_records.mojo -- the records SMART makes of the disks it reads: failing disks asserted once and deasserted, media
# errors once per growth, a disk asleep kept as it was, disks gone or replaced or renumbered, and the mark written as it is read.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/smart.rs, in part (17 of its 31 tests):
# a_passing_sata_disk_gives_no_record_and_reads_ok, a_failing_sata_disk_is_asserted_and_its_old_media_errors_kept_as_info,
# a_failing_disk_is_asserted_once_and_deasserted_when_it_passes_again, an_nvme_critical_warning_is_failing,
# an_nvme_spare_under_its_threshold_is_failing, grown_media_errors_are_one_warning_per_growth,
# a_sas_disks_grown_defects_at_its_first_read_are_info, a_disk_asleep_is_left_so_and_keeps_its_state,
# a_failing_disk_that_is_unplugged_is_deasserted_and_forgotten, a_disk_replaced_in_its_slot_ends_the_old_disks_assertion,
# a_disk_with_no_serial_is_keyed_by_its_name, disks_renumbered_between_reads_keep_their_state,
# a_disk_asleep_under_its_name_is_kept_while_its_neighbours_are_read, a_serial_missing_for_one_read_keeps_the_disks_key,
# every_disk_gone_ends_their_assertions_and_the_source_is_unsupported,
# a_disk_with_no_media_count_keeps_none_and_its_first_count_is_info and
# a_passing_disk_that_is_unplugged_is_forgotten_with_no_record. The rest are in test_smart_parse.mojo and
# test_smart_listing.mojo.
#
# Where the Mojo differs from the Rust: a record is compared through `describe` (the generated `HardwareEvent` has no equality);
# the recorded outputs are `testing_smart_fixtures`'s functions; the mark is parsed with `SmartMark.parse`, the Rust test's
# `serde_json::from_str`; the `time_unix` of a record is the last argument of `record`. New in the Mojo port:
# the_mark_is_written_as_the_rust_writes_it, which holds the mark's bytes, since a mark written by the Rust daemon is read by this
# one and the other way round.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_daemon_health.smart import CODE_FAILING, CODE_MEDIA, hex_padded, serial_digest
from hostkeeper_daemon_health.smart_mark import DiskMark, SmartMark
from hostkeeper_daemon_health.testing_smart import (
    NOW,
    NVME_KEY,
    SAS_KEY,
    SATA_KEY,
    Host,
    assert_calls,
    assert_events,
    assert_no_events,
    assert_nothing_but,
    assert_status,
    asserted,
    critical,
    deasserted,
    event_id,
    first_read,
    info,
    named,
    one,
    plain_event,
    record,
    then_read,
    two,
    warning,
)
from hostkeeper_daemon_health.testing_smart_fixtures import (
    nvme_critical_warning,
    nvme_low_spare,
    nvme_media_grown,
    nvme_pass,
    sas_grown,
    sata_failing,
    sata_pass,
    standby,
)

comptime OK = SourceStatus.SOURCE_STATUS_OK
comptime UNSUPPORTED = SourceStatus.SOURCE_STATUS_UNSUPPORTED


def _mark(text: String) raises -> SmartMark:
    return SmartMark.parse(text)


# Proves a passing disk makes no record, reads `ok`, keeps its name and count in the mark, and costs one run of smartctl. Catches
# a record made for a healthy disk, or a count that is not kept.
def test_a_passing_sata_disk_gives_no_record_and_reads_ok() raises:
    var host = Host.new("smart-sata-pass")
    host.disk("sda")
    host.says("sda", 0, sata_pass())
    var source = host.source()
    var got = first_read(source, NOW)
    assert_status(got.result, OK, "")
    assert_no_events(got.result)
    var mark = _mark(got.kept)
    var disk = mark.get(SATA_KEY)
    assert_true(Bool(disk))
    assert_equal(disk.value(), DiskMark("sda", "", Optional[UInt64](0)))
    assert_calls(host, named("sda"))
    _ = host^


# Proves a failing disk is asserted (critical) and its old media errors are kept as an `info` record, both with the facts the
# disk was judged on. Catches an old count raising an alert, or a failing disk with no record.
def test_a_failing_sata_disk_is_asserted_and_its_old_media_errors_kept_as_info() raises:
    var host = Host.new("smart-sata-fail")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var got = first_read(source, NOW)
    assert_status(got.result, OK, "")
    var raw = "exit_status=24 passed=false reallocated_sectors=1904 pending_sectors=16"
    assert_events(
        got.result.events,
        two(
            record(
                event_id(SATA_KEY, "failing", String(NOW)),
                "sda",
                critical(),
                asserted(),
                CODE_FAILING,
                "Disk sda is failing: SMART health check failed",
                raw,
                "",
            ),
            record(
                event_id(SATA_KEY, "media", "1920"),
                "sda",
                info(),
                plain_event(),
                CODE_MEDIA,
                "Disk sda has 1920 media errors at its first read",
                raw,
                "",
            ),
        ),
    )
    _ = host^


# Proves a failing disk is asserted once, nothing more while it stays so, and a deasserted record (critical, about the
# assertion) when it passes again. Catches an assertion made again every hour, or one never ended.
def test_a_failing_disk_is_asserted_once_and_deasserted_when_it_passes_again() raises:
    var host = Host.new("smart-fail-pass")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var first = first_read(source, NOW)
    var again = then_read(source, first.kept, NOW + 3600)
    assert_no_events(again.result)
    host.says("sda", 0, sata_pass())
    var later = NOW + 7200
    var passing = then_read(source, again.kept, later)
    assert_events(
        passing.result.events,
        one(
            record(
                event_id(SATA_KEY, "passing", String(later)),
                "sda",
                critical(),
                deasserted(),
                CODE_FAILING,
                "Disk sda passes its SMART health check again",
                "exit_status=0 passed=true reallocated_sectors=0 pending_sectors=0",
                event_id(SATA_KEY, "failing", String(NOW)),
                later,
            )
        ),
    )
    var kept = _mark(passing.kept).get(SATA_KEY)
    assert_equal(kept.value().failing, "")
    _ = host^


# Proves an NVMe critical warning is a failing disk, its message naming the warning in hex. Catches a warning read as healthy
# because the health verdict of the same output says so.
def test_an_nvme_critical_warning_is_failing() raises:
    var host = Host.new("smart-nvme-warn")
    host.disk("nvme0n1")
    host.says("nvme0n1", 8, nvme_critical_warning())
    var source = host.source()
    var got = first_read(source, NOW)
    assert_events(
        got.result.events,
        one(
            record(
                event_id(NVME_KEY, "failing", String(NOW)),
                "nvme0n1",
                critical(),
                asserted(),
                CODE_FAILING,
                "Disk nvme0n1 is failing: NVMe critical warning 0x04",
                (
                    "exit_status=8 passed=false critical_warning=4 available_spare=100 available_spare_threshold=10"
                    + " media_errors=0"
                ),
                "",
            )
        ),
    )
    _ = host^


# Proves an NVMe disk whose available spare is under its threshold is failing though its verdict passes. Catches a worn-out disk
# that is never reported.
def test_an_nvme_spare_under_its_threshold_is_failing() raises:
    var host = Host.new("smart-nvme-spare")
    host.disk("nvme0n1")
    host.says("nvme0n1", 0, nvme_low_spare())
    var source = host.source()
    var got = first_read(source, NOW)
    assert_equal(len(got.result.events), 1)
    assert_equal(got.result.events[0].message, "Disk nvme0n1 is failing: available spare 3% under its threshold 10%")
    assert_equal(got.result.events[0].code, String(CODE_FAILING))
    _ = host^


# Proves grown media errors make one warning per growth, naming the old and the new count, and none while the count stays.
# Catches a warning on every read, or a growth that goes unreported.
def test_grown_media_errors_are_one_warning_per_growth() raises:
    var host = Host.new("smart-nvme-media")
    host.disk("nvme0n1")
    host.says("nvme0n1", 0, nvme_pass())
    var source = host.source()
    var first = first_read(source, NOW)
    assert_no_events(first.result)
    host.says("nvme0n1", 64, nvme_media_grown())
    var grown = then_read(source, first.kept, NOW)
    assert_events(
        grown.result.events,
        one(
            record(
                event_id(NVME_KEY, "media", "7"),
                "nvme0n1",
                warning(),
                plain_event(),
                CODE_MEDIA,
                "Media errors on disk nvme0n1 grew from 0 to 7",
                (
                    "exit_status=64 passed=true critical_warning=0 available_spare=100 available_spare_threshold=10"
                    + " media_errors=7"
                ),
                "",
            )
        ),
    )
    var same = then_read(source, grown.kept, NOW + 3600)
    assert_no_events(same.result)
    _ = host^


# Proves a SAS disk's grown defects at its first read are an `info` record. Catches old damage raising an alert on a disk the
# daemon has only just seen.
def test_a_sas_disks_grown_defects_at_its_first_read_are_info() raises:
    var host = Host.new("smart-sas")
    host.disk("sdc")
    host.says("sdc", 0, sas_grown())
    var source = host.source()
    var got = first_read(source, NOW)
    assert_events(
        got.result.events,
        one(
            record(
                event_id(SAS_KEY, "media", "3"),
                "sdc",
                info(),
                plain_event(),
                CODE_MEDIA,
                "Disk sdc has 3 media errors at its first read",
                "exit_status=0 passed=true grown_defects=3",
                "",
            )
        ),
    )
    _ = host^


# Proves a disk asleep is left so, reads `ok` and keeps its assertion and count in the mark as they were. Catches a disk woken
# or forgotten for being asleep at the hour.
def test_a_disk_asleep_is_left_so_and_keeps_its_state() raises:
    var host = Host.new("smart-standby")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var first = first_read(source, NOW)
    host.says("sda", 2, standby())
    var asleep = then_read(source, first.kept, NOW + 3600)
    assert_status(asleep.result, OK, "")
    assert_no_events(asleep.result)
    assert_equal(asleep.kept, first.kept, "an asleep disk keeps its assertion and count")
    _ = host^


# Proves a failing disk that is unplugged ends its assertion (critical, about it, with the reason as the message's end and its
# raw) and is forgotten, the other disk's mark kept. Catches an assertion that stays up for a disk that is no longer there.
def test_a_failing_disk_that_is_unplugged_is_deasserted_and_forgotten() raises:
    var host = Host.new("smart-gone")
    host.disk("sda")
    host.disk("sdb")
    host.says("sda", 24, sata_failing())
    host.says("sdb", 0, sas_grown())
    var source = host.source()
    var first = first_read(source, NOW)
    host.unplug("sda")
    var later = NOW + 3600
    var got = then_read(source, first.kept, later)
    var why = "it is no longer listed"
    assert_events(
        got.result.events,
        one(
            record(
                event_id(SATA_KEY, "passing", String(later)),
                "sda",
                critical(),
                deasserted(),
                CODE_FAILING,
                "Disk sda is no longer failing: " + why,
                why,
                event_id(SATA_KEY, "failing", String(NOW)),
                later,
            )
        ),
    )
    var mark = _mark(got.kept)
    assert_equal(len(mark.disks), 1)
    assert_equal(mark.disks[0].key, String(SAS_KEY))
    _ = host^


# Proves a disk replaced in its slot (another serial under the same name) ends the old disk's assertion and the old key is
# forgotten. Catches an assertion that is never ended because the name now holds another disk.
def test_a_disk_replaced_in_its_slot_ends_the_old_disks_assertion() raises:
    var host = Host.new("smart-replaced")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var first = first_read(source, NOW)
    host.says("sda", 0, sata_pass().replace("SN-DISK-0001", "SN-DISK-0002"))
    var got = then_read(source, first.kept, NOW)
    assert_equal(len(got.result.events), 1)
    assert_equal(got.result.events[0].state.value, deasserted().value)
    assert_equal(got.result.events[0].message, "Disk sda is no longer failing: sda now holds another disk")
    assert_equal(got.result.events[0].about, event_id(SATA_KEY, "failing", String(NOW)))
    var mark = _mark(got.kept)
    assert_equal(len(mark.disks), 1)
    assert_equal(mark.disks[0].key, hex_padded(serial_digest("SN-DISK-0002"), 16))
    assert_true(mark.disks[0].key != SATA_KEY)
    assert_equal(mark.disks[0].disk.name, "sda")
    _ = host^


# Proves a disk with no serial is keyed by its name. Catches two such disks sharing a key.
def test_a_disk_with_no_serial_is_keyed_by_its_name() raises:
    var host = Host.new("smart-no-serial")
    host.disk("sda")
    host.says("sda", 24, sata_failing().replace('"serial_number":"SN-DISK-0001",', ""))
    var source = host.source()
    var got = first_read(source, NOW)
    assert_equal(got.result.events[0].event_id, event_id("name-sda", "failing", String(NOW)))
    _ = host^


# Proves disks that swap names between two reads keep their state, found by their serials. Catches an assertion moved to
# whichever disk holds the name.
def test_disks_renumbered_between_reads_keep_their_state() raises:
    var host = Host.new("smart-renumbered")
    host.disk("sda")
    host.disk("sdb")
    host.says("sda", 24, sata_failing())
    host.says("sdb", 0, nvme_pass())
    var source = host.source()
    var first = first_read(source, NOW)
    host.says("sda", 0, nvme_pass())
    host.says("sdb", 24, sata_failing())
    var got = then_read(source, first.kept, NOW + 3600)
    assert_no_events(got.result)
    var mark = _mark(got.kept)
    assert_equal(mark.get(SATA_KEY).value().name, "sdb")
    assert_equal(mark.get(SATA_KEY).value().failing, event_id(SATA_KEY, "failing", String(NOW)))
    assert_equal(mark.get(NVME_KEY).value().name, "sda")
    _ = host^


# Proves a disk asleep under its own name is kept while the disk beside it is read. Catches a sleeping disk judged gone.
def test_a_disk_asleep_under_its_name_is_kept_while_its_neighbours_are_read() raises:
    var host = Host.new("smart-asleep-kept")
    host.disk("sda")
    host.disk("sdb")
    host.says("sda", 24, sata_failing())
    host.says("sdb", 0, nvme_pass())
    var source = host.source()
    var first = first_read(source, NOW)
    host.says("sda", 2, standby())
    var got = then_read(source, first.kept, NOW + 3600)
    assert_no_events(got.result)
    assert_equal(got.kept, first.kept)
    _ = host^


# Proves a serial missing from one read leaves the disk's key as it was: no end and no new assertion. Catches a failing disk
# asserted again under a key of its name for one read.
def test_a_serial_missing_for_one_read_keeps_the_disks_key() raises:
    var host = Host.new("smart-serial-blip")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var first = first_read(source, NOW)
    host.says("sda", 24, sata_failing().replace('"serial_number":"SN-DISK-0001",', ""))
    var got = then_read(source, first.kept, NOW + 3600)
    assert_no_events(got.result)
    assert_equal(got.kept, first.kept)
    _ = host^


# Proves every disk gone ends their assertions, the source reads `unsupported` (no physical disk) with the mark that ended them,
# and a read after that, with nothing left to end, keeps the mark. Catches an assertion that outlives the last disk of a host.
def test_every_disk_gone_ends_their_assertions_and_the_source_is_unsupported() raises:
    var host = Host.new("smart-all-gone")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var first = first_read(source, NOW)
    host.unplug("sda")
    var got = then_read(source, first.kept, NOW + 3600)
    assert_status(got.result, UNSUPPORTED, "no physical disk is listed")
    assert_equal(len(got.result.events), 1)
    assert_equal(got.result.events[0].state.value, deasserted().value)
    assert_equal(len(_mark(got.kept).disks), 0)
    var after = source.read(Optional[String](got.kept.copy()), NOW + 7200)
    assert_nothing_but(after, UNSUPPORTED, "no physical disk is listed")
    _ = host^


# Proves a disk that reports no media count keeps none, and its first count later is an `info` record. Catches a missing count
# kept as 0, which would make the first real count a growth.
def test_a_disk_with_no_media_count_keeps_none_and_its_first_count_is_info() raises:
    var host = Host.new("smart-no-count")
    host.disk("sdc")
    host.says("sdc", 0, '{"serial_number":"SN-SAS-0001","smart_status":{"passed":true}}')
    var source = host.source()
    var first = first_read(source, NOW)
    assert_status(first.result, OK, "")
    assert_no_events(first.result)
    assert_false(Bool(_mark(first.kept).get(SAS_KEY).value().media))
    host.says("sdc", 0, sas_grown())
    var counted = then_read(source, first.kept, NOW)
    assert_events(
        counted.result.events,
        one(
            record(
                event_id(SAS_KEY, "media", "3"),
                "sdc",
                info(),
                plain_event(),
                CODE_MEDIA,
                "Disk sdc has 3 media errors at its first read",
                "exit_status=0 passed=true grown_defects=3",
                "",
            )
        ),
    )
    _ = host^


# Proves a passing disk that is unplugged is forgotten with no record, the other disk's mark kept. Catches a record made for the
# end of a condition that was never asserted.
def test_a_passing_disk_that_is_unplugged_is_forgotten_with_no_record() raises:
    var host = Host.new("smart-gone-passing")
    host.disk("sda")
    host.disk("sdc")
    host.says("sda", 0, sata_pass())
    host.says("sdc", 0, sas_grown())
    var source = host.source()
    var first = first_read(source, NOW)
    host.unplug("sda")
    var got = then_read(source, first.kept, NOW + 3600)
    assert_no_events(got.result)
    var mark = _mark(got.kept)
    assert_equal(len(mark.disks), 1)
    assert_equal(mark.disks[0].key, String(SAS_KEY))
    _ = host^


# Proves the mark is the JSON the Rust writes: the disks by key, each with `name`, `failing` and `media` (a number or `null`), no
# spaces, so a mark written by either daemon is read by the other. Catches a mark in another order or shape, which would read as
# a first read and make every old media count a new record.
def test_the_mark_is_written_as_the_rust_writes_it() raises:
    var host = Host.new("smart-mark-bytes")
    host.disk("sda")
    host.disk("sdc")
    host.says("sda", 24, sata_failing())
    host.says("sdc", 0, '{"serial_number":"SN-SAS-0001","smart_status":{"passed":true}}')
    var source = host.source()
    var got = first_read(source, NOW)
    var failing = event_id(SATA_KEY, "failing", String(NOW))
    assert_equal(
        got.kept,
        (
            '{"disks":{"'
            + String(SATA_KEY)
            + '":{"name":"sda","failing":"'
            + failing
            + '","media":1920},"'
            + String(SAS_KEY)
            + '":{"name":"sdc","failing":"","media":null}}}'
        ),
    )
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
