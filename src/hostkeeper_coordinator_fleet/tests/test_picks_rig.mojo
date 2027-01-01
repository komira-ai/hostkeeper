# =============================================================================
# test_picks_rig.mojo -- the installers a daemon says and the entry picked for it, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of two rig tests of crates/hostkeeper-coordinator/src/picks_tests.rs: only_a_good_list_of_a_target_v1_daemon_is_kept
# and the proof that `target-v1` is acted on (`target_v1_is_acted_on`). The bounds of a list (a_list_is_read_only_within_its_bounds)
# are hostkeeper_decide's (test_picks.mojo).
#
# Not ported here: the_gate_the_plan_and_a_force_follow_the_pick (the groups package's test_picks_gate.mojo: its Mac, its force and its
# JSON route) and a_drift_is_kept_beside_the_list_and_a_bad_one_is_left_out
# (the drift is read by `Hosts.List` and `Hosts.Get`, H11). Not ported anywhere: picked_entries_compare_by_their_encoding (no Mojo
# test compares two picked entries by their encoding).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import HeartbeatRequest, ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import ServiceBeat, ServiceReply

from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import digest, id

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import (
    WEB,
    Rig,
    beat_of,
    heartbeat_request,
    runs,
    service_beat,
    web_rig,
)
from hostkeeper_coordinator_fleet.testing_calls import agent, ask_heard, set_targets

comptime ARCHIVE: StaticString = "hostkeeper-archive"


struct Said(Movable):
    """A heartbeat over gRPC that a daemon said."""

    var request: HeartbeatRequest

    def __init__(out self, var request: HeartbeatRequest):
        self.request = request^


def _said(installers: List[String], installer: Optional[String], features: List[String]) -> Said:
    """A heartbeat over gRPC of a daemon announcing `features` that lists `installers` and runs web from `installer`."""
    var services = List[ProtoServiceBeat]()
    services.append(service_beat(String(WEB), installer))
    return Said(heartbeat_request(features.copy(), installers.copy(), services^, Optional[UInt64]()))


def _target_v1() -> List[String]:
    var out = List[String]()
    out.append(String(TARGET_FEATURE))
    return out^


def _installers(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _mixed_x86() -> String:
    """Targets whose one list, linux-x86_64's, holds a `deb` and then an archive."""
    return String(
        '{"linux-x86_64":{"entries":[{"installer":"deb","digest":"',
        digest(1),
        '"},{"installer":"',
        String(ARCHIVE),
        '","digest":"',
        digest(2),
        '"}]}}',
    )


# Proves: the coordinator keeps the list a `target-v1` daemon said over gRPC, and the installer it named for web; a later list that
# breaks a rule leaves the one read before; a heartbeat from a daemon without `target-v1` is not read at all; and a host released as it
# retires is forgotten.
# Catches: a bad list that wipes the good one, or a list read from a daemon that does not take targets.
def test_only_a_good_list_of_a_target_v1_daemon_is_kept() raises:
    """Only a good list of a target-v1 daemon is kept."""
    var rig = web_rig()
    var d1 = id("d1")
    _ = rig.core.hear_installers(d1.copy(), _said(_installers(String(ARCHIVE), String("deb")), Optional[String](String("deb")), _target_v1()).request)
    var dup = _installers(String("deb"), String("deb"))
    _ = rig.core.hear_installers(d1.copy(), _said(dup, Optional[String](), _target_v1()).request)
    var old = _said(_installers(String("tarball"), String("deb")), Optional[String](), List[String]())
    _ = rig.core.hear_installers(d1.copy(), old.request)
    _ = rig.core.hear_installers(id("d2"), old.request)
    var state = rig.core.fleet_state()
    var listed = state.fleet.picks.listed(String("d1"))
    assert_true(Bool(listed))
    assert_equal(len(listed.value()), 2)
    assert_equal(listed.value()[0], String(ARCHIVE))
    assert_equal(listed.value()[1], "deb")
    assert_equal(state.fleet.picks.running(String("d1"), String(WEB)).value(), "deb")
    assert_false(Bool(state.fleet.picks.listed(String("d2"))))
    # A host released when it retires leaves no list behind.
    assert_true(state.fleet.release_if_final(d1.copy(), 2_000))
    assert_false(Bool(state.fleet.picks.listed(String("d1"))))


# Proves: target-v1 is acted on: the same daemon, running web from its `deb`, is ordered nothing without the feature, and the `deb`
# entry with the target once it announces it and lists `deb` over gRPC.
# Catches: target-v1 advertised and not acted on.
def test_target_v1_is_acted_on() raises:
    """Target-v1 is acted on."""
    var rig = web_rig(String("stages = [100]"))
    set_targets(rig, String(WEB), String("2.0"), _mixed_x86())
    var without = ask_heard(rig, String("d1"), String("daemon"), beat_of(List[String](), _running()))
    assert_true(without.reply == ServiceReply.nothing())
    assert_false(Bool(without.order))

    _ = rig.core.hear_installers(
        id("d2"), _said(_installers(String(ARCHIVE), String("deb")), Optional[String](String("deb")), _target_v1()).request
    )
    var features = agent()
    features.append(String(TARGET_FEATURE))
    var taking = ask_heard(rig, String("d2"), String("daemon"), beat_of(features, _running()))
    assert_true(Bool(taking.order))
    var order = taking.order.value().copy()
    assert_equal(order.kind, Order.UPDATE)
    assert_equal(order.digest, digest(1))
    assert_true(Bool(order.target))
    assert_equal(order.target.value().installer, "deb")


def _running() raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), String("1.0")))
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
