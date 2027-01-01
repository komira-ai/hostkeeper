# =============================================================================
# test_pick_counts.mojo -- how many hosts a release picks an entry for, and what a daemon says of its installers.
# =============================================================================
#
# New behaviour tests of `counts` and `Coordinator::hear_installers` of crates/hostkeeper-coordinator/src/picks.rs. The Rust
# crate tests them through a coordinator's status and its gRPC heartbeats (picks_tests.rs, picks_private_tests.rs, the status
# tests): the pick itself (`pick`, `skip`, `order_of`) and the list a daemon may say (`Heard::of`) are tested in
# hostkeeper_decide's test_picks.mojo, where they are ported; `show` is the gRPC report's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Health, Platform

from hostkeeper_decide.consts import HEARTBEAT_V2, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.picks_state import Heard, PickEntry, Release
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.testing import apt_entry, beat, desired, id, version

from hostkeeper_coordinator_fleet.pick_counts import hear_installers, pick_counts
from hostkeeper_coordinator_fleet.testing import heartbeat_request, service_beat


def _release() -> Release:
    """A release that lists one `apt` entry for Linux on x86_64 alone."""
    var release = Release()
    var entries = List[PickEntry]()
    entries.append(apt_entry(1))
    release.targets.put("linux-x86_64", entries^)
    return release^


def _hear(
    mut fleet: Fleet,
    name: String,
    platform: Platform,
    target: Bool,
    v2: Bool,
    listed: Optional[List[String]],
    running: Optional[String],
) raises:
    """Notes the node `name` of a daemon that announces what it is given, lists `listed` when it does, and runs `web` with
    `running` when it names one (and then has a record of `web`)."""
    var node = Node("daemon", platform, 1_000)
    if target:
        node.features.append(String(TARGET_FEATURE))
    if v2:
        node.features.append(String(HEARTBEAT_V2))
    var installers = SMap[String]()
    if running:
        node.announced.put("web", Health.HEALTHY)
        installers.put("web", running.value())
        fleet.record_named_in("web", id(name), "daemon", beat("1.0"), 1_000)
    fleet.note_node(id(name), node^)
    if listed:
        var heard = Heard.of(listed.value().copy(), installers^)
        fleet.picks.hear(name, heard.take())


def _apt() -> Optional[List[String]]:
    return Optional[List[String]](["apt"])


# Proves: the pick counts of a service are none while the version has no release kept, and otherwise count the hosts the release
# picks an entry for and those it picks none for by why (no list for the platform, no entry the daemon can install, the installer
# it runs dropped, which are named); a host the decision does not ask of (excluded, not listing every service it runs, one whose
# daemon's installers are not read) is in no count.
# Catches: a status that counts a host nothing is ordered to, or that counts for a version nothing was kept for.
def test_the_picks_of_a_release_are_counted_by_why_a_host_is_picked_none() raises:
    """The picks of a release are counted by why a host is picked none."""
    var def_ = ServiceDef("web", ["daemon"])
    var fleet = Fleet(0, QUIET_START)
    var want = desired("2.0", 0, 0)
    assert_false(Bool(pick_counts(def_, want, fleet)))
    fleet.picks.keep_one("web", version("2.0"), _release())
    _hear(fleet, "d1", Platform.LINUX_X86_64, True, True, _apt(), Optional[String]())
    _hear(fleet, "d2", Platform.DARWIN_ARM64, True, True, _apt(), Optional[String]())
    _hear(fleet, "d3", Platform.LINUX_X86_64, False, True, _apt(), Optional[String]())
    _hear(fleet, "d4", Platform.LINUX_X86_64, True, False, _apt(), Optional[String]("deb"))
    _hear(fleet, "d5", Platform.LINUX_X86_64, True, True, _apt(), Optional[String]())
    _hear(fleet, "d6", Platform.LINUX_X86_64, True, True, Optional[List[String]](), Optional[String]())
    _hear(fleet, "d7", Platform.LINUX_X86_64, True, False, _apt(), Optional[String]())
    var marks = Marks()
    _ = marks.excluded.add(pair_key("web", "d5"))
    fleet.set_marks(marks^)
    var found = pick_counts(def_, want, fleet)
    var counted = found.take()
    assert_equal(counted.picked, 1)
    assert_equal(counted.no_target, 1)
    assert_equal(counted.no_build_for_host, 1)
    assert_equal(counted.installer_dropped, 1)
    assert_equal(len(counted.dropped), 1)
    assert_equal(counted.dropped[0], "d4")


