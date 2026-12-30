# =============================================================================
# test_host_health_states.mojo -- the sources' states in the keeper: what one read of a source leaves in the heartbeat's `sources`
# and in the state file.
# =============================================================================
#
# Not a port of a Rust test file by name: the Rust holds these behaviours in the tests of `hardware_sources` (which run the workers)
# and in tests/filesystems.rs's keeper test. They are `HealthKeeper::read` (crates/hostkeeper-daemon/src/host_health.rs) held on its
# own: a read's state is kept by its token, a read with neither mark nor records leaves the file as it was, a read with records and
# no mark keeps the mark it had, the reason and the token are cut to their bounds, and a heartbeat lists at most twelve states in the
# order of their tokens.
#
# The port of one test of crates/hostkeeper-daemon/tests/hardware_sources.rs, the keeper's:
# the_health_carries_fewer_records_when_the_states_would_break_its_bound (its records are `testing_core.full_event`, warnings read
# at seconds 1 to 6, where the Rust's are criticals of one second: the order they are sent in is the same).
#
# Tests: a_read_keeps_the_sources_state_and_holds_its_records, a_read_with_neither_mark_nor_records_leaves_the_file_as_it_was,
# a_state_and_its_reason_are_cut_to_their_bounds, a_heartbeat_lists_twelve_states_in_the_order_of_their_tokens,
# the_health_carries_fewer_records_when_the_states_would_break_its_bound, and
# the_helpers_refuse_a_health_past_its_bounds_and_plant_links_and_directories (the helpers of testing_core, whose every line must run).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent, SourceState, SourceStatus
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_BOOT_ID, MAX_EVENTS, MAX_SOURCE, MAX_SOURCE_REASON, MAX_SOURCES
from hostkeeper_daemon_health.link_seam import HostHealthSource
from hostkeeper_daemon_health.testing_core import (
    NOW,
    WARNING,
    boot,
    event,
    full_event,
    ids,
    on_file,
    padded,
    parent_of,
    repeat,
    start,
    within_bounds,
    yes,
)
from hostkeeper_daemon_health.testing_core_capacity import plant
from hostkeeper_daemon_health.testing_scratch import Scratch


def _one(id: String) -> List[HardwareEvent]:
    var out = List[HardwareEvent]()
    out.append(event(id, WARNING, NOW, "sel"))
    return out^


# Proves one read of a source keeps its state for the heartbeats and holds its records and its mark, and that the next read of the
# same source replaces the state. Catches a source's state lost between heartbeats, or a record read not held.
def test_a_read_keeps_the_sources_state_and_holds_its_records() raises:
    var dir = Scratch.new("health-states-read")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    assert_equal(keeper.read("sel", SourceRead.ok("m1", _one("a")), NOW), 1)
    assert_equal(keeper.mark("sel").value(), "m1")
    var health = keeper.health()
    assert_equal(len(health.sources), 1)
    assert_equal(health.sources[0].source, "sel")
    assert_equal(health.sources[0].status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(health.sources[0].reason, "")
    assert_equal(keeper.read("sel", SourceRead.unreadable("the log is gone"), NOW), 0)
    var again = keeper.health()
    assert_equal(len(again.sources), 1)
    assert_equal(again.sources[0].status.value, SourceStatus.SOURCE_STATUS_UNREADABLE)
    assert_equal(again.sources[0].reason, "the log is gone")
    assert_equal(len(again.events), 1, "the record read before is still held")
    _ = dir^


# Proves a read with neither a mark nor a record leaves the state file as it was, so a source the host lacks has no first read yet; a
# read with records and no mark keeps the mark it had, and one with records and no mark of a source never read keeps an empty mark.
# Catches a source the host lacks marked as read at its first beat, so the records of its first real read are not history.
def test_a_read_with_neither_mark_nor_records_leaves_the_file_as_it_was() raises:
    var dir = Scratch.new("health-states-quiet")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    assert_equal(keeper.read("smart", SourceRead.unsupported("no smartctl"), NOW), 0)
    assert_false(Bool(keeper.mark("smart")))
    assert_equal(on_file(dir.path).sources.find("smart"), -1)
    assert_equal(len(keeper.health().sources), 1)
    _ = keeper.read("sel", SourceRead.ok("m1", List[HardwareEvent]()), NOW)
    var no_mark = SourceRead(
        SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), Optional[String](), _one("b")
    )
    assert_equal(keeper.read("sel", no_mark^, NOW), 1)
    assert_equal(keeper.mark("sel").value(), "m1")
    var fresh = SourceRead(SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), Optional[String](), _one("c"))
    assert_equal(keeper.read("rasdaemon", fresh^, NOW), 1)
    assert_equal(keeper.mark("rasdaemon").value(), "")
    _ = dir^


