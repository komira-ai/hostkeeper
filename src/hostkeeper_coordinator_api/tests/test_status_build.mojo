# =============================================================================
# test_status_build.mojo -- the status of the fleet as `status_of` builds it: every service with its hosts, the counts, the holds, the agents.
# =============================================================================
#
# Proves that status_build.mojo keeps what crates/hostkeeper-coordinator/src/status_service_tests.rs and the status tests of
# http_tests.rs, http_tests/status.rs, http_tests/legacy.rs and http_tests/extras.rs pin of the `Status` the routes and `Releases.Status` read.
#
# Ports, under their Rust names: `status_lists_every_service_with_its_hosts_up_count_slots_and_hold`,
# `an_order_for_another_service_is_shown_under_that_service_only`, `the_status_over_http_lists_the_hosts_of_every_service`,
# `the_status_shows_the_agent_a_heartbeat_names_and_the_legacy_one_otherwise`,
# `a_malformed_agent_is_dropped_and_counted_and_the_host_is_still_served` and `a_bad_optional_fact_is_answered_and_counted_by_name` (their
# status half: the facts a heartbeat dropped are counted by `Core.note_extras_dropped`, which the heartbeat route's tests call), the
# quiet half of `the_status_is_served_to_the_operator_token_only` (the token half is test_plain_routes' and test_bearer's), and the commit and
# empty halves of `the_status_and_the_convergence_say_the_build_commit_and_keep_their_fields`.
# In test_status_json (same Rust files): `the_kbf_status_keeps_its_bytes_and_only_gains_keys`, `the_status_keys_are_the_old_keys_plus_additions`.
# In test_convergence_json: `the_convergence_in_the_status_is_the_convergence_read`.
# Differences: the hosts are heard by the fleet's own `heartbeat_with_orders` over the rig's `Core` (the heartbeat route is test_heartbeat_route's), as the Rust
# tests call `heartbeat_native`; the farm's services are set with a release by `record_as`, not by a CI call; the reply of the heartbeat that orders
# `d2` to update `other` is read through the status (d2 holds the slot of `other`), which is what the Rust test asserts after the reply.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import heartbeat_request, runs, service_beat, who
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, beat, digest, updating, version
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Agent, AgentName, Heartbeat, ServiceBeat

from hostkeeper_coordinator_api.status_build import NoExtras, status_of
from hostkeeper_coordinator_api.status_types import ServiceHostStatus, Status
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup

comptime _SERVICES = 'stages = [100]\n[[service]]\nname = "other"\nroles = ["daemon"]\nbake_beats = 2\n[[service]]\nname = "third"\nroles = ["daemon"]\n'
comptime _OTHER = '[[service]]\nname = "other"\nroles = ["daemon"]\n'
comptime _LIMITS = '"min_up":{"storage":0,"frontend":0}'


def _setup(services: String, legacy: Bool = True) -> RigSetup:
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY) + "\n" + services
    if legacy:
        setup.legacy = Optional[String](String(LEGACY))
    return setup^


def _set(rig: ApiRig, service: String, body: String) raises:
    """Sets the desired state of `service` from `body` as CI would, with a release whose one platform lists the entry `apt`."""
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.api.coordinator.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.api.coordinator.core.waits.changed()


def _beat(rig: ApiRig, host: String, role: String, var b: Heartbeat) raises:
    """The coordinator hears `b` from the daemon `host` of `role`, which announces `target-v1` and lists `apt`."""
    var identity = who(host, role)
    var services = List[ProtoServiceBeat]()
    var named = rig.api.coordinator.core.services.names()
    for i in range(len(named)):
        services.append(service_beat(named[i], Optional[String](String("apt"))))
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    var installers = List[String]()
    installers.append(String("apt"))
    _ = rig.api.coordinator.core.hear_installers(
        identity.host_id.copy(), heartbeat_request(features^, installers^, services^, Optional[UInt64]())
    )
    b.agent_features.append(String(TARGET_FEATURE))
    var seams = NoSeams()
    _ = heartbeat_with_orders(rig.api.coordinator.core, seams, identity^, b^, TrustedRootSaid())


