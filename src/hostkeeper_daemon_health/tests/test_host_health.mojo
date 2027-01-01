# =============================================================================
# test_host_health.mojo -- the keeper over the state file: the clean-shutdown marker across an orderly stop, a kill and a restart,
# the records held across restarts until written, and the first read's history.
# =============================================================================
#
# The port of the first ten tests of crates/hostkeeper-daemon/tests/host_health.rs: a_first_start_writes_running_and_knows_no_clean_shutdown_before,
# an_orderly_stop_leaves_the_marker_and_the_next_boot_reads_it_clean, a_killed_daemon_leaves_no_marker_and_the_next_boot_reads_it_unclean,
# a_sigterm_of_a_restart_or_one_not_judged_leaves_running, a_restart_in_the_same_boot_keeps_what_its_first_start_found,
# an_unreadable_boot_id_reports_no_boot_and_keeps_the_last_one, held_records_survive_restarts_and_leave_only_when_written,
# the_first_read_of_a_source_marks_old_records_history, a_history_message_is_cut_to_its_bound and
# records_are_held_once_refused_without_an_id_and_cut_to_their_bounds. The rest of the file's tests are in test_host_health_file.mojo
# (the file moved aside, crashed, unwritable, of other releases; the bounds) and test_host_health_boot.mojo (the boot read, the boot
# before, the capacity).
#
# Not ported, two other Rust files of the keeper: crates/hostkeeper-daemon/tests/serve_health.rs (3 tests: the daemon's loops at
# SIGTERM and at its own update, step H18: a_sigterm_judges_the_marker_and_stops_the_loops,
# an_exit_for_the_daemons_own_update_leaves_running, a_sigterm_with_no_keeper_stops_the_loops) and
# crates/hostkeeper-daemon/tests/mac_health.rs (the Mac's panic reports, capacity programs and sources: test_mac_health_panics.mojo, test_mac_health_shutdown.mojo and
# test_mac_health_sources.mojo).
#
# Changes from the Rust: the keeper is `HealthKeeper[NotesLog, Says]` (a probe that says what the test says; a log into `Notes`); a
# daemon restart is a new `start` over the same scratch state directory (what dropping the keeper does in Rust leaves the file as it
# is); the two cases of the SIGTERM test are two calls of one helper; a health is compared by its fields, as the generated
# messages have no equality; `Queue::default().hold(...)` is caught into the `Refused` it raises.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent, HostHealth
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX, HISTORY_SECS
from hostkeeper_daemon_health.health_bounds import MAX_MESSAGE, MAX_RAW, MAX_SUBJECT
from hostkeeper_daemon_health.health_state import Marker, Queue, Refused
from hostkeeper_daemon_health.host_health import BootFacts
from hostkeeper_daemon_health.link_seam import HostHealthSource
from hostkeeper_daemon_health.shutdown_probe import GoingDown
from hostkeeper_daemon_health.testing_core import (
    CRITICAL,
    INFO,
    NOW,
    WARNING,
    boot,
    event,
    ids,
    joined,
    on_file,
    repeat,
    start,
    yes,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves the first start on a host writes the marker `running` with the boot and machine, and reports the boot with no clean
# shutdown before it and nothing held. Catches a first start reported as following a clean shutdown, or no file written at start.
def test_a_first_start_writes_running_and_knows_no_clean_shutdown_before() raises:
    var dir = Scratch.new("health-first")
    var log = Notes()
    var keeper = start(dir.path, boot("boot-1"), yes(), log)
    var file = on_file(dir.path)
    assert_true(file.marker == Marker.RUNNING)
    assert_equal(file.boot_id, "boot-1")
    assert_equal(file.machine_id, "m-1")
    assert_equal(file.boot_unix, UInt64(1795000000))
    var health = keeper.health()
    assert_equal(health.boot_id, "boot-1")
    assert_equal(health.boot_unix, UInt64(1795000000))
    assert_false(health.clean_previous_shutdown)
    assert_equal(len(health.events), 0)
    assert_false(Bool(health.baseline))
    assert_equal(len(health.sources), 0)
    assert_equal(len(health.filesystems), 0)
    assert_equal(len(log.lines()), 0)
    _ = dir^


# Proves an orderly stop (SIGTERM while the system goes down) writes `clean`, and the next boot reports its previous shutdown clean
# and writes `running` again. Catches the marker not written at an orderly stop, or not cleared at the next start, so a crash after
# it would read as clean.
def test_an_orderly_stop_leaves_the_marker_and_the_next_boot_reads_it_clean() raises:
    var dir = Scratch.new("health-orderly")
    var log = Notes()
    var keeper = start(dir.path, boot("boot-1"), yes(), log)
    assert_true(keeper.stopping() == yes())
    assert_true(on_file(dir.path).marker == Marker.CLEAN)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "the clean-shutdown marker is written: the system is stopping")
    var next = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_true(next.health().clean_previous_shutdown)
    assert_equal(next.health().boot_id, "boot-2")
    var file = on_file(dir.path)
    assert_true(file.marker == Marker.RUNNING)
    assert_true(file.previous_clean)
    _ = dir^


