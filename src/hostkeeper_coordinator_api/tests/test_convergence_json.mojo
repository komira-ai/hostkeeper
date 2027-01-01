# =============================================================================
# test_convergence_json.mojo -- the convergence as JSON: the writer's key order and `GET /v1/convergence`'s answers for a service.
# =============================================================================
#
# Proves that convergence_json.mojo keeps what crates/hostkeeper-coordinator/src/http_tests.rs, http_tests/services.rs,
# http_tests/status.rs, http_tests/legacy.rs and status_service_tests.rs pin of the convergence read, below the router (the CI token, the
# query and the 405 are test_plain_routes': `convergence_answer` takes a service name and answers).
#
# Ports, under their Rust names: `the_convergence_reports_in_progress_converged_and_blocked`, `the_convergence_in_the_status_is_the_convergence_read`,
# `the_convergence_default_service_is_still_kbf` (the answers for kbf and `other`: that the bare path is kbf's is the route's),
# `the_convergence_is_read_per_service_with_a_query` (the per-service states, an unknown and an empty name),
# `without_a_legacy_service_a_convergence_read_needs_a_service` (the 200 for `other`, the 404 for an unmanaged `kbf`) and the convergence half of
# `the_kbf_status_and_convergence_bytes_are_unchanged` / `the_status_and_the_convergence_say_the_build_commit_and_keep_their_fields`.
# New: the writer's key order and its optional keys, which the Rust gets from serde and the recorded sequences (08, 13, 28) pin.
# Differences: the `halt` and `in_repair` keys are asserted through the writer on a convergence built by hand; the halted answer of sequence 08 is
# test_frozen_routes'.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_coordinator_fleet.converge_types import (
    Convergence,
    HaltNote,
    HostCounts,
    PickCounts,
    RoleCounts,
    State,
)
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
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, beat, digest, last, updating, version
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Heartbeat, Outcome, ServiceBeat, Version

from hostkeeper_coordinator_api.convergence_json import convergence_answer, convergence_json
from hostkeeper_coordinator_api.status_build import NoExtras, status_of
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.types import ApiResponse

comptime _OTHER = '[[service]]\nname = "other"\nroles = ["daemon"]\n'
comptime _FARM = 'stages = [100]\n[[service]]\nname = "other"\nroles = ["daemon"]\nbake_beats = 2\n[[service]]\nname = "third"\nroles = ["daemon"]\n'
comptime _LIMITS = '"min_up":{"storage":0,"frontend":0}'
comptime _STATE = '{"version":"2.0","min_up":{"storage":1,"frontend":1}}'
comptime _NOT_FOUND = '{"error":"not_found"}'


def _setup(services: String, legacy: Bool = True, with_kbf: Bool = True) -> RigSetup:
    var setup = RigSetup()
    setup.services_text = (String(KBF_ENTRY) + "\n" + services) if with_kbf else services.copy()
    if legacy:
        setup.legacy = Optional[String](String(LEGACY))
    return setup^


def _set(rig: ApiRig, service: String, body: String) raises:
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.api.coordinator.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.api.coordinator.core.waits.changed()


def _set_without_release(rig: ApiRig, service: String, body: String) raises:
    """Sets the desired state of `service` with no release kept, as the Rust test's `rig.set` does."""
    var wanted = StoreDesired.parse(body)
    _ = rig.api.coordinator.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept]())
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


def _read(mut rig: ApiRig, service: String) -> ApiResponse:
    return convergence_answer(rig.api, service)


def _json(response: ApiResponse) raises -> JsonValue:
    return parse_json_value(response.text())


def _state(mut rig: ApiRig, service: String) raises -> String:
    return _json(_read(rig, service)).get("state").as_string()


# ---- the writer -------------------------------------------------------------------------------------------------------


# Catches: a key moved, renamed or added among the bytes CI parses.
def test_a_bare_convergence_has_the_keys_the_clients_know() raises:
    """Proves: with no version, no counts and nothing named the writer gives exactly `{"desired":null,"quiet":true,"state":"in_progress","roles":[],"commit":"c0ffee"}`."""
    var bare = Convergence(True, State.IN_PROGRESS, String("c0ffee"))
    assert_equal(convergence_json(bare), '{"desired":null,"quiet":true,"state":"in_progress","roles":[],"commit":"c0ffee"}')


