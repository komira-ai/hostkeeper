# =============================================================================
# test_host_reports.mojo -- the reports a coordinator holds of each host (host_reports.mojo, host_map.mojo, host_show.mojo): the map
# they are kept in, what `forget_host` forgets of a retired host, and what `show_reports` fills in of a host.
# =============================================================================
#
# Ports: the forgetting halves of `retiring_a_host_forgets_its_last_health` (grpc/tests/host_health.rs), of
# `a_retired_host_has_no_report` (serial_console_report_tests.rs) and of `a_released_host_has_its_probe_forgotten` and
# `a_released_host_has_its_state_forgotten`, with the retirement itself (groups' `retire_host`, whose caller calls `forget_host`) left to
# step H11, which wires it.
#
# New: all of it, since the Rust holds these reports in different structs and forgets them in the fleet's release:
# `a_map_keeps_its_hosts_in_the_order_of_their_ids`, `forgetting_a_host_forgets_every_report_of_it_and_no_other_hosts`,
# `a_host_is_shown_every_report_held_of_it`, `a_heartbeat_of_nothing_has_every_field_at_its_default`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent import FullDiskAccess, ProbeStep, RemoteLoginProbe, SerialConsoleReport
from hostkeeper_proto.host_health import HardwareEvent

from hostkeeper_coordinator_groups.testing_inventory import blank_host

from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.host_reports import HostReports, forget_host, show_reports
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat, ensure_heartbeat
from hostkeeper_coordinator_alerts.testing_hardware import health, host


# Proves: a map keeps its hosts in the order of their ids compared byte by byte (`B` sorts before `a`), puts over a host it holds,
# answers none for a host it does not, and forgets a host it holds (true) or not (false).
# Catches: an order by a language's collation and a put that adds a second entry for a host.
def test_a_map_keeps_its_hosts_in_the_order_of_their_ids() raises:
    var map = HostMap[Int]()
    assert_equal(len(map), 0)
    map.put("a", 1)
    map.put("B", 2)
    map.put("c", 3)
    map.put("a", 4)
    assert_equal(map.hosts(), ["B", "a", "c"])
    assert_equal(map.get("a").value(), 4)
    assert_true(not map.get("b"))
    assert_true(map.forget("a"))
    assert_true(not map.forget("a"))
    assert_true(not map.forget("zz"))
    assert_equal(map.hosts(), ["B", "c"])
    assert_equal(len(map), 2)


def _filled(name: String) raises -> HostReports:
    var reports = HostReports()
    reports.health.note(host(name), health(List[HardwareEvent]()))
    reports.serial_console.note(host(name), SerialConsoleReport("ttyS0", "applied", String()))
    reports.full_disk_access.note(host(name), FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_GRANTED))
    reports.remote_login_probes.note(host(name), RemoteLoginProbe(1, List[ProbeStep]()))
    return reports^


# Proves: forgetting a host forgets its health, its serial console report, its Full Disk Access state and its Remote Login probe, and
# what is held of another host stays.
# Catches: a retirement that leaves a report of a retired host in memory for good, so that a host that takes its id is shown it.
def test_forgetting_a_host_forgets_every_report_of_it_and_no_other_hosts() raises:
    var reports = _filled("s1")
    reports.health.note(host("s2"), health(List[HardwareEvent]()))
    reports.serial_console.note(host("s2"), SerialConsoleReport("ttyS0", "applied", String()))
    reports.full_disk_access.note(host("s2"), FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_GRANTED))
    reports.remote_login_probes.note(host("s2"), RemoteLoginProbe(1, List[ProbeStep]()))
    forget_host(reports, host("s1"))
    assert_true(not reports.health.last(host("s1")))
    assert_true(not reports.serial_console.report_of(host("s1")))
    assert_equal(len(reports.full_disk_access.states), 1)
    assert_true(not reports.remote_login_probes.of(host("s1")))
    assert_true(Bool(reports.health.last(host("s2"))))
    assert_true(Bool(reports.serial_console.report_of(host("s2"))))
    assert_equal(Int(reports.full_disk_access.of(host("s2")).value), FullDiskAccess.FULL_DISK_ACCESS_GRANTED)
    assert_true(Bool(reports.remote_login_probes.of(host("s2"))))
    forget_host(reports, host("s1"))
    assert_equal(reports.health.hosts(), ["s2"])


# Proves: a host is shown every report held of it (its serial console report and Remote Login probe in a heartbeat made for it, its
# Full Disk Access state), a host with none is left as it is, and a forgotten host is shown none.
# Catches: one of the reports left out of what the operator sees.
def test_a_host_is_shown_every_report_held_of_it() raises:
    var reports = _filled("s1")
    var shown = blank_host("s1")
    show_reports(reports, host("s1"), shown)
    assert_true(Bool(shown.heartbeat.value().serial_console))
    assert_true(Bool(shown.heartbeat.value().remote_login_probe))
    assert_equal(Int(shown.full_disk_access.value), FullDiskAccess.FULL_DISK_ACCESS_GRANTED)
    var other = blank_host("s2")
    show_reports(reports, host("s2"), other)
    assert_equal(encode_proto(other), encode_proto(blank_host("s2")))
    forget_host(reports, host("s1"))
    var gone = blank_host("s1")
    show_reports(reports, host("s1"), gone)
    assert_equal(encode_proto(gone), encode_proto(blank_host("s1")))


# Proves: a heartbeat of nothing has no report set, a host's made for it is that one, and making one for a host keeps the heartbeat it has.
# Catches: a heartbeat made with a field set that the operator would read as reported, and one that replaces the host's own.
def test_a_heartbeat_of_nothing_has_every_field_at_its_default() raises:
    var empty = empty_heartbeat()
    assert_true(not empty.serial_console)
    assert_true(not empty.remote_login_probe)
    assert_true(not empty.bmc)
    assert_equal(len(empty.installers), 0)
    var bare = blank_host("s1")
    ensure_heartbeat(bare)
    assert_equal(encode_proto(bare.heartbeat.value()), encode_proto(empty))
    bare.heartbeat.value().installers.append("pkg")
    ensure_heartbeat(bare)
    assert_equal(bare.heartbeat.value().installers, ["pkg"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