# Proves a source's token is cut to 16 bytes and its reason to 64. Catches a state past its bound, which the coordinator refuses with
# the whole health.
def test_a_state_and_its_reason_are_cut_to_their_bounds() raises:
    var dir = Scratch.new("health-states-cut")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    _ = keeper.read(repeat("s", MAX_SOURCE + 4), SourceRead.unreadable(repeat("r", MAX_SOURCE_REASON + 20)), NOW)
    var health = keeper.health()
    assert_equal(health.sources[0].source, repeat("s", MAX_SOURCE))
    assert_equal(health.sources[0].reason, repeat("r", MAX_SOURCE_REASON))
    _ = dir^


# Proves a heartbeat lists at most twelve states, in the order of their tokens whatever the order they were read in. Catches a health
# past its bound of twelve states, or states in the order of their first read.
def test_a_heartbeat_lists_twelve_states_in_the_order_of_their_tokens() raises:
    var dir = Scratch.new("health-states-twelve")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    for k in range(14):
        var n = 13 - k
        _ = keeper.read("source" + padded(String(n), 10, "0"), SourceRead.unsupported("none"), NOW)
    var health = keeper.health()
    assert_equal(len(health.sources), MAX_SOURCES)
    for i in range(len(health.sources)):
        assert_equal(health.sources[i].source, "source" + padded(String(i), 10, "0"))
    _ = dir^


# Proves a health whose records are at their widest carries all six, and that once twelve states with reasons at their bound crowd
# it, it carries fewer records, still at least one, within its encoded bound, and the first of the order. Catches a health past its
# bound of bytes once the states grow (the coordinator refuses it whole), or records dropped from the front of the order.
def test_the_health_carries_fewer_records_when_the_states_would_break_its_bound() raises:
    var dir = Scratch.new("sources-fit")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var records = List[HardwareEvent]()
    for n in range(MAX_EVENTS):
        records.append(full_event(UInt64(n + 1)))
    _ = keeper.read("fake", SourceRead.ok("m", records^), NOW)
    var full = keeper.health()
    assert_equal(len(full.events), MAX_EVENTS)
    within_bounds(full)
    for n in range(MAX_SOURCES):
        _ = keeper.read(padded(String(n), MAX_SOURCE, "0"), SourceRead.unreadable(repeat("r", MAX_SOURCE_REASON)), NOW)
    var crowded = keeper.health()
    assert_equal(len(crowded.sources), MAX_SOURCES)
    assert_true(len(crowded.events) < MAX_EVENTS, String(len(crowded.events)))
    assert_true(len(crowded.events) > 0)
    within_bounds(crowded)
    var all = ids(full)
    var left = ids(crowded)
    for i in range(len(left)):
        assert_equal(left[i], all[i], "the records left are the first of the order")
    _ = dir^


# Proves the helpers the tests hold a health to refuse what they should: a health past one of its bounds is named, a directory with no
# state file is said so, a path's parent is its directory (the root for a path directly under it), and a tree with a link and a
# directory is built as written. Catches a bound check that passes everything.
def test_the_helpers_refuse_a_health_past_its_bounds_and_plant_links_and_directories() raises:
    var dir = Scratch.new("health-states-helpers")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var health = keeper.health()
    within_bounds(health)
    health.boot_id = repeat("b", MAX_BOOT_ID + 1)
    var said = String()
    try:
        within_bounds(health)
    except e:
        said = String(e)
    assert_equal(said, "boot_id is 65, past its bound of 64")
    var none = Scratch.new("health-states-none")
    var refused = String()
    try:
        _ = on_file(none.path)
    except e:
        refused = String(e)
    assert_equal(refused, "no state file in " + none.path)
    assert_equal(parent_of("/a/b"), "/a")
    assert_equal(parent_of("/a"), "/")
    plant(dir.path, "# a tree\n\nd tree/dir\nl tree/link dir\nf tree/dir/file text\\nmore\n")
    assert_equal(read_text(join(dir.path, "tree/link/file")), "text\nmore")
    var unknown = String()
    try:
        plant(dir.path, "x tree/other")
    except e:
        unknown = String(e)
    assert_equal(unknown, "unknown entry x in the tree")
    _ = dir^
    _ = none^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
