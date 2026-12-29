# =============================================================================
# test_beat.mojo -- a heartbeat as the fleet's rows keep it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/beat_tests.rs
# (`a_heartbeat_is_kept_with_each_service_once_the_legacy_one_first`,
# `a_beat_counts_and_runs_by_its_health_and_its_clock_is_kept_whole`). The test builders of the Rust
# (`beat`, `entry`, `unhealthy`, `updating`) are the helpers of this file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_wire.identity import Identity
from hostkeeper_wire.names import HostId, Platform, RoleName
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import Health, Heartbeat, ServiceBeat

from hostkeeper_coordinator_store.beat import HostBeat, ServiceSaid, beat_counts


def _version(text: String) raises -> Version:
    try:
        return Version.parse(text)
    except e:
        raise Error("not a version: " + text)


def _who() raises -> Identity:
    var host: HostId
    var role: RoleName
    try:
        host = HostId.parse("host-1")
    except e:
        raise Error("not a host id")
    try:
        role = RoleName.parse("storage")
    except e:
        raise Error("not a role")
    return Identity(host^, role^)


def _beat(running: String) raises -> Heartbeat:
    """A healthy heartbeat of a host running `running`, not updating, with no update behind it."""
    return Heartbeat(Platform.LINUX_X86_64, _version(running), Health.HEALTHY)


def _entry(service: String, running: String) raises -> ServiceBeat:
    """The entry of `service` at `running` in a heartbeat's list: healthy, not updating."""
    return ServiceBeat(service, _version(running), Health.HEALTHY)


def _said(service: String, version: String, counts: Bool, runs: Bool) -> ServiceSaid:
    return ServiceSaid(service, version, counts, runs)


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves: a heartbeat is kept with its host and role as its certificate names them, its own clock, the heartbeat as the
# coordinator read it (it reads back as the same heartbeat), and each service once: the legacy top level first, then the list
# in its order, an entry of the list named as the legacy service left out.
# Catches: a row keyed by anything but the host, a beat stored in another shape than the one read, and a service named twice
# in one beat, which would make the statement's upsert of its bake touch one row twice and fail.
def test_a_heartbeat_is_kept_with_each_service_once_the_legacy_one_first() raises:
    var heartbeat = _beat("1.0")
    heartbeat.sent_unix = Optional[UInt64](1900000015)
    var listed = List[ServiceBeat]()
    listed.append(_entry("web", "2.0"))
    listed.append(_entry("legacy", "9.9"))
    listed.append(_entry("db", "3.0"))
    heartbeat.services = Optional[List[ServiceBeat]](listed^)
    var kept = HostBeat.of(_who(), heartbeat, Optional[String]("legacy"))
    assert_equal(kept.host_id, "host-1")
    assert_equal(kept.role, "storage")
    assert_equal(kept.sent_unix, 1900000015)
    var want = List[ServiceSaid]()
    want.append(_said("legacy", "1.0", True, True))
    want.append(_said("web", "2.0", True, True))
    want.append(_said("db", "3.0", True, True))
    assert_true(kept.services == want)
    var read = Heartbeat.parse_json(_text(kept.beat))
    assert_true(read == heartbeat)


# Proves: a beat counts toward a bake only when the service is healthy, not updating and not waiting for a promotion; it says
# the host runs the version unless the service is absent; with no legacy service the top level is no service; an agent that
# sends no clock is kept at 0, and a clock past what the column holds at its greatest.
# Catches: a bake counted on an unhealthy, updating or unpromoted beat, an order freed by an absent copy of its version, and a
# top level kept as a service when the coordinator names none.
def test_a_beat_counts_and_runs_by_its_health_and_its_clock_is_kept_whole() raises:
    var absent = _entry("absent", "4.0")
    absent.health = Health.ABSENT
    var pending = _entry("pending", "5.0")
    pending.promotion_pending = True
    var sick = _entry("sick", "6.0")
    sick.health = Health.UNHEALTHY
    var moving = _entry("moving", "7.0")
    moving.updating = Optional[Version](_version("7.1"))
    var heartbeat = _beat("1.0")
    var listed = List[ServiceBeat]()
    listed.append(absent^)
    listed.append(pending^)
    listed.append(sick^)
    listed.append(moving^)
    heartbeat.services = Optional[List[ServiceBeat]](listed^)
    var kept = HostBeat.of(_who(), heartbeat, Optional[String]())
    assert_equal(kept.sent_unix, 0)
    var want = List[ServiceSaid]()
    want.append(_said("absent", "4.0", False, False))
    want.append(_said("pending", "5.0", False, True))
    want.append(_said("sick", "6.0", False, True))
    want.append(_said("moving", "7.0", False, True))
    assert_true(kept.services == want)

    var top = _beat("1.0")
    top.health = Health.UNHEALTHY
    top.updating = Optional[Version](_version("1.1"))
    top.sent_unix = Optional[UInt64](UInt64.MAX)
    var topped = HostBeat.of(_who(), top, Optional[String]("legacy"))
    assert_equal(topped.sent_unix, Int64.MAX)
    var only = List[ServiceSaid]()
    only.append(_said("legacy", "1.0", False, True))
    assert_true(topped.services == only)
    assert_true(beat_counts(_beat("1.0")))
    assert_equal(String(only[0]), "ServiceSaid { service: legacy, version: 1.0, counts: False, runs: True }")
    assert_true(only[0] != _said("legacy", "1.0", True, True))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
