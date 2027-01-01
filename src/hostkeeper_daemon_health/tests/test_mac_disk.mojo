# =============================================================================
# test_mac_disk.mojo -- a Mac's internal disk's SMART verdict: `diskutil info -plist disk0` read from fixtures, judged into whole
# records (failing asserted once, verified again deasserted about it), and every failure of the program or its output as the
# source's state; the source driven as the daemon drives it into a keeper over a scratch state directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_disk.rs, all 5 tests, over the fixtures of `tests/fixtures/mac_health` staged at
# `fixtures/mac_health`. `diskutil` is the scripted fake: nothing runs a program.
#
# Not ported: none.
#
# Where the Mojo differs from the Rust: `parse_info` raises the reason where the Rust returns it as an `Err`; the program that did
# not run is a `RunError`, so its reason ends with the text of that error (`cannot run <program>: <why>`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.hardware_sources import poll
from hostkeeper_daemon_health.mac_disk import (
    DISKUTIL_EVERY_SECS,
    DiskInfo,
    DiskutilSource,
    SOURCE,
    SmartStatus,
    diskutil_argv,
    judge,
    parse_info,
)
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_mac import (
    NOW,
    argv_text,
    assert_state,
    exited,
    fixture_text,
    mac_keeper,
    ok_status,
    printed,
    record,
    same_events,
    signalled,
    unreadable_status,
    unsupported_status,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import ScriptedRunner, describe, one, two

comptime MEDIA = "APPLE SSD AP0512Z"
"""The disk's name in the fixtures."""


def _info(status: SmartStatus, word: String, media: String = MEDIA) -> DiskInfo:
    return DiskInfo(status, word, media)


def _raw(word: String) -> String:
    return "disk0 SMARTStatus " + word + " (MediaName " + String(MEDIA) + ")"


def _record(event_id: String, at: UInt64, state: Int, message: String, word: String, about: String) -> HardwareEvent:
    return record(
        HardwareComponent.HARDWARE_COMPONENT_DISK,
        "disk0",
        "diskutil",
        "disk_failing",
        event_id,
        at,
        HardwareSeverity.HARDWARE_SEVERITY_CRITICAL,
        state,
        message,
        _raw(word),
        about,
    )


def _failing(at: UInt64) -> HardwareEvent:
    return _record(
        "diskutil:disk0:failing:" + String(at),
        at,
        HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
        "Disk disk0 says it is failing (SMART status Failing)",
        "Failing",
        "",
    )


def _passing(at: UInt64, about: String) -> HardwareEvent:
    return _record(
        "diskutil:disk0:passing:" + String(at),
        at,
        HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
        "Disk disk0 passes its SMART check again (SMART status Verified)",
        "Verified",
        about,
    )


def _same_info(got: DiskInfo, want: DiskInfo) raises:
    assert_true(got.status == want.status)
    assert_equal(got.word, want.word)
    assert_equal(got.media, want.media)


def _plist(body: String) -> String:
    return String('<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n') + body + "\n</plist>\n"


def _refused(text: String, why: String) raises:
    try:
        _ = parse_info(text.as_bytes())
        assert_true(False, "no verdict: " + why)
    except e:
        assert_equal(String(e), why)


# Proves each verdict of the fixtures is read with its word and the disk's name, and a disk with no name has an empty one. Catches
# a failing disk read as another verdict, or the name the record's `raw` carries lost.
def test_the_verdicts_of_the_fixtures_are_read() raises:
    _same_info(parse_info(fixture_text("diskutil-verified.plist").as_bytes()), _info(SmartStatus.verified(), "Verified"))
    _same_info(parse_info(fixture_text("diskutil-failing.plist").as_bytes()), _info(SmartStatus.failing(), "Failing"))
    _same_info(
        parse_info(fixture_text("diskutil-not-supported.plist").as_bytes()),
        _info(SmartStatus.not_supported(), "Not Supported"),
    )
    var unnamed = (
        fixture_text("diskutil-verified.plist")
        .replace("<key>MediaName</key>", "<key>OtherName</key>")
        .replace("Verified", "About to Fail")
    )
    _same_info(parse_info(unnamed.as_bytes()), _info(SmartStatus.other("About to Fail"), "About to Fail", ""))


# Proves output that is not a property list, one whose top is not a dictionary, and one with no `SMARTStatus` string each give
# their reason and no verdict. Catches a broken answer read as a disk with no fault.
def test_output_with_no_verdict_is_refused_with_its_reason() raises:
    _refused("Could not find disk: disk0", "diskutil printed no property list")
    _refused(_plist("<array><string>Verified</string></array>"), "diskutil printed no dictionary")
    _refused(
        _plist("<dict><key>MediaName</key><string>x</string></dict>"), "diskutil printed no SMARTStatus of disk0"
    )
    _refused(
        _plist("<dict><key>SMARTStatus</key><integer>1</integer></dict>"), "diskutil printed no SMARTStatus of disk0"
    )


def _judged(info: DiskInfo, open: String, now: UInt64, kept: String, events: List[HardwareEvent]) raises:
    var got = judge(info, open, now)
    assert_equal(got.kept, kept)
    same_events(got.events, events)


# Proves the rule: `Failing` with nothing open asserts, `Failing` while open makes nothing, `Verified` while open deasserts about
# the assertion, and `Verified`, `Not Supported` or an unknown word with nothing open makes nothing; the mark follows. Catches a
# failing disk recorded at every read, a recovery not recorded, or a disk that stopped reporting read as passing.
def test_failing_asserts_once_and_verified_ends_it() raises:
    var failing = _info(SmartStatus.failing(), "Failing")
    var verified = _info(SmartStatus.verified(), "Verified")
    var open = "diskutil:disk0:failing:" + String(NOW)
    _judged(failing, "", NOW, open, one(_failing(NOW)))
    _judged(failing, open, NOW + 900, open, List[HardwareEvent]())
    _judged(verified, open, NOW + 1800, "", one(_passing(NOW + 1800, open)))
    _judged(verified, "", NOW, "", List[HardwareEvent]())
    _judged(_info(SmartStatus.not_supported(), "Not Supported"), open, NOW, open, List[HardwareEvent]())
    var other = _info(SmartStatus.other("About to Fail"), "About to Fail")
    _judged(other, open, NOW, open, List[HardwareEvent]())
    _judged(other, "", NOW, "", List[HardwareEvent]())


# Proves the source as the daemon drives it: a verified disk is `ok` with no record and the state file untouched; failing holds one
# critical assertion, kept once however often it is read; `Not Supported` is `unsupported` and keeps the assertion; verified again
# holds the deassertion about it. `diskutil` is asked exactly `info -plist disk0` each time. Catches a failing Mac disk never
# reaching the coordinator, reported at every read, or its end lost.
def test_a_failing_disk_is_held_once_and_its_end_too() raises:
    var dir = Scratch.new("mac-disk-cycle")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-1"), NOW - 3600)
    var clock = TestUnixClock(NOW)
    var runner = ScriptedRunner()
    runner.then(diskutil_argv(), printed(fixture_text("diskutil-verified.plist")))
    runner.then(diskutil_argv(), printed(fixture_text("diskutil-failing.plist")))
    runner.then(diskutil_argv(), printed(fixture_text("diskutil-failing.plist")))
    runner.then(diskutil_argv(), printed(fixture_text("diskutil-not-supported.plist")))
    runner.then(diskutil_argv(), printed(fixture_text("diskutil-verified.plist")))
    var source = DiskutilSource(runner.copy())
    assert_equal(source.name(), SOURCE)
    assert_equal(source.every_secs(), DISKUTIL_EVERY_SECS)

    assert_equal(poll(source, keeper, clock), 0)
    assert_state(keeper.health(), SOURCE, ok_status(), "")
    assert_true(not Bool(keeper.mark(SOURCE)), "nothing to keep yet")

    var failed_at = NOW + DISKUTIL_EVERY_SECS
    clock.set(failed_at)
    assert_equal(poll(source, keeper, clock), 1)
    same_events(keeper.health().events, one(_failing(failed_at)))
    var open = "diskutil:disk0:failing:" + String(failed_at)
    assert_equal(keeper.mark(SOURCE).value(), open)

    clock.set(NOW + 2 * DISKUTIL_EVERY_SECS)
    assert_equal(poll(source, keeper, clock), 0)

    clock.set(NOW + 3 * DISKUTIL_EVERY_SECS)
    assert_equal(poll(source, keeper, clock), 0)
    assert_state(keeper.health(), SOURCE, unsupported_status(), "disk0 reports no SMART status")
    assert_equal(keeper.mark(SOURCE).value(), open)

    var passed_at = NOW + 4 * DISKUTIL_EVERY_SECS
    clock.set(passed_at)
    assert_equal(poll(source, keeper, clock), 1)
    same_events(keeper.health().events, two(_failing(failed_at), _passing(passed_at, open)))
    assert_equal(keeper.mark(SOURCE).value(), "")
    var calls = runner.calls()
    assert_equal(len(calls), 5)
    for i in range(len(calls)):
        assert_equal(argv_text(calls[i].argv), "/usr/sbin/diskutil info -plist disk0")
    _ = dir^


def _unreadable(runner: ScriptedRunner, why: String) raises:
    var source = DiskutilSource(runner.copy())
    var read = source.read(Optional[String]("diskutil:disk0:failing:1"), NOW)
    assert_equal(read.status.value, unreadable_status(), why)
    assert_equal(read.reason, why)
    assert_equal(len(read.events), 0, why)
    assert_true(not Bool(read.mark), why)


# Proves every failure is the source `unreadable` with its reason, no record and the mark kept: `diskutil` not run, exiting 1,
# ended by a signal, printing no property list, and a verdict this release does not know. Catches a Mac whose disk cannot be read
# shown as one with a healthy disk.
def test_every_failure_is_unreadable_with_its_reason() raises:
    var spawn = ScriptedRunner()
    spawn.then_error(diskutil_argv(), RunError.failed("/usr/sbin/diskutil", "no such file"))
    _unreadable(spawn, "diskutil did not run: cannot run /usr/sbin/diskutil: no such file")
    var timed = ScriptedRunner()
    timed.then_error(diskutil_argv(), RunError.timed_out("/usr/sbin/diskutil"))
    _unreadable(timed, "diskutil did not run: /usr/sbin/diskutil did not finish within its deadline and was killed")
    var exit_one = ScriptedRunner()
    exit_one.then(diskutil_argv(), exited(1, "Could not find disk: disk0"))
    _unreadable(exit_one, "diskutil exited 1")
    var signal = ScriptedRunner()
    signal.then(diskutil_argv(), signalled())
    _unreadable(signal, "diskutil was ended by a signal")
    var no_plist = ScriptedRunner()
    no_plist.then(diskutil_argv(), printed("not a plist"))
    _unreadable(no_plist, "diskutil printed no property list")
    var unknown = ScriptedRunner()
    unknown.then(diskutil_argv(), printed(fixture_text("diskutil-verified.plist").replace("Verified", "About to Fail")))
    _unreadable(unknown, 'disk0 has the SMART status "About to Fail"')
    var nothing = ScriptedRunner()
    _unreadable(nothing, "diskutil did not run: there is no program to run")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