# Proves a daemon killed with no SIGTERM (a kill -9, a crash, a power loss) leaves `running`, and the next boot reports its previous
# shutdown unclean; so does a boot after a clean one, once the daemon of that boot was killed. Catches a marker left `clean` from an
# earlier boot, so a crash reads as a clean reboot.
def test_a_killed_daemon_leaves_no_marker_and_the_next_boot_reads_it_unclean() raises:
    var dir = Scratch.new("health-killed")
    var first = start(dir.path, boot("boot-1"), yes(), Notes())
    _ = first.stopping()
    var second = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_true(second.health().clean_previous_shutdown)
    assert_true(on_file(dir.path).marker == Marker.RUNNING)
    var third = start(dir.path, boot("boot-3"), yes(), Notes())
    assert_false(third.health().clean_previous_shutdown)
    _ = dir^


def _restart_leaves_running(name: String, probe: GoingDown, line: String) raises:
    """A SIGTERM answered by `probe` logs `line` and leaves `running`, and the next boot reads unclean."""
    var dir = Scratch.new(name)
    var log = Notes()
    var keeper = start(dir.path, boot("boot-1"), probe, log)
    assert_true(keeper.stopping() == probe)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], line)
    assert_true(on_file(dir.path).marker == Marker.RUNNING)
    var next = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_false(next.health().clean_previous_shutdown)
    _ = dir^


# Proves a SIGTERM while the system is not going down (a restart of the daemon or of its unit), or one the probe cannot judge, leaves
# `running`, logged; the next boot reads unclean. Catches every SIGTERM read as an orderly shutdown, so a later crash reads as clean.
def test_a_sigterm_of_a_restart_or_one_not_judged_leaves_running() raises:
    _restart_leaves_running(
        "health-restart-no",
        GoingDown.no("the system is running"),
        "the clean-shutdown marker is not written: the system is running",
    )
    _restart_leaves_running(
        "health-restart-unknown",
        GoingDown.unknown("systemctl did not run"),
        "error: the clean-shutdown marker is not written: systemctl did not run",
    )


# Proves a restart of the daemon in the same boot keeps what the boot's first start found, a clean shutdown before it or not,
# whatever marker the restart left. Catches a restart in the boot read as a new boot, so a clean reboot turns unclean (or the other
# way) once the daemon restarts.
def test_a_restart_in_the_same_boot_keeps_what_its_first_start_found() raises:
    var dir = Scratch.new("health-same-boot")
    var first = start(dir.path, boot("boot-1"), yes(), Notes())
    _ = first.stopping()
    var second = start(dir.path, boot("boot-2"), GoingDown.no("running"), Notes())
    _ = second.stopping()
    var third = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_true(third.health().clean_previous_shutdown)
    _ = third.stopping()
    var fourth = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_true(fourth.health().clean_previous_shutdown)
    _ = dir^


# Proves a boot id that cannot be read reports no boot and no clean shutdown, keeps the boot the file last named, and the start after
# it in that boot judges from the file as written. Catches an unreadable boot id written as the boot, or read as a new boot with a
# clean one before it.
def test_an_unreadable_boot_id_reports_no_boot_and_keeps_the_last_one() raises:
    var dir = Scratch.new("health-no-boot-id")
    var first = start(dir.path, boot("boot-1"), yes(), Notes())
    _ = first.stopping()
    var unread = BootFacts(Optional[String](), 1795000000, "m-1")
    var second = start(dir.path, unread^, yes(), Notes())
    var health = second.health()
    assert_equal(health.boot_id, "")
    assert_false(health.clean_previous_shutdown)
    assert_equal(on_file(dir.path).boot_id, "boot-1")
    _ = dir^


def _records() -> List[HardwareEvent]:
    var out = List[HardwareEvent]()
    out.append(event("i-old", INFO, NOW - 30, "sel"))
    out.append(event("w-new", WARNING, NOW - 10, "sel"))
    out.append(event("c-new", CRITICAL, NOW - 5, "sel"))
    out.append(event("c-old", CRITICAL, NOW - 20, "sel"))
    out.append(event("w-old", WARNING, NOW - 40, "sel"))
    out.append(event("i-new", INFO, NOW - 1, "sel"))
    out.append(event("i-mid", INFO, NOW - 15, "sel"))
    return out^


