# =============================================================================
# test_observer.mojo -- the daemon's observer: what the daemon's status holds of how each installed service runs, that a status
# read never waits for a running step, which services have an input to observe, how an observation is told in the heartbeat, and
# the observer of a host.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/observer.rs, all five tests:
# status_reports_the_observation_and_the_installed_version_per_service, an_observation_never_waits_for_a_running_step,
# a_service_with_no_current_or_an_unreadable_manifest_is_not_observed,
# the_heartbeat_health_and_the_reason_say_what_the_observation_says and
# the_host_observer_answers_without_asking_the_host.
#
# Not ported: one assertion of an_observation_never_waits_for_a_running_step, `Arc::ptr_eq` of the daemon's observer and the rig's (the
# daemon holds the very observer of the rig): an observer here is a value whose copies share what they read, with no pointer to
# compare; that the daemon's status is read through the rig's observer is what the first assertions of the test show (the live
# service is read as live from the rig's service manager). Deviations from the Rust, all of the shape of the language: the
# services of a status are copied out of the list one by one; the recorded process id is a `UInt32`; a deadline is milliseconds
# (`status_deadline()` is one second to connect and one to read); the table of the heartbeat test is one call of `_row` per row.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional
from hostkeeper_hook import Step
from hostkeeper_observe.beat import beat_health
from hostkeeper_observe.limits import Digest, digest_of
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    Observation,
    RunUnitRestarts,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.ports import ActiveState, ExeStat
from hostkeeper_proto.agent import Health
from hostkeeper_steps._sys import unlink, write_private

from hostkeeper_daemon.adapters import MAIN_UNIT
from hostkeeper_daemon.observer import OwnService, host_observer, observe, service_health, service_input, status_deadline
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import BASE, d, own_version
from hostkeeper_daemon.testing_threads import spawn_order

comptime URL = "http://127.0.0.1:9301/healthz"
"""The health URL of the tests' services."""


# The digest the running executable of the tests' live service has.
def _running() -> Digest:
    return digest_of(7)


# `service` at `version` with one run unit, `<service>.service`, and `current` naming it; its manifest has the health URL `URL`
# when `health` is set.
def _installed(host: StdHost, service: String, version: String, health: Bool) raises:
    var unit = service + ".service"
    var text = manifest_text(service, version) + '\n[units]\nrun = ["' + unit + '"]\n'
    if health:
        text += '\n[health]\nurl = "' + String(URL) + '"\n'
    _ = host.rig.store.add(service, version, text)
    host.rig.store.seal(service, version, d())
    host.rig.store.link(service, "current", version)


def _stat() -> ExeStat:
    return ExeStat(UInt64(10), Int64(20), Int64(30))


# A `Live` observation with the recorded version `1.0.0`.
def _live(var version: VersionView, var health: HealthView) -> Observation:
    return _observation(ServiceState.live(), version^, health^)


def _observation(var state: ServiceState, var version: VersionView, var health: HealthView) -> Observation:
    return Observation(
        "web", state^, version^, health^, Optional[String]("1.0.0"), Optional[String](), List[RunUnitRestarts]()
    )


def _confirmed() -> VersionView:
    return VersionView.recorded("1.0.0", True)


def _unconfirmed() -> VersionView:
    return VersionView.recorded("1.0.0", False)


def _unhealthy(reason: UnhealthyReason) -> HealthView:
    return HealthView.unhealthy(reason)


def _unobserved(reason: UnobservedReason) -> ServiceState:
    return ServiceState.unobserved(reason, "why")


# One row of the table: the beat's health and version of `seen`, and its reason token.
def _row(seen: Observation, health: Int, version: Optional[String], reason: Optional[String], n: Int) raises:
    var what = "row " + String(n) + ": " + String(seen)
    var beat = beat_health(seen)
    assert_equal(beat[0].value, health, what)
    assert_true(same_optional(beat[1], version), what)
    assert_true(same_optional(seen.reason_token(), reason), what)