def _running(var b: Heartbeat, other: String, third: String = "") raises -> Heartbeat:
    """`b` carrying the beats of the services the host runs besides kbf."""
    var list = List[ServiceBeat]()
    if other != "":
        list.append(runs("other", other))
    if third != "":
        list.append(runs("third", third))
    b.services = Optional[List[ServiceBeat]](list^)
    return b^


def _farm() raises -> ApiRig:
    """kbf (one stage) wants 2.0 and `other` wants 3.0, `third` has no desired state; at second 2000 five kbf hosts and two daemons that also
    run `other` heartbeat: s1 storage at 2.0, s2 storage at 1.0 updating to 2.0, s3 storage at 1.0 behind with the one storage slot taken by
    s2, d1 daemon at 2.0 running `other` at 3.0 and `third` at 1.0, d2 daemon at 2.0 running `other` at 1.0."""
    var rig = ApiRig(_setup(_SERVICES))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "s1", "storage", beat("2.0"))
    _beat(rig, "s2", "storage", updating(beat("1.0"), "2.0"))
    _beat(rig, "s3", "storage", beat("1.0"))
    _beat(rig, "d1", "daemon", _running(beat("2.0"), "3.0", "1.0"))
    _beat(rig, "d2", "daemon", _running(beat("2.0"), "1.0"))
    return rig^


def _status(mut rig: ApiRig) raises -> Status:
    var extras = NoExtras()
    return status_of(rig.api, extras)


def _row(h: ServiceHostStatus, node: String, up: Bool, slot: Bool, hold: String) raises:
    """Asserts the row: node, up, holds_slot, and the hold (the empty text is no hold: the host would be ordered)."""
    assert_equal(h.host.node_id, node)
    assert_equal(h.host.up, up, String(node, " up"))
    assert_equal(h.host.holds_slot, slot, String(node, " slot"))
    if hold == "":
        assert_false(Bool(h.hold), String(node, " has a hold"))
    else:
        assert_equal(h.hold.value(), hold, String(node, " hold"))


# Catches: a service listed without its hosts, counts taken over another service's hosts, and a hold reason left out or taken for another
# service.
def test_status_lists_every_service_with_its_hosts_up_count_slots_and_hold() raises:
    """Proves: `per_service` names kbf, other and third in order; kbf lists d1, d2, s1, s2, s3 with (up, slot, hold) of the Rust test and counts 4 up and 1 slot; `other` lists d1 up and d2 baking with 2 up and in progress at 3.0; `third` lists d1 with no desired and no convergence version."""
    var rig = _farm()
    var status = _status(rig)
    assert_equal(len(status.per_service), 3)
    assert_equal(status.per_service.key_at(0), "kbf")
    assert_equal(status.per_service.key_at(1), "other")
    assert_equal(status.per_service.key_at(2), "third")
    var kbf = status.per_service.get("kbf").value().copy()
    assert_equal(len(kbf.hosts), 5)
    _row(kbf.hosts[0], "d1", True, False, "up_to_date")
    _row(kbf.hosts[1], "d2", True, False, "up_to_date")
    _row(kbf.hosts[2], "s1", True, False, "up_to_date")
    _row(kbf.hosts[3], "s2", False, True, "updating")
    _row(kbf.hosts[4], "s3", True, False, "no_slot")
    assert_equal(kbf.up, 4)
    assert_equal(kbf.slots_held, 1)
    var other = status.per_service.get("other").value().copy()
    assert_equal(len(other.hosts), 2)
    _row(other.hosts[0], "d1", True, False, "up_to_date")
    _row(other.hosts[1], "d2", True, False, "baking")
    assert_equal(other.up, 2)
    assert_equal(other.slots_held, 0)
    assert_equal(String(other.convergence.state.as_str()), "in_progress")
    assert_equal(other.convergence.desired.value().as_str(), "3.0")
    var third = status.per_service.get("third").value().copy()
    assert_equal(len(third.hosts), 1)
    _row(third.hosts[0], "d1", True, False, "no_desired")
    assert_equal(third.up, 1)
    assert_equal(third.slots_held, 0)
    assert_false(Bool(third.desired))
    assert_false(Bool(third.convergence.desired))


