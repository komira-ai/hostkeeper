# =============================================================================
# test_smart_listing.mojo -- which disks SMART reads and what makes the source's state: smartctl missing, timing out or not
# starting, the disks a scratch root lists and the ones it does not, the worst disk deciding, too many disks, and the mark.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/smart.rs, in part (7 of its 31 tests):
# a_timeout_or_a_program_that_cannot_start_is_unreadable, smartctl_not_installed_is_unsupported_and_runs_nothing,
# no_physical_disk_is_unsupported_and_no_listing_is_unreadable, only_physical_disks_with_plain_names_are_listed_and_read,
# the_worst_disk_decides_the_state, more_disks_than_the_bound_are_unreadable_and_the_first_are_read and
# a_mark_that_does_not_parse_is_a_first_read. The rest are in test_smart_parse.mojo and test_smart_records.mojo.
#
# Where the Mojo differs from the Rust: the fake `smartctl` is `ScriptedRunner` (the Rust `FakeLaunchctl`), whose argv carries the
# program, and whose error for a call with no answer reads `there is no program to run`; the recorded outputs are
# `testing_smart_fixtures`'s functions. New in the Mojo port: a_program_that_fails_to_start_says_why,
# output_the_runner_cut_is_unreadable, a_device_link_counts_when_it_leads_somewhere, the_first_disk_at_fault_is_named, a_mark_of_another_shape_is_a_first_read,
# a_mark_with_missing_and_unknown_members_reads_with_defaults and the_mark_keeps_its_disks_by_key.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, unlink, write_private

from hostkeeper_daemon_health.smart import CODE_FAILING, MAX_SMART_DISKS, OUTPUT_MAX, list_disks
from hostkeeper_daemon_health.smart_mark import DiskMark, SmartMark
from hostkeeper_daemon_health.testing_smart import (
    NOW,
    Host,
    assert_calls,
    assert_no_events,
    assert_nothing_but,
    assert_status,
    assert_strings,
    named,
    repeat,
    then_read,
)
from hostkeeper_daemon_health.testing_smart_fixtures import (
    no_smart,
    nvme_pass,
    open_failed,
    sata_failing,
    sata_pass,
    standby,
)

comptime OK = SourceStatus.SOURCE_STATUS_OK
comptime UNSUPPORTED = SourceStatus.SOURCE_STATUS_UNSUPPORTED
comptime UNREADABLE = SourceStatus.SOURCE_STATUS_UNREADABLE


def _sd(n: Int) -> String:
    """`sd` and `n` in three digits."""
    var digits = String(n)
    return "sd" + repeat("0", 3 - digits.byte_length()) + digits


# Proves a run that times out is unreadable with the disk named, a call that is answered by nothing says why it could not run,
# and neither makes a record. Catches a hung smartctl that stops the other disks from being read.
def test_a_timeout_or_a_program_that_cannot_start_is_unreadable() raises:
    var host = Host.new("smart-timeout")
    host.disk("sda")
    host.runner.then_error(host.argv("sda"), RunError.timed_out("x"))
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "/dev/sda: smartctl timed out")
    assert_no_events(done)
    done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "smartctl cannot run: there is no program to run")
    _ = host^


# Proves output the runner says it cut is unreadable whatever its length, and the disk is named. Catches a cut JSON read as
# "not JSON", which hides that the output was too long.
def test_output_the_runner_cut_is_unreadable() raises:
    var host = Host.new("smart-cut")
    host.disk("sda")
    host.runner.always(
        host.argv("sda"), CommandOutput(Optional[Int32](Int32(0)), List[UInt8](sata_pass().as_bytes()), True)
    )
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "/dev/sda: output past " + String(OUTPUT_MAX) + " bytes")
    assert_no_events(done)
    _ = host^


# Proves a program that cannot be started says why, in the runner's words. Catches a start failure reported with no cause.
def test_a_program_that_fails_to_start_says_why() raises:
    var host = Host.new("smart-no-start")
    host.disk("sda")
    host.runner.then_error(host.argv("sda"), RunError.failed(host.smartctl(), "Permission denied (os error 13)"))
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "smartctl cannot run: Permission denied (os error 13)")
    _ = host^


# Proves a host without smartctl reads `unsupported` naming the program, with no mark kept, and runs nothing. Catches a host
# that lacks smartmontools reading as having broken disks.
def test_smartctl_not_installed_is_unsupported_and_runs_nothing() raises:
    var host = Host.new("smart-missing")
    host.disk("sda")
    unlink(host.smartctl())
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_nothing_but(done, UNSUPPORTED, host.smartctl() + " is not installed")
    assert_equal(len(host.runner.calls()), 0)
    _ = host^