# Proves an observation is not dropped, read for the wrong service or left off the wire: two installed services, one live with a
# confirmed version and a healthy probe and one stopped, are each reported in the library's observation with its reason token and in
# the health the heartbeat reports; a service with no `current` has no observation and no health. Catches an observation dropped,
# read for the wrong service or left off the wire.
def test_status_reports_the_observation_and_the_installed_version_per_service() raises:
    var host = StdHost.new("observer-status")
    _installed(host, "live", "1.0.0", True)
    _installed(host, "stopped", "1.0.0", False)
    host.stage("bare", "1.0.0")
    host.rig.manager.set("live.service", ActiveState.ACTIVE, Optional[UInt32](UInt32(4242)))
    host.rig.process.set(UInt32(4242), UInt64(77), _stat(), _running())
    host.rig.expected.seal("live", "1.0.0", _running())
    host.rig.health.answer(String(URL), UInt16(200))
    host.rig.manager.set("stopped.service", ActiveState.INACTIVE, Optional[UInt32]())
    var daemon = host.daemon()

    var status = daemon.status()
    assert_equal(len(status.services), 3, "three services")
    var bare = status.services[0].copy()
    var live = status.services[1].copy()
    var stopped = status.services[2].copy()
    assert_equal(String(bare.service), "bare")
    assert_equal(String(live.service), "live")
    assert_equal(String(stopped.service), "stopped")
    assert_true(Bool(live.observation))
    assert_equal(
        live.observation.value(),
        Observation(
            "live",
            ServiceState.live(),
            VersionView.recorded("1.0.0", True),
            HealthView.healthy(),
            Optional[String]("1.0.0"),
            Optional[String](),
            List[RunUnitRestarts](),
        ),
    )
    assert_false(Bool(live.observation.value().reason_token()))
    assert_true(Bool(stopped.observation))
    assert_equal(
        stopped.observation.value(),
        Observation(
            "stopped",
            ServiceState.stopped(),
            VersionView.not_live(),
            HealthView.not_probed(),
            Optional[String]("1.0.0"),
            Optional[String](),
            List[RunUnitRestarts](),
        ),
    )
    assert_true(same_optional(stopped.observation.value().reason_token(), Optional[String]("stopped")))
    assert_false(Bool(bare.observation))

    var live_health = service_health(live)
    assert_true(Bool(live_health))
    assert_equal(live_health.value()[0].value, Health.HEALTH_HEALTHY)
    assert_true(same_optional(live_health.value()[1], Optional[String]("1.0.0")))
    var stopped_health = service_health(stopped)
    assert_true(Bool(stopped_health))
    assert_equal(stopped_health.value()[0].value, Health.HEALTH_UNHEALTHY)
    assert_true(same_optional(stopped_health.value()[1], Optional[String]("1.0.0")))
    assert_false(Bool(service_health(bare)))
    var requests = host.rig.health.requests()
    assert_equal(len(requests), 1)
    assert_equal(requests[0], URL)


# Proves an observation takes neither the service's lock nor the step lock: a step of `web` is held in `prepare` while an update
# runs, and `status` answers with the observation of the live service, the lock shown as held, before the step is released.
# Catches an observation that waits for a running step.
def test_an_observation_never_waits_for_a_running_step() raises:
    var host = StdHost.new("observer-unlocked")
    var units = List[String]()
    units.append("web.service")
    var run = List[String]()
    run.append("web.service")
    _ = host.rig.add_units("web", String(BASE), units, run, List[Tuple[String, String]]())
    host.rig.store.link("web", "current", String(BASE))
    host.add_staged("web", "2.0.0")
    host.rig.manager.set("web.service", ActiveState.ACTIVE, Optional[UInt32](UInt32(4242)))
    host.rig.process.set(UInt32(4242), UInt64(77), _stat(), _running())
    host.rig.expected.seal("web", String(BASE), _running())
    var gate = host.launcher.hold("web", Step.PREPARE)
    var daemon = host.daemon()
    var order = host.update("web", "2.0.0", 1)
    var running = spawn_order(daemon, order^)
    gate.entered(running)

    var status = daemon.status()
    assert_equal(len(status.services), 1, "one service")
    var web = status.services[0].copy()
    assert_true(web.locked and web.step_running())
    assert_true(Bool(web.observation))
    assert_equal(
        web.observation.value(),
        Observation(
            "web",
            ServiceState.live(),
            VersionView.recorded(String(BASE), True),
            HealthView.not_probed(),
            Optional[String](String(BASE)),
            Optional[String](),
            List[RunUnitRestarts](),
        ),
    )

    gate.release()
    var reply = running.result()
    assert_false(reply.kind == Reply.REFUSED, String(reply))
    _ = host.state  # the host's directory goes with its last use: keep it until here


# Proves a service is observed only when it can be: one with no `current`, one whose `current` names a version whose manifest does
# not load, and one whose manifest is gone have no input; one whose manifest loads has the version `current` names as its recorded
# version and the units and health URL of its manifest. Catches a service observed when it should not be.
def test_a_service_with_no_current_or_an_unreadable_manifest_is_not_observed() raises:
    var host = StdHost.new("observer-input")
    var packages = host.packages_dir.copy()
    var bin = binary_dir(host.state)
    var web = name("web")
    host.stage("web", "1.0.0")
    assert_false(Bool(service_input(packages, bin, own_version(), web)))
    assert_false(Bool(observe(host.rig.observer, packages, bin, own_version(), web)))

    host.link("web", "current", "1.0.0")
    var found = service_input(packages, bin, own_version(), web)
    assert_true(Bool(found))
    assert_equal(
        found.value(),
        ServiceInput(
            "web",
            Optional[Current](Current(List[String](), Optional[String]())),
            Optional[String]("1.0.0"),
        ),
    )

    _installed(host, "api", "1.0.0", True)
    var api = service_input(packages, bin, own_version(), name("api"))
    assert_true(Bool(api) and Bool(api.value().current))
    var wanted_run = List[String]()
    wanted_run.append("api.service")
    assert_equal(api.value().current.value(), Current(wanted_run^, Optional[String](String(URL))))

    var target = packages + "/web/1.0.0/target.json"
    unlink(target)
    write_private(target, String("{").as_bytes())
    assert_false(Bool(service_input(packages, bin, own_version(), web)))
    host.link("web", "current", "9.9.9")
    assert_false(Bool(service_input(packages, bin, own_version(), web)))