# Catches: an optional key written in another order, under another name, or a count of a role written with its fields reordered.
def test_every_optional_key_is_written_in_its_place() raises:
    """Proves: a halted convergence with roles, a halt, host counts, pick counts and hosts in repair is written desired, quiet, state, roles, halt, hosts, picks, in_repair, commit, each with its fields in the Rust order."""
    var full = Convergence(False, State.HALTED, String("abc"))
    full.desired = Optional[Version](version("2.0"))
    full.roles.append(RoleCounts(String("storage"), 1, 0, 1, 2))
    full.roles.append(RoleCounts(String("daemon"), 0, 3, 0, 0))
    full.halt = Optional[HaltNote](HaltNote(String("s1"), String("disk_tainted"), version("2.0")))
    full.hosts = Optional[HostCounts](HostCounts(1, 2, 3, 4, 5))
    var picks = PickCounts()
    picks.picked = 6
    picks.no_target = 7
    picks.no_build_for_host = 8
    picks.installer_dropped = 9
    picks.dropped.append(String("apt"))
    picks.dropped.append(String("dnf"))
    full.picks = Optional[PickCounts](picks^)
    full.in_repair.append(String("s2"))
    full.in_repair.append(String("s3"))
    assert_equal(
        convergence_json(full),
        String(
            '{"desired":"2.0","quiet":false,"state":"halted",',
            '"roles":[{"role":"storage","at_desired":1,"updating":0,"failed":1,"down":2},',
            '{"role":"daemon","at_desired":0,"updating":3,"failed":0,"down":0}],',
            '"halt":{"node_id":"s1","check":"disk_tainted","target":"2.0"},',
            '"hosts":{"missing":1,"absent":2,"excluded":3,"unmanaged":4,"deferred":5},',
            '"picks":{"picked":6,"no_target":7,"no_build_for_host":8,"installer_dropped":9,"dropped":["apt","dnf"]},',
            '"in_repair":["s2","s3"],"commit":"abc"}',
        ),
    )


# Catches: an empty `in_repair` written as `[]`, or a present key skipped, which would change the bytes kbf's clients compare.
def test_an_absent_optional_key_is_skipped_and_an_empty_in_repair_with_it() raises:
    """Proves: with only pick counts present the writer gives `picks` and no `halt`, `hosts` or `in_repair`, and the four states write as `converged`, `blocked`, `halted` and `in_progress`."""
    var c = Convergence(False, State.CONVERGED, String("abc"))
    c.desired = Optional[Version](version("2.0"))
    c.roles.append(RoleCounts(String("storage"), 1, 0, 0, 0))
    c.picks = Optional[PickCounts](PickCounts())
    assert_equal(
        convergence_json(c),
        String(
            '{"desired":"2.0","quiet":false,"state":"converged",',
            '"roles":[{"role":"storage","at_desired":1,"updating":0,"failed":0,"down":0}],',
            '"picks":{"picked":0,"no_target":0,"no_build_for_host":0,"installer_dropped":0,"dropped":[]},"commit":"abc"}',
        ),
    )
    var states = List[State]()
    states.append(State.CONVERGED)
    states.append(State.BLOCKED)
    states.append(State.HALTED)
    states.append(State.IN_PROGRESS)
    var words = List[String]()
    words.append("converged")
    words.append("blocked")
    words.append("halted")
    words.append("in_progress")
    for i in range(len(states)):
        var text = convergence_json(Convergence(True, states[i], String("c")))
        assert_equal(text, String('{"desired":null,"quiet":true,"state":"', words[i], '","roles":[],"commit":"c"}'))


# ---- the answers ------------------------------------------------------------------------------------------------------


# Catches: the bytes of an empty coordinator drifting, the commit left out, or a quiet flag that does not follow the coordinator's clock.
def test_the_status_and_the_convergence_say_the_build_commit_and_keep_their_fields() raises:
    """Proves: an empty coordinator answers kbf's convergence exactly `{"desired":null,"quiet":true,"state":"in_progress","roles":[],"commit":<its commit>}`; after a set of 2.0 `desired` is `"2.0"` and past the quiet period the answer is `{"desired":"2.0","quiet":false,"state":"in_progress","roles":[],"commit":<it>}`."""
    var rig = ApiRig(_setup(""))
    var commit = rig.api.coordinator.core.commit.copy()
    var empty = _read(rig, "kbf")
    assert_equal(empty.status, 200)
    assert_equal(empty.header("content-type").value(), "application/json")
    assert_equal(empty.text(), String('{"desired":null,"quiet":true,"state":"in_progress","roles":[],"commit":"', commit, '"}'))
    _set_without_release(rig, "kbf", _STATE)
    assert_equal(_json(_read(rig, "kbf")).get("desired").as_string(), "2.0")
    rig.at(2000)
    assert_equal(
        _read(rig, "kbf").text(),
        String('{"desired":"2.0","quiet":false,"state":"in_progress","roles":[],"commit":"', commit, '"}'),
    )
    var named = ApiRig(_setup(""))
    assert_true(_read(named, "kbf").text().endswith(String(',"commit":"', named.api.coordinator.core.commit, '"}')))