# Proves a host with no physical disk reads `unsupported`, and one whose `sys/block` cannot be listed reads `unreadable` with the
# error. Catches a missing listing read as a host with no disks.
def test_no_physical_disk_is_unsupported_and_no_listing_is_unreadable() raises:
    var host = Host.new("smart-no-disk")
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNSUPPORTED, "no physical disk is listed")
    remove_tree(join(host.root(), "sys/block"))
    done = source.read(Optional[String](), NOW)
    assert_equal(done.status.value, UNREADABLE)
    assert_true(done.reason.startswith("sys/block is not listed: "), done.reason)
    _ = host^


# Proves only physical disks with plain names are listed and read, in the order of their names: virtual devices, a removable disk,
# a name with a capital or a dash or past 32 bytes, an entry with no `device` and one that leads nowhere are left out; a disk with
# no `removable` file is kept. Catches a loop device, a CD drive or a name that starts with a dash (an option of smartctl) read.
def test_only_physical_disks_with_plain_names_are_listed_and_read() raises:
    var host = Host.new("smart-filter")
    host.disk("sda")
    host.disk("nvme0n1")
    host.disk("loop0")
    host.disk("dm-0")
    host.disk("sr0")
    host.disk("zram0")
    host.disk("md127")
    host.disk("nbd0")
    host.disk("ram0")
    host.disk("fd0")
    host.disk("sdb")
    write_private(join(host.root(), "sys/block/sdb/removable"), String("1\n").as_bytes())
    host.disk("-a")
    host.disk("Sdc")
    host.disk(repeat("a", 33))
    mkdir_p(join(host.root(), "sys/block/sdd"))
    host.disk("sde")
    unlink(join(host.root(), "sys/block/sde/removable"))
    assert_strings(list_disks(host.root()), named("nvme0n1", "sda", "sde"))
    host.says("sda", 0, sata_pass())
    host.says("nvme0n1", 0, nvme_pass())
    host.says("sde", 2, standby())
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, OK, "")
    assert_calls(host, named("nvme0n1", "sda", "sde"))
    _ = host^


# Proves a `device` entry that is a link counts when what it leads to exists and not when it is dangling. Catches a disk with a
# broken link read, or one behind a link skipped.
def test_a_device_link_counts_when_it_leads_somewhere() raises:
    var host = Host.new("smart-device-link")
    var block = join(host.root(), "sys/block")
    mkdir_p(join(block, "sdf"))
    symlink("../nowhere", join(block, "sdf/device"))
    mkdir_p(join(block, "sdg"))
    mkdir_p(join(host.root(), "sys/devices/sdg"))
    symlink("../../devices/sdg", join(block, "sdg/device"))
    assert_strings(list_disks(host.root()), named("sdg"))
    _ = host^


# Proves the worst disk decides the state (unreadable over unsupported over ok) and the disks that were read are judged whatever
# the state. Catches a disk that cannot be read hiding a failing one beside it.
def test_the_worst_disk_decides_the_state() raises:
    var host = Host.new("smart-worst")
    host.disk("sda")
    host.disk("sdb")
    host.says("sda", 0, sata_pass())
    host.says("sdb", 4, no_smart())
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNSUPPORTED, "/dev/sdb reports no SMART")
    host.disk("sdc")
    host.says("sdc", 2, open_failed())
    host.says("sda", 24, sata_failing())
    done = source.read(Optional[String](), NOW)
    assert_equal(done.status.value, UNREADABLE)
    assert_true(done.reason.startswith("/dev/sdc did not open"), done.reason)
    assert_equal(done.events[0].code, String(CODE_FAILING), "the disks read are judged whatever the state")
    _ = host^


# Proves the first disk at fault is the one named, whichever kind of fault the later ones have. Catches a reason that names the
# last disk, or the first of a milder kind.
def test_the_first_disk_at_fault_is_named() raises:
    var host = Host.new("smart-first-fault")
    host.disk("sda")
    host.disk("sdb")
    host.disk("sdc")
    host.disk("sdd")
    host.says("sda", 4, no_smart())
    host.says("sdb", 4, no_smart())
    host.says("sdc", 2, open_failed())
    host.says("sdd", 1, "not json")
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(done, UNREADABLE, "/dev/sdc did not open: Smartctl open device: /dev/sdb failed: No such device")
    _ = host^


# Proves more disks than the bound are unreadable, the reason names how many were listed, and only the first are read. Catches a
# host with hundreds of disks making hundreds of runs.
def test_more_disks_than_the_bound_are_unreadable_and_the_first_are_read() raises:
    var host = Host.new("smart-many")
    var names = List[String]()
    for n in range(MAX_SMART_DISKS + 1):
        names.append(_sd(n))
        host.disk(names[n])
        host.says(names[n], 0, sata_pass())
    var source = host.source()
    var done = source.read(Optional[String](), NOW)
    assert_status(
        done, UNREADABLE, String(MAX_SMART_DISKS + 1) + " disks listed, the first " + String(MAX_SMART_DISKS) + " read"
    )
    var calls = host.runner.calls()
    assert_equal(len(calls), MAX_SMART_DISKS)
    var last = host.argv(names[MAX_SMART_DISKS])
    for i in range(len(calls)):
        assert_false(calls[i].argv[len(last) - 1] == last[len(last) - 1], "the disk past the bound is not read")
    _ = host^


