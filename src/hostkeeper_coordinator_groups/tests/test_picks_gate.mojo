# =============================================================================
# test_picks_gate.mojo -- the gate, the plan and a force follow the entry a host is picked, over the coordinator's own calls.
# =============================================================================
#
# The port of the_gate_the_plan_and_a_force_follow_the_pick of crates/hostkeeper-coordinator/src/picks_tests.rs, which asks the
# coordinator through heartbeats and `Releases.Force`: a daemon without `target-v1` is told nothing, whatever its release lists; a
# `target-v1` daemon picked its `deb` is told nothing on the JSON route, and is ordered the `deb` on the typed one at once after it
# declined it `installer_not_listed`; a Mac, whose platform has no list, is out of the plan; and a fleet-wide force orders the host
# picked an entry and skips the Mac as `no_target` and the old daemon as `no_build_for_host`. The pick itself is hostkeeper_decide's
# test_picks.mojo and the fleet package's test_picks_rig.mojo.
#
# Not ported: a_drift_is_kept_beside_the_list_and_a_bad_one_is_left_out (the drift is read by `Hosts.List` and `Hosts.Get`, H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import DeferredReport, Platform, ServiceBeat, ServiceReply, Token

from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import digest, id, version

from hostkeeper_coordinator_fleet.heartbeat import heartbeat, heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import beat_of, heartbeat_request, runs, service_beat, who
from hostkeeper_coordinator_fleet.testing_calls import agent
from hostkeeper_coordinator_groups.testing_assign import ask_typed, beat_on, serviced, set_targets
from hostkeeper_coordinator_groups.testing_farm import force_made, force_request

comptime ARCHIVE: StaticString = "hostkeeper-archive"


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


def _old_features() -> List[String]:
    """The features of a daemon before `target-v1`."""
    var out = List[String]()
    out.append(String("heartbeat-v2"))
    out.append(String("install-v1"))
    out.append(String("order-v1"))
    out.append(String("forced-v1"))
    return out^


def _target_v1() -> List[String]:
    """The features of a daemon of `target-v1` that reads order terms and takes installs."""
    var out = agent()
    out.append(String(TARGET_FEATURE))
    return out^


def _running() raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(String("web"), "1.0"))
    return out^


def _declined(why: String) raises -> List[ServiceBeat]:
    """What a host reports of web: it runs 1.0, and declined 2.0 for `why`."""
    var one = runs(String("web"), "1.0")
    one.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse(why).value().copy(), UInt64(0)))
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


# Proves, through the coordinator's own calls: a daemon without `target-v1` is told nothing, whatever its release lists; a
# `target-v1` daemon picked its `deb` is told nothing on the JSON route, and is ordered the `deb` on the typed one at once after it
# declined it `installer_not_listed` (a deferral that opens no wait); a Mac, whose platform has no list, is out of the plan; and
# `Releases.Force` orders the host picked an entry and skips the Mac as `no_target` and the old daemon as `no_build_for_host`.
# Catches: a native entry sent where no typed order can carry it, an `installer_not_listed` deferral that holds the host, a host
# picked nothing that takes a place in the plan, or a force of a version set with targets that misses the pick.
def test_the_gate_the_plan_and_a_force_follow_the_pick() raises:
    """The gate, the plan and a force follow the pick."""
    var world = serviced(String("stages = [100]"))
    set_targets(world, String("web"), String("2.0"), _mixed_x86())
    var mac = beat_on(Platform.DARWIN_ARM64, _running())
    assert_true(ask_typed(world, String("m1"), String("daemon"), mac^).reply == ServiceReply.nothing())
    var old = beat_of(_old_features(), _running())
    assert_true(ask_typed(world, String("d1"), String("daemon"), old^).reply == ServiceReply.nothing())

    var installers = List[String]()
    installers.append(String(ARCHIVE))
    installers.append(String("deb"))
    var services = List[ProtoServiceBeat]()
    services.append(service_beat(String("web"), Optional[String](String("deb"))))
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    _ = world.rig.c.core.hear_installers(id("d2"), heartbeat_request(features^, installers^, services^, Optional[UInt64]()))
    var json = beat_on(Platform.LINUX_X86_64, _running())
    json.agent_features = _target_v1()
    var seams = NoSeams()
    var answered = heartbeat(world.rig.c.core, seams, who("d2", "daemon"), json^)
    assert_true(answered.reply == ServiceReply.nothing())
    var deferred = beat_on(Platform.LINUX_X86_64, _declined("installer_not_listed"))
    deferred.agent_features = _target_v1()
    var typed = heartbeat_with_orders(world.rig.c.core, seams, who("d2", "daemon"), deferred^, TrustedRootSaid())
    assert_true(Bool(typed.order))
    assert_equal(typed.order.value().kind, Order.UPDATE)
    assert_true(Bool(typed.order.value().target))

    var forced = force_made(world, force_request(String("web"), String("2.0")))
    assert_equal(Int(forced.targeted), 1)
    var skipped = String()
    for i in range(len(forced.skipped)):
        skipped += String(forced.skipped[i].node_id, ":", forced.skipped[i].reason, ";")
    assert_equal(skipped, "d1:no_build_for_host;m1:no_target;")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
