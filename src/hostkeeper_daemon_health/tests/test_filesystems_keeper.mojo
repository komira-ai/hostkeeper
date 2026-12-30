# =============================================================================
# test_filesystems_keeper.mojo -- the filesystems in the keeper's heartbeats: read at each heartbeat, left out of a full health.
# =============================================================================
#
# The port of one test of crates/hostkeeper-daemon/tests/filesystems.rs: every_heartbeat_carries_the_filesystems_unless_the_health_is_full.
# The file's other tests are in test_filesystems.mojo.
#
# Changes from the Rust: `check_health` is `within_bounds` of `testing_core`; the keeper is the `HealthKeeper[NotesLog, Says]` of
# `testing_core`, its probe never asked.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.filesystems import MOUNTINFO
from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_EVENTS
from hostkeeper_daemon_health.link_seam import HostHealthSource
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.testing_core import (
    Keeper,
    NOW,
    boot,
    encoded_len,
    full_event,
    ids,
    padded,
    put_text,
    repeat,
    start,
    within_bounds,
    yes,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves every heartbeat's health carries the filesystems as read then, within the health's bounds; and that a health that would pass
# 4096 bytes leaves them out, with the memory devices, before it sends fewer records, and has them again once it fits. Catches the
# filesystems read once at the start (a disk filling later never reported), or a health over its bound, which the coordinator refuses
# whole.
def test_every_heartbeat_carries_the_filesystems_unless_the_health_is_full() raises:
    var state = Scratch.new("filesystems-keeper-state")
    var host = Scratch.new("filesystems-keeper-host")
    var keeper = start(state.path, boot(repeat("b", 64)), yes(), Notes()).reading_filesystems(
        PlatformKind.LINUX, host.path
    )
    assert_equal(len(keeper.health().filesystems), 0, "no mount table yet")
    put_text(join(host.path, MOUNTINFO), "22 1 259:2 / / rw,relatime - ext4 /dev/nvme0n1p2 rw\n")
    var first = keeper.health()
    within_bounds(first)
    assert_equal(len(first.filesystems), 1)
    assert_equal(first.filesystems[0].mount, "/")

    for n in range(12):
        _ = keeper.read(
            "source" + padded(String(n), 10, "0"),
            SourceRead.unreadable(repeat("r", 64)),
            NOW,
        )
    var records = List[HardwareEvent]()
    for n in range(1, 7):
        records.append(full_event(UInt64(n)))
    _ = keeper.record("sel", "", records, NOW)
    var crowded = keeper.health()
    within_bounds(crowded)
    assert_true(encoded_len(crowded) <= 4096)
    assert_equal(len(crowded.filesystems), 0, "left out with the devices")
    assert_equal(len(crowded.sources), 12, "the states kept")
    assert_true(len(crowded.events) > 0 and len(crowded.events) < 6)

    var written = List[String]()
    for n in range(1, 7):
        written.append(padded(String(n), 64, "0"))
    keeper.written(written)
    var again = keeper.health()
    assert_equal(len(again.events), 0)
    assert_equal(len(again.filesystems), 1, "back once the health fits")
    _ = state^
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