# Proves a mark that is not JSON is a first read (the failing disk is asserted and its media errors recorded). Catches a damaged
# mark file stopping the source for good.
def test_a_mark_that_does_not_parse_is_a_first_read() raises:
    var host = Host.new("smart-bad-mark")
    host.disk("sda")
    host.says("sda", 24, sata_failing())
    var source = host.source()
    var got = then_read(source, "not json", NOW)
    assert_equal(len(got.result.events), 2)
    _ = host^


# Proves a mark of another shape than the source writes (not an object, a member of the wrong type, a count that is no whole
# number, a member named twice) is a first read, as serde's derived reader makes it. Catches a mark that is half read.
def test_a_mark_of_another_shape_is_a_first_read() raises:
    var shapes = List[String]()
    shapes.append("[]")
    shapes.append("null")
    shapes.append('{"disks":[]}')
    shapes.append('{"disks":{"k":5}}')
    shapes.append('{"disks":{"k":{"name":5}}}')
    shapes.append('{"disks":{"k":{"failing":null}}}')
    shapes.append('{"disks":{"k":{"media":1.5}}}')
    shapes.append('{"disks":{"k":{"media":-1}}}')
    shapes.append('{"disks":{"k":{"media":"7"}}}')
    shapes.append("{")
    shapes.append('{"disks":{},"disks":{}}')
    shapes.append('{"disks":{"k":{"name":"a","name":"b"}}}')
    shapes.append('{"disks":{"k":{"media":1,"media":2}}}')
    shapes.append('{"disks":{"k":{"failing":"a","failing":"b"}}}')
    for i in range(len(shapes)):
        assert_equal(len(SmartMark.from_text(Optional[String](shapes[i].copy())).disks), 0, shapes[i])
    assert_equal(len(SmartMark.from_text(Optional[String]()).disks), 0)


# Proves a mark with a member missing or one the source does not know is read with the defaults, its disks in the order of their
# keys. Catches a mark written by a later daemon that the earlier one cannot read, or a default that is not empty.
def test_a_mark_with_missing_and_unknown_members_reads_with_defaults() raises:
    assert_equal(len(SmartMark.parse("{}").disks), 0)
    var mark = SmartMark.from_text(
        Optional[String](
            '{"extra":1,"disks":{"k1":{"name":"sda","new":true},"k0":{"media":3,"failing":"f"},"k2":{"media":null}}}'
        )
    )
    assert_equal(len(mark.disks), 3)
    assert_equal(mark.disks[0].key, "k0")
    assert_equal(mark.disks[0].disk, DiskMark("", "f", Optional[UInt64](3)))
    assert_equal(mark.disks[1].key, "k1")
    assert_equal(mark.disks[1].disk, DiskMark("sda", "", Optional[UInt64]()))
    assert_equal(mark.disks[2].disk, DiskMark())
    var twice = SmartMark.from_text(Optional[String]('{"disks":{"k":{"name":"a","media":1},"k":{"name":"b"}}}'))
    assert_equal(len(twice.disks), 1)
    assert_equal(twice.disks[0].disk, DiskMark("b", "", Optional[UInt64]()))


# Proves the mark keeps its disks by key whatever the order they are set in, a key set again takes the new value, a text is
# escaped as JSON, and forgetting a disk that is not there changes nothing. Catches a mark that differs from the Rust's `BTreeMap`.
def test_the_mark_keeps_its_disks_by_key() raises:
    var mark = SmartMark()
    mark.set("b", DiskMark("sdb", "", Optional[UInt64]()))
    mark.set("a", DiskMark("sda", "f", Optional[UInt64](1)))
    mark.set("b", DiskMark("sdb2", "", Optional[UInt64](2)))
    mark.set('c"', DiskMark("sdc", "", Optional[UInt64]()))
    mark.set("ab", DiskMark("sdab", "", Optional[UInt64]()))
    assert_equal(
        mark.to_json(),
        (
            '{"disks":{"a":{"name":"sda","failing":"f","media":1},"ab":{"name":"sdab","failing":"","media":null},'
            + '"b":{"name":"sdb2","failing":"","media":2},"c\\"":{"name":"sdc","failing":"","media":null}}}'
        ),
    )
    mark.remove("a")
    mark.remove("zz")
    assert_equal(len(mark.disks), 3)
    assert_false(Bool(mark.get("a")))
    assert_equal(mark.get("b").value().name, "sdb2")
    assert_equal(SmartMark().to_json(), '{"disks":{}}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