def _strings(a: String, b: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b.byte_length() > 0:
        out.append(b)
    return out^


# Proves: a heartbeat over gRPC from a daemon that announces `target-v1` replaces the installers it lists and the installer each
# service runs with; one from a daemon that does not announce it changes nothing and drops nothing.
# Catches: a daemon that never announced the feature changing what the picks read.
def test_a_daemon_that_announces_target_v1_is_heard_and_one_that_does_not_is_not() raises:
    """A daemon that announces target-v1 is heard, and one that does not is not."""
    var fleet = Fleet(0, QUIET_START)
    var services = List[ProtoServiceBeat]()
    services.append(service_beat("web", Optional[String]("apt")))
    services.append(service_beat("db", Optional[String]()))
    var request = heartbeat_request(_strings(String(TARGET_FEATURE)), _strings("apt", "deb"), services^, Optional[UInt64]())
    assert_false(hear_installers(fleet, id("d1"), request))
    assert_equal(len(fleet.picks.listed("d1").value()), 2)
    assert_equal(fleet.picks.running("d1", "web").value(), "apt")
    assert_false(Bool(fleet.picks.running("d1", "db")))
    var silent = heartbeat_request(_strings("other-v1"), _strings("snap"), List[ProtoServiceBeat](), Optional[UInt64]())
    assert_false(hear_installers(fleet, id("d1"), silent))
    assert_equal(fleet.picks.listed("d1").value()[0], "apt")


# Proves: a list that breaks a rule (more than the most installers, one twice, or a name that is not 1 to 32 bytes of `[a-z0-9-]`,
# listed or named by a service) is answered true so the caller notes the dropped fact, and the list read before it is kept.
# Catches: a bad list replacing the good one a daemon said before.
def test_a_list_that_breaks_a_rule_is_dropped_and_the_one_before_it_is_kept() raises:
    """A list that breaks a rule is dropped and the one before it is kept."""
    var fleet = Fleet(0, QUIET_START)
    var none = List[ProtoServiceBeat]()
    assert_false(hear_installers(fleet, id("d1"), heartbeat_request(_strings(String(TARGET_FEATURE)), _strings("apt"), none.copy(), Optional[UInt64]())))
    assert_true(hear_installers(fleet, id("d1"), heartbeat_request(_strings(String(TARGET_FEATURE)), _strings("apt", "apt"), none.copy(), Optional[UInt64]())))
    assert_true(hear_installers(fleet, id("d1"), heartbeat_request(_strings(String(TARGET_FEATURE)), _strings("Bad Name"), none.copy(), Optional[UInt64]())))
    var many = List[String]()
    for i in range(17):
        many.append("i" + String(i))
    assert_true(hear_installers(fleet, id("d1"), heartbeat_request(_strings(String(TARGET_FEATURE)), many^, none.copy(), Optional[UInt64]())))
    var named = List[ProtoServiceBeat]()
    named.append(service_beat("web", Optional[String]("not a name")))
    assert_true(hear_installers(fleet, id("d1"), heartbeat_request(_strings(String(TARGET_FEATURE)), _strings("apt"), named^, Optional[UInt64]())))
    assert_equal(len(fleet.picks.listed("d1").value()), 1)
    assert_equal(fleet.picks.listed("d1").value()[0], "apt")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
