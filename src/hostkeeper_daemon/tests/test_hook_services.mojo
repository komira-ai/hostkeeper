# =============================================================================
# test_hook_services.mojo -- what the Linux kinds' `verify` reads of the services a host runs: each installed service's health as the
# heartbeat reports it, over the daemon's observer (here the rig's, reading fakes).
# =============================================================================
#
# The port of both tests of crates/hostkeeper-daemon/tests/maintenance_hook_services.rs (`HostServices` of
# maintenance_hook/linux.rs), over the rig of the daemon's tests: the packages directory of the rig's host, the rig's four fakes
# (service manager, process probe, health client, expected executable) behind its observer.
#
# Tests:
#   * test_each_installed_service_is_listed_with_its_heartbeat_health: every installed service with a `current` is listed in name
#     order with the health its heartbeat reports: the live service that passes its health check is healthy, the one whose unit is
#     stopped is unhealthy, and a service with no `current` is not observed and left out. Catches a check that reads health from
#     anything but the observer the heartbeat reports, or that judges a service the host does not run.
#   * test_no_packages_directory_is_no_service_and_an_unreadable_one_is_an_error: a host with no packages directory runs no service,
#     and a packages directory that cannot be read (a file is in its place) is the error "<packages>: <why>", never an empty list.
#     Catches an unreadable packages directory read as "no service", which passes a host whose services nobody looked at.
#
# Deviations from the Rust: the observer's four ports are type parameters of `HostServices` (the rig's fakes), and its error is a
# `String`; the rig's host is `StdHost`, which makes the version directories `installed` fills.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import digest_of
from hostkeeper_observe.ports import ActiveState, ExeStat
from hostkeeper_proto.agent import Health
from hostkeeper_steps._sys import list_names, write_private

from hostkeeper_daemon.hook_services import HostServices
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d, own_version
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime URL = "http://127.0.0.1:9301/healthz"
"""The health URL of the live service."""

comptime Services = HostServices[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The services of a host read through the rig's fakes."""


# `service` at `version` installed under the rig's packages directory and made `current`: its unit `<service>.service`, with `URL` as
# its health check when `health`.
def _installed(host: StdHost, service: String, version: String, health: Bool) raises:
    var unit = service + ".service"
    var text = manifest_text(service, version) + '\n[units]\nrun = ["' + unit + '"]\n'
    if health:
        text += '\n[health]\nurl = "' + String(URL) + '"\n'
    _ = host.rig.store.add(service, version, text)
    host.rig.store.seal(service, version, d())
    host.rig.store.link(service, "current", version)


# Proves every installed service with a `current` is listed in name order with the health its heartbeat reports: `live`, running
# with the sealed executable and answering its health URL, is healthy; `stopped`, whose unit is inactive, is unhealthy; `staged`, a
# version staged and never made `current`, is left out. Catches a check that reads health from anything but the observer the
# heartbeat reports, or that judges a service the host does not run.
def test_each_installed_service_is_listed_with_its_heartbeat_health() raises:
    var host = StdHost.new("hook-services-listed")
    _installed(host, "live", "1.0.0", True)
    _installed(host, "stopped", "1.0.0", False)
    host.stage("staged", "1.0.0")
    host.rig.manager.set("live.service", ActiveState.ACTIVE, Optional[UInt32](UInt32(4242)))
    host.rig.process.set(UInt32(4242), UInt64(77), ExeStat(UInt64(10), Int64(20), Int64(30)), digest_of(7))
    host.rig.expected.seal("live", "1.0.0", digest_of(7))
    host.rig.health.answer(String(URL), UInt16(200))
    host.rig.manager.set("stopped.service", ActiveState.INACTIVE, Optional[UInt32]())

    var services = Services(
        host.rig.packages_dir, binary_dir(host.rig.state), own_version(), host.rig.observer.copy()
    )
    var listed = services.services()
    assert_equal(len(listed), 2)
    assert_equal(listed[0][0], "live")
    assert_equal(listed[0][1].value, Health.HEALTH_HEALTHY)
    assert_equal(listed[1][0], "stopped")
    assert_equal(listed[1][1].value, Health.HEALTH_UNHEALTHY)
    _ = host.rig.state  # the host's directory goes with its last use: keep it until here
    _ = host.rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a host with no packages directory runs no service, and a packages directory that cannot be read is an error naming it:
# with a file where the directory should be, `services` raises "<packages>: <the error of listing it>" and returns no list. Catches an
# unreadable packages directory read as "no service", which passes a host whose services nobody looked at.
def test_no_packages_directory_is_no_service_and_an_unreadable_one_is_an_error() raises:
    var host = StdHost.new("hook-services-none")
    var scratch = Scratch.new("hook-services-none-dir")
    var packages = scratch.join("packages")
    var services = Services(packages, binary_dir(host.rig.state), own_version(), host.rig.observer.copy())
    assert_equal(len(services.services()), 0)

    write_private(packages, "not a directory".as_bytes())
    var why = String()
    try:
        _ = list_names(packages)
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0)
    var raised = False
    try:
        _ = services.services()
    except e:
        raised = True
        assert_equal(e, packages + ": " + why)
    assert_true(raised)
    _ = scratch.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = host.rig.state
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here
    _ = host.rig.state  # the scratch directory goes with the last use: keep it until here
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here
    _ = host.rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