# Catches: the shape CI parses drifting, and the three states being misread from heartbeats: a farm mid-roll, a farm all at the version and a
# farm with a failed host read in_progress, converged and blocked, with the counts per role.
def test_the_convergence_reports_in_progress_converged_and_blocked() raises:
    """Proves: with st1 at 2.0 and st2 at 1.0 the answer is in_progress, desired 2.0, not quiet, with one storage at desired; once st2 and a frontend are at 2.0 it is converged; once st2 reports a failed update to 2.0 it is blocked with `roles[1]` storage failed 1."""
    var rig = ApiRig(_setup(""))
    _set(rig, "kbf", _STATE)
    rig.at(2000)
    _beat(rig, "st1", "storage", beat("2.0"))
    _beat(rig, "st2", "storage", beat("1.0"))
    var mid = _json(_read(rig, "kbf"))
    assert_equal(mid.get("state").as_string(), "in_progress")
    assert_equal(mid.get("desired").as_string(), "2.0")
    assert_false(mid.get("quiet").as_bool())
    assert_equal(
        mid.get("roles").serialize(),
        '[{"role":"storage","at_desired":1,"updating":0,"failed":0,"down":0}]',
    )
    _beat(rig, "st2", "storage", beat("2.0"))
    _beat(rig, "fe1", "frontend", beat("2.0"))
    assert_equal(_state(rig, "kbf"), "converged")
    _beat(rig, "st2", "storage", last(beat("1.0"), "2.0", Outcome.FAILED))
    var stuck = _json(_read(rig, "kbf"))
    assert_equal(stuck.get("state").as_string(), "blocked")
    var storage = stuck.get("roles").element_at(1)
    assert_equal(storage.get("role").as_string(), "storage")
    assert_equal(storage.get("failed").as_uint64(), UInt64(1))


# Catches: kbf's answer moving to another service's version, or a service read through another service's hosts.
def test_the_convergence_default_service_is_still_kbf() raises:
    """Proves: with `other` defined and wanting 3.0, kbf's answer says desired 2.0 and converged (its one host runs 2.0) and `other`'s says 3.0 and in_progress."""
    var rig = ApiRig(_setup(_OTHER))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    var running = beat("2.0")
    var list = List[ServiceBeat]()
    list.append(runs("other", "1.0"))
    running.services = Optional[List[ServiceBeat]](list^)
    _beat(rig, "d1", "daemon", running^)
    var kbf = _json(_read(rig, "kbf"))
    assert_equal(kbf.get("desired").as_string(), "2.0")
    assert_equal(kbf.get("state").as_string(), "converged")
    var other = _json(_read(rig, "other"))
    assert_equal(other.get("desired").as_string(), "3.0")
    assert_equal(other.get("state").as_string(), "in_progress")


# Catches: a name that is not a service answered with another service's state, an empty name taken for the legacy service, and an
# error body that says more than its code.
def test_the_convergence_is_read_per_service_with_a_query() raises:
    """Proves: kbf (2.0, its one host at 2.0) answers converged with its desired version and `other` (no desired state) answers in_progress with a null `desired`; the name `nope` and the empty name answer 404 `{"error":"not_found"}`."""
    var rig = ApiRig(_setup(_OTHER))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("2.0"))
    assert_equal(_state(rig, "kbf"), "converged")
    assert_equal(_json(_read(rig, "kbf")).get("desired").as_string(), "2.0")
    assert_equal(_state(rig, "other"), "in_progress")
    assert_true(_json(_read(rig, "other")).get("desired").is_null())
    for name in ["nope", ""]:
        var missing = _read(rig, String(name))
        assert_equal(missing.status, 404)
        assert_equal(missing.text(), String(_NOT_FOUND))
        assert_equal(missing.header("content-type").value(), "application/json")


# Catches: a coordinator with no legacy service that answers for a service it does not manage, or none for one it does.
def test_without_a_legacy_service_a_convergence_read_needs_a_service() raises:
    """Proves: with only `other` defined and no legacy service, the answer for `other` is 200 in_progress and for `kbf` 404 `{"error":"not_found"}`."""
    var rig = ApiRig(_setup(_OTHER, False, False))
    var other = _read(rig, "other")
    assert_equal(other.status, 200)
    assert_equal(_json(other).get("state").as_string(), "in_progress")
    var kbf = _read(rig, "kbf")
    assert_equal(kbf.status, 404)
    assert_equal(kbf.text(), String(_NOT_FOUND))


# Catches: a status that counts with another rule than the read does.
def test_the_convergence_in_the_status_is_the_convergence_read() raises:
    """Proves: for kbf, other and third of a farm with hosts at several versions, `convergence_json` of `per_service.<s>.convergence` of the status equals the text `convergence_answer` gives for `<s>`."""
    var rig = ApiRig(_setup(_FARM))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "s1", "storage", beat("2.0"))
    _beat(rig, "s2", "storage", updating(beat("1.0"), "2.0"))
    _beat(rig, "s3", "storage", beat("1.0"))
    var running = beat("2.0")
    var list = List[ServiceBeat]()
    list.append(runs("other", "3.0"))
    list.append(runs("third", "1.0"))
    running.services = Optional[List[ServiceBeat]](list^)
    _beat(rig, "d1", "daemon", running^)
    var extras = NoExtras()
    var status = status_of(rig.api, extras)
    var names = List[String]()
    names.append("kbf")
    names.append("other")
    names.append("third")
    for i in range(len(names)):
        var read = _read(rig, names[i])
        assert_equal(read.status, 200)
        assert_equal(convergence_json(status.per_service.get(names[i]).value().convergence), read.text(), names[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