# Catches: the kbf service being used where the service named should be, so a host ordered to update `other` looks busy under kbf too.
def test_an_order_for_another_service_is_shown_under_that_service_only() raises:
    """Proves: once d1 has baked `other` (its second healthy beat at 3.0) d2 is ordered to update `other`: under `other` d2 holds a slot and is not up; under kbf and in the top-level host list it holds nothing and is up, and the top-level host has no `hold` (its type has none)."""
    var rig = _farm()
    _beat(rig, "d1", "daemon", _running(beat("2.0"), "3.0", "1.0"))
    _beat(rig, "d2", "daemon", _running(beat("2.0"), "1.0"))
    var status = _status(rig)
    var under_other = status.per_service.get("other").value().copy()
    var under_kbf = status.per_service.get("kbf").value().copy()
    var found_other = False
    for i in range(len(under_other.hosts)):
        if under_other.hosts[i].host.node_id == "d2":
            found_other = True
            assert_false(under_other.hosts[i].host.up)
            assert_true(under_other.hosts[i].host.holds_slot)
    assert_true(found_other)
    var found_kbf = False
    for i in range(len(under_kbf.hosts)):
        if under_kbf.hosts[i].host.node_id == "d2":
            found_kbf = True
            assert_true(under_kbf.hosts[i].host.up)
            assert_false(under_kbf.hosts[i].host.holds_slot)
    assert_true(found_kbf)
    var found_top = False
    for i in range(len(status.hosts)):
        if status.hosts[i].node_id == "d2":
            found_top = True
            assert_true(status.hosts[i].up)
            assert_false(status.hosts[i].holds_slot)
    assert_true(found_top)


# Catches: the hosts of a service missing from the answer, and a hold for the wrong service.
def test_the_status_over_http_lists_the_hosts_of_every_service() raises:
    """Proves: d1 ordered to update `other` is, under `other`, not up, holding a slot and with no hold; under kbf it is up, holds none and is `busy_elsewhere`; `other` counts 0 up and 1 slot; the top-level host list holds d1 up."""
    var rig = ApiRig(_setup(_OTHER))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "d1", "daemon", _running(beat("2.0"), "1.0"))
    var status = _status(rig)
    var other = status.per_service.get("other").value().copy()
    _row(other.hosts[0], "d1", False, True, "")
    assert_equal(other.up, 0)
    assert_equal(other.slots_held, 1)
    var kbf = status.per_service.get("kbf").value().copy()
    _row(kbf.hosts[0], "d1", True, False, "busy_elsewhere")
    assert_equal(len(status.hosts), 1)
    assert_true(status.hosts[0].up)
    assert_false(status.hosts[0].holds_slot)


# Catches: the agent of a host missing from the status: a heartbeat without `agent` shows `kbf-updater` and one with `agent` its name and
# version, in the host list and in the hosts of the service.
def test_the_status_shows_the_agent_a_heartbeat_names_and_the_legacy_one_otherwise() raises:
    """Proves: d1 (no agent) is `kbf-updater` with no version and d2 (agent `hostkeeper-updater` 0.3.1) shows both, in `hosts` and in the hosts of kbf."""
    var rig = ApiRig(_setup(""))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    var named = beat("1.0")
    named.agent = Optional[Agent](Agent(AgentName.parse("hostkeeper-updater").value().copy(), version("0.3.1")))
    _beat(rig, "d2", "daemon", named^)
    var status = _status(rig)
    var kbf = status.per_service.get("kbf").value().copy()
    for list in range(2):
        var agent_one = status.hosts[0].agent.copy()
        var agent_two = status.hosts[1].agent.copy()
        if list == 1:
            agent_one = kbf.hosts[0].host.agent.copy()
            agent_two = kbf.hosts[1].host.agent.copy()
        assert_equal(agent_one.name, "kbf-updater")
        assert_false(Bool(agent_one.version))
        assert_equal(agent_two.name, "hostkeeper-updater")
        assert_equal(agent_two.version.value(), "0.3.1")


# Catches: a malformed `agent` costing the host its place in the status, or a dropped fact that is not counted by its name.
def test_a_malformed_agent_is_dropped_and_counted_and_the_host_is_still_served() raises:
    """Proves: a host heard with no agent after its `agent` fact was dropped is `kbf-updater` in `hosts` and `extras_dropped` holds `agent` 1."""
    var rig = ApiRig(_setup(""))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    var facts = List[String]()
    facts.append("agent")
    _ = rig.api.coordinator.core.note_extras_dropped(who("d1", "daemon"), "the agent is not one", facts^)
    var status = _status(rig)
    assert_equal(status.hosts[0].agent.name, "kbf-updater")
    assert_equal(status.extras_dropped.get("agent").value(), UInt64(1))
    assert_equal(len(status.extras_dropped), 1)