# Proves records held survive restarts of the daemon, are sent the most severe first, then the oldest, at most six a heartbeat, leave
# only when the coordinator names them written (the file written then), and an id written that is not held changes nothing. Catches
# held records lost at a restart, dropped before they are written, or sent in the wrong order.
def test_held_records_survive_restarts_and_leave_only_when_written() raises:
    var dir = Scratch.new("health-held")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    assert_equal(keeper.record("sel", "7@1", _records(), NOW), 7)
    var again = start(dir.path, boot("boot-1"), yes(), Notes())
    assert_equal(joined(ids(again.health())), "c-old,c-new,w-old,w-new,i-old,i-mid")
    var mark = again.mark("sel")
    assert_true(Bool(mark))
    assert_equal(mark.value(), "7@1")
    var named: List[String] = ["c-old", "w-old", "none"]
    again.written(named)
    var none: List[String] = ["none"]
    again.written(none)
    var third = start(dir.path, boot("boot-2"), yes(), Notes())
    assert_equal(joined(ids(third.health())), "c-new,w-new,i-old,i-mid,i-new")
    assert_false(Bool(third.mark("smart")))
    _ = dir^


def _by_id(health: HostHealth, id: String) raises -> HardwareEvent:
    for i in range(len(health.events)):
        if health.events[i].event_id == id:
            return health.events[i].copy()
    raise Error("no record " + id)


# Proves the first read of a source marks its records older than seven days history (`info`, the message prefixed), and nothing else:
# not a newer record, not one with no time, not one whose time added to the window passes the largest number, not an old record of a later read. Catches an old SEL or old panic reports raising alerts
# at a daemon's first run, or a real new fault demoted.
def test_the_first_read_of_a_source_marks_old_records_history() raises:
    var dir = Scratch.new("health-history")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var old = NOW - HISTORY_SECS - 1
    var edge = NOW - HISTORY_SECS
    var first = List[HardwareEvent]()
    first.append(event("old", CRITICAL, old, "sel"))
    first.append(event("edge", CRITICAL, edge, "sel"))
    first.append(event("timeless", CRITICAL, 0, "sel"))
    first.append(event("far-future", CRITICAL, UInt64(18446744073709551615), "sel"))
    _ = keeper.record("sel", "a", first, NOW)
    var later = List[HardwareEvent]()
    later.append(event("later-old", CRITICAL, old, "sel"))
    _ = keeper.record("sel", "b", later, NOW)
    var sent = keeper.health()
    var history = _by_id(sent, "old")
    assert_equal(history.severity.value, INFO)
    assert_equal(history.message, String(HISTORY_PREFIX) + "record old")
    var kept_ids: List[String] = ["edge", "timeless", "far-future", "later-old"]
    for i in range(len(kept_ids)):
        var kept = _by_id(sent, kept_ids[i])
        assert_equal(kept.severity.value, CRITICAL)
        assert_equal(kept.message, "record " + kept_ids[i])
    _ = dir^


# Proves a history record's message is cut to its bound at a character boundary. Catches a history prefix pushing a message past 120
# bytes, which the coordinator refuses with the whole health.
def test_a_history_message_is_cut_to_its_bound() raises:
    var dir = Scratch.new("health-history-cut")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var long = event("long", WARNING, 1, "sel")
    long.message = repeat("é", 60)
    var records = List[HardwareEvent]()
    records.append(long^)
    _ = keeper.record("sel", "", records, NOW)
    var message = keeper.health().events[0].message.copy()
    assert_true(message.startswith(HISTORY_PREFIX))
    assert_equal(message.byte_length(), MAX_MESSAGE - 1)
    _ = dir^


# Proves a record held twice is held once, a record whose `event_id` is empty or past 64 bytes is refused and logged, and each text is
# cut to its bound at a character boundary. Catches a record read twice sent twice, or a record past a bound held, which would make
# every later heartbeat's health refused whole.
def test_records_are_held_once_refused_without_an_id_and_cut_to_their_bounds() raises:
    var dir = Scratch.new("health-bounds")
    var log = Notes()
    var keeper = start(dir.path, boot("boot-1"), yes(), log)
    var big = event("big", WARNING, NOW, "sel")
    big.subject = repeat("ü", 20)
    big.raw = repeat("r", 300)
    var records = List[HardwareEvent]()
    records.append(big.copy())
    records.append(big^)
    records.append(event("", CRITICAL, NOW, "sel"))
    records.append(event(repeat("x", 65), CRITICAL, NOW, "sel"))
    assert_equal(keeper.record("sel", "", records, NOW), 1)
    var sent = keeper.health().events.copy()
    assert_equal(joined(ids(keeper.health())), "big")
    assert_equal(sent[0].subject, repeat("ü", MAX_SUBJECT // 2))
    assert_equal(sent[0].raw.byte_length(), MAX_RAW)
    var lines = log.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "error: a record of sel is not held: its event_id is 0 bytes, not 1 to 64")
    assert_equal(lines[1], "error: a record of sel is not held: its event_id is 65 bytes, not 1 to 64")
    var refused = Optional[Refused]()
    var queue = Queue()
    try:
        _ = queue.hold(event("", INFO, 0, "a"))
    except e:
        refused = Optional[Refused](e.copy())
    assert_true(Bool(refused))
    assert_true(refused.value() == Refused(0))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