# Proves each state, version view and health view of an observation has the `Health` and the version the heartbeat carries (the
# recorded one, none for an absent service), and its reason token by the rules of `Observation.reason_token`. Catches an
# observation put in the wrong heartbeat field.
def test_the_heartbeat_health_and_the_reason_say_what_the_observation_says() raises:
    var mismatch = VersionView.mismatch("1.0.0", "another executable")
    var v = Optional[String]("1.0.0")
    var no_version = Optional[String]()
    var absent = Health.HEALTH_ABSENT
    var sick = Health.HEALTH_UNHEALTHY
    var well = Health.HEALTH_HEALTHY
    var none = Optional[String]()
    _row(
        _observation(ServiceState.absent(), VersionView.not_live(), HealthView.not_probed()),
        absent,
        no_version,
        Optional[String]("absent"),
        1,
    )
    _row(
        _observation(ServiceState.stopped(), VersionView.not_live(), HealthView.not_probed()),
        sick,
        v,
        Optional[String]("stopped"),
        2,
    )
    _row(
        _observation(ServiceState.transitioning(), VersionView.not_live(), HealthView.not_probed()),
        sick,
        v,
        Optional[String]("transitioning"),
        3,
    )
    _row(
        _observation(_unobserved(UnobservedReason.MANAGER_ERROR), VersionView.not_live(), HealthView.not_probed()),
        sick,
        v,
        Optional[String]("unobserved"),
        4,
    )
    _row(
        _observation(
            _unobserved(UnobservedReason.CHANGED_DURING_ROUND), VersionView.not_live(), HealthView.not_probed()
        ),
        sick,
        v,
        Optional[String]("unobserved"),
        5,
    )
    _row(
        _observation(ServiceState.unmonitored(), VersionView.not_live(), HealthView.healthy()),
        well,
        v,
        Optional[String]("unmonitored"),
        6,
    )
    _row(
        _observation(ServiceState.unmonitored(), VersionView.not_live(), _unhealthy(UnhealthyReason.UNREACHABLE)),
        sick,
        v,
        Optional[String]("unreachable"),
        7,
    )
    _row(_live(_confirmed(), HealthView.healthy()), well, v, none, 8)
    _row(_live(_unconfirmed(), HealthView.not_probed()), well, v, Optional[String]("version_unconfirmed"), 9)
    _row(_live(mismatch.copy(), HealthView.healthy()), sick, v, Optional[String]("version_mismatch"), 10)
    _row(
        _live(mismatch^, _unhealthy(UnhealthyReason.STATUS_NON_2XX)),
        sick,
        v,
        Optional[String]("version_mismatch"),
        11,
    )
    _row(
        _live(_confirmed(), _unhealthy(UnhealthyReason.STATUS_NON_2XX)),
        sick,
        v,
        Optional[String]("status_non_2xx"),
        12,
    )
    _row(
        _live(_confirmed(), _unhealthy(UnhealthyReason.UNREACHABLE)), sick, v, Optional[String]("unreachable"), 13
    )
    _row(_live(_confirmed(), _unhealthy(UnhealthyReason.REDIRECT)), sick, v, Optional[String]("redirect"), 14)
    _row(_live(_confirmed(), _unhealthy(UnhealthyReason.URL_INVALID)), sick, v, Optional[String]("url_invalid"), 15)
    _row(_live(VersionView.unknown(), HealthView.not_probed()), well, v, Optional[String]("version_unknown"), 16)
    var unrecorded = _live(VersionView.unknown(), HealthView.not_probed())
    unrecorded.recorded = Optional[String]()
    _row(unrecorded, well, no_version, Optional[String]("version_unknown"), 17)


# Proves the observer of a host does not read the host while it is made, and is wired to something: it is made from the packages
# directory, answers `absent` for a service with no `current` and `unmonitored` for one that runs no unit, asking the service
# manager, the processes and the health URL nothing; and a status read bounds each probe by one second to connect and one to read.
# Catches an observer of the host that reads the host while it is made, or is wired to nothing.
def test_the_host_observer_answers_without_asking_the_host() raises:
    var host = StdHost.new("host-observer")
    var observer = host_observer(
        host.packages_dir, own_version(), OwnService(String(MAIN_UNIT), binary_dir(host.state))
    )
    var quiet = Current(List[String](), Optional[String]())
    var no_current = ServiceInput("web", Optional[Current](), Optional[String]())
    var with_current = ServiceInput("web", Optional[Current](quiet^), Optional[String]())
    assert_true(observer.observe(no_current, status_deadline()).state == ServiceState.absent())
    assert_true(observer.observe(with_current, status_deadline()).state == ServiceState.unmonitored())
    assert_equal(Int(status_deadline().connect_ms), 1000)
    assert_equal(Int(status_deadline().read_ms), 1000)
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