# Catches: the reader's names not reaching the counter, and a good beat that counts something.
def test_a_bad_optional_fact_is_answered_and_counted_by_name() raises:
    """Proves: with nothing dropped `extras_dropped` is empty; after a drop of `step` and `commit` it is `commit` 1 and `step` 1, in name order."""
    var rig = ApiRig(_setup(""))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    assert_equal(len(_status(rig).extras_dropped), 0)
    var facts = List[String]()
    facts.append("step")
    facts.append("commit")
    _ = rig.api.coordinator.core.note_extras_dropped(who("d1", "daemon"), "bad optional facts", facts^)
    var status = _status(rig)
    assert_equal(len(status.extras_dropped), 2)
    assert_equal(status.extras_dropped.key_at(0), "commit")
    assert_equal(status.extras_dropped.get("commit").value(), UInt64(1))
    assert_equal(status.extras_dropped.key_at(1), "step")
    assert_equal(status.extras_dropped.get("step").value(), UInt64(1))


# Catches: a quiet flag that does not follow the clock the fleet reads, so a coordinator that has just started says it is not quiet.
def test_the_status_is_quiet_just_after_a_start_and_not_a_quiet_period_later() raises:
    """Proves: at the rig's start (clock 1000) `quiet` is true; at 1100 (the quiet period is 100 s) it is false."""
    var rig = ApiRig(_setup(""))
    assert_true(_status(rig).quiet)
    rig.at(1100)
    assert_false(_status(rig).quiet)


# Catches: a status that names no commit, a count of dropped services that is not zero when nothing was dropped, or an empty coordinator
# that lists a host or a service it does not have.
def test_the_status_names_the_build_commit_and_an_empty_coordinator_lists_nothing() raises:
    """Proves: an empty coordinator has no desired state, no service desired, no host, kbf alone in `per_service` with no host and no desired, nothing dropped, and `commit` is the coordinator's commit; a rig made with a commit names it."""
    var rig = ApiRig(_setup(""))
    var status = _status(rig)
    assert_false(Bool(status.desired))
    assert_equal(len(status.services), 0)
    assert_equal(len(status.hosts), 0)
    assert_equal(status.services_dropped, UInt64(0))
    assert_equal(len(status.extras_dropped), 0)
    assert_equal(len(status.per_service), 1)
    var kbf = status.per_service.get("kbf").value().copy()
    assert_equal(len(kbf.hosts), 0)
    assert_equal(kbf.up, 0)
    assert_equal(kbf.slots_held, 0)
    assert_false(Bool(kbf.desired))
    assert_equal(status.commit, rig.api.coordinator.core.commit)
    var setup = _setup("")
    setup.commit = String("0123456789ab")
    var named = ApiRig(setup^)
    assert_equal(_status(named).commit, "0123456789ab")


# Catches: hosts of a service listed in the top-level host list when there is no legacy service, or a desired state shown for none.
def test_without_a_legacy_service_the_status_lists_no_top_level_hosts() raises:
    """Proves: with no legacy service the top-level `desired` is none and `hosts` is empty, whatever has heartbeated, and kbf and `other` are still listed under `per_service`."""
    var rig = ApiRig(_setup(_OTHER, False))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "d1", "daemon", _running(beat("2.0"), "3.0"))
    var status = _status(rig)
    assert_false(Bool(status.desired))
    assert_equal(len(status.hosts), 0)
    assert_equal(len(status.per_service), 2)
    assert_true(status.services.contains("kbf"))


# Catches: a read of the fleet that leaves it locked, so the second read of a coordinator never answers.
def test_a_status_read_releases_the_fleet() raises:
    """Proves: new. Two reads one after the other give the same hosts, and a heartbeat between them is seen by the second."""
    var rig = _farm()
    assert_equal(len(_status(rig).hosts), 5)
    _beat(rig, "s4", "storage", beat("2.0"))
    assert_equal(len(_status(rig).hosts), 6)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
