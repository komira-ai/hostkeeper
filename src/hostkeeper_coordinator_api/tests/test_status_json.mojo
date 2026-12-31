# =============================================================================
# test_status_json.mojo -- `GET /v1/status` as JSON: the exact bytes, the key order, the keys written only when there is something to say.
# =============================================================================
#
# Proves that status_json.mojo keeps what crates/hostkeeper-coordinator/src/status_service_tests.rs, http_tests.rs, http_tests/legacy.rs,
# http_tests/extras.rs and http_tests/services.rs pin of the bytes of the status, below the router (the operator token is test_bearer's and the
# 401 of the route test_plain_routes').
#
# Ports, under their Rust names: `the_kbf_status_keeps_its_bytes_and_only_gains_keys`, `the_status_keys_are_the_old_keys_plus_additions`,
# `the_status_and_the_convergence_say_the_build_commit_and_keep_their_fields` (the status half), and the JSON halves of
# `the_status_shows_the_agent_a_heartbeat_names_and_the_legacy_one_otherwise`, `a_bad_optional_fact_is_answered_and_counted_by_name`,
# `the_status_over_http_lists_the_hosts_of_every_service` and `the_kbf_status_and_convergence_bytes_are_unchanged` (its status half: the
# empty-coordinator bytes; the recorded sequence 13 is test_frozen_routes').
# New: `status_answer` is a 200 of `status_json` as `application/json`, and `groups`, `order`, `plan` and `unheard` (the fields the Rust
# skips) are never written.
# Differences: the hosts are heard by the fleet's `heartbeat_with_orders` over the rig's `Core`; the audit line `"action":"set_desired"` under `ops`
# is what the rig's `record_as` of a desired state with a release writes (the Rust's CI set).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import heartbeat_request, runs, service_beat, who
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, beat, digest, updating, version
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Agent, AgentName, Heartbeat, ServiceBeat

from hostkeeper_coordinator_api.status_build import NoExtras, status_of
from hostkeeper_coordinator_api.status_json import status_answer, status_json
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup

comptime _OTHER = '[[service]]\nname = "other"\nroles = ["daemon"]\n'
comptime _FARM = 'stages = [100]\n[[service]]\nname = "other"\nroles = ["daemon"]\nbake_beats = 2\n[[service]]\nname = "third"\nroles = ["daemon"]\n'
comptime _LIMITS = '"min_up":{"storage":0,"frontend":0}'
comptime _DESIRED = '{"version":"2.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},"min_up":{"storage":1,"frontend":0}}'


def _setup(services: String) -> RigSetup:
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY) + "\n" + services
    setup.legacy = Optional[String](String(LEGACY))
    return setup^


def _set(rig: ApiRig, service: String, body: String) raises:
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    # CI's set writes the audit entry of the set before it records the state; `record_as` alone writes none.
    var entry = AuditEntry.new("ci", "set_desired")
    entry.service = Optional[String](service.copy())
    entry.reason = Optional[String](String("set by CI"))
    var open = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = rig.api.coordinator.core.ops.land(open^, entry^)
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


def _text(mut rig: ApiRig) raises -> String:
    var extras = NoExtras()
    return status_json(status_of(rig.api, extras))


def _keys_of(value: JsonValue) raises -> List[String]:
    var out = List[String]()
    for i in range(value.num_members()):
        out.append(value.key_at(i))
    return out^


def _is(keys: List[String], *expected: String) -> Bool:
    if len(keys) != len(expected):
        return False
    for i in range(len(keys)):
        if keys[i] != String(expected[i]):
            return False
    return True


# Catches: an empty coordinator's bytes drifting: a key added, one named otherwise, the commit left out, a key written that has nothing to say.
def test_the_status_and_the_convergence_say_the_build_commit_and_keep_their_fields() raises:
    """Proves: an empty coordinator's status is exactly `{"desired":null,"services":{},"quiet":true,"services_dropped":0,"hosts":[],"per_service":{"kbf":{...}},"commit":<its commit>}` with no `ops`, no `extras_dropped` and no `server_certificate`, and the commit is the coordinator's."""
    var rig = ApiRig(_setup(""))
    var c = rig.api.coordinator.core.commit.copy()
    assert_equal(
        _text(rig),
        String(
            '{"desired":null,"services":{},"quiet":true,"services_dropped":0,"hosts":[],',
            '"per_service":{"kbf":{"desired":null,"roles":[],"hosts":[],"up":0,"slots_held":0,',
            '"convergence":{"desired":null,"quiet":true,"state":"in_progress","roles":[],"commit":"',
            c,
            '"}}},"commit":"',
            c,
            '"}',
        ),
    )


# Catches: a renamed, removed or moved old key, and a new key inserted among the old ones.
def test_the_kbf_status_keeps_its_bytes_and_only_gains_keys() raises:
    """Proves: with one storage host at 2.0 and kbf set to 2.0 the status starts with the old bytes up to kbf's `roles`, then `hosts` (with `hold`), `up`, `slots_held`, `convergence` (with `picks`), then `ops`, and ends with `,"commit":"<c>"}`; the `ops` holds the `set_desired` action."""
    var rig = ApiRig(_setup(""))
    _set(rig, "kbf", '{"version":"2.0","min_up":{"storage":1,"frontend":0}}')
    rig.at(2000)
    _beat(rig, "st1", "storage", beat("2.0"))
    var text = _text(rig)
    var c = rig.api.coordinator.core.commit.copy()
    var host = String(
        '{"node_id":"st1","agent":{"name":"kbf-updater"},"role":"storage","live":true,"up":true,"holds_slot":false,"silent_secs":0,',
        '"platform":"linux-x86_64","version":"2.0","health":"healthy","last_update":null,"updating":null,"agent_features":["target-v1"]',
    )
    var picks = '"picks":{"picked":1,"no_target":0,"no_build_for_host":0,"installer_dropped":0,"dropped":[]}'
    var convergence = String(
        '{"desired":"2.0","quiet":false,"state":"converged","roles":[{"role":"storage","at_desired":1,"updating":0,"failed":0,"down":0}],',
        picks,
        ',"commit":"',
        c,
        '"}',
    )
    var want = String(
        '{"desired":',
        _DESIRED,
        ',"services":{"kbf":',
        _DESIRED,
        '},"quiet":false,"services_dropped":0,"hosts":[',
        host,
        '}],"per_service":{"kbf":{"desired":',
        _DESIRED,
        ',"roles":[{"role":"storage","at_desired":1,"updating":0,"failed":0,"down":0}],"hosts":[',
        host,
        ',"hold":"up_to_date"}],"up":1,"slots_held":0,"convergence":',
        convergence,
        '}},"ops":',
    )
    assert_true(text.startswith(want), text)
    assert_true(text.endswith(String(',"commit":"', c, '"}')), text)
    assert_true('"action":"set_desired"' in text, text)


# Catches: a key renamed or dropped, whatever else is added; a key in another place than serde gave it; a skipped field written.
def test_the_status_keys_are_the_old_keys_plus_additions() raises:
    """Proves: the top keys are desired, services, quiet, services_dropped, hosts, per_service, ops, commit, in that order, with no `groups` and no `server_certificate`; kbf's keys are desired, roles, hosts, up, slots_held, convergence; a service host's keys end in `hold` and gain no `order`."""
    var rig = ApiRig(_setup(_FARM))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "s1", "storage", beat("2.0"))
    _beat(rig, "s2", "storage", updating(beat("1.0"), "2.0"))
    var status = parse_json_value(_text(rig))
    assert_true(
        _is(
            _keys_of(status),
            "desired",
            "services",
            "quiet",
            "services_dropped",
            "hosts",
            "per_service",
            "ops",
            "commit",
        )
    )
    var kbf = status.get("per_service").get("kbf")
    assert_true(_is(_keys_of(kbf), "desired", "roles", "hosts", "up", "slots_held", "convergence"))
    var s2 = kbf.get("hosts").element_at(1)
    assert_equal(s2.get("node_id").as_string(), "s2")
    var keys = _keys_of(s2)
    assert_equal(keys[len(keys) - 1], "hold")
    assert_false(s2.has("order"))
    assert_false(s2.has("held_on_bad_version"))
    assert_false(status.has("groups"))
    assert_false(status.get("hosts").element_at(0).has("hold"))


# Catches: the hold of a host that would be ordered left out, which would make `null` and "no key" the same thing.
def test_a_host_that_would_be_ordered_has_a_null_hold() raises:
    """Proves: d1 ordered to update `other` has `"hold":null` under `other` (the key is written), `"hold":"busy_elsewhere"` under kbf, and no `hold` in the top-level host list."""
    var rig = ApiRig(_setup(_OTHER))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    _set(rig, "other", String('{"version":"3.0",', _LIMITS, "}"))
    rig.at(2000)
    var running = beat("2.0")
    var list = List[ServiceBeat]()
    list.append(runs("other", "1.0"))
    running.services = Optional[List[ServiceBeat]](list^)
    _beat(rig, "d1", "daemon", running^)
    var status = parse_json_value(_text(rig))
    var other = status.get("per_service").get("other").get("hosts").element_at(0)
    assert_true(other.has("hold"))
    assert_true(other.get("hold").is_null())
    assert_false(other.get("up").as_bool())
    assert_true(other.get("holds_slot").as_bool())
    var kbf = status.get("per_service").get("kbf").get("hosts").element_at(0)
    assert_equal(kbf.get("hold").as_string(), "busy_elsewhere")
    assert_false(status.get("hosts").element_at(0).has("hold"))
    assert_equal(status.get("per_service").get("other").get("slots_held").as_uint64(), UInt64(1))


# Catches: the agent of a host missing from the status, or the version written for the legacy agent.
def test_the_status_shows_the_agent_a_heartbeat_names_and_the_legacy_one_otherwise() raises:
    """Proves: a host that named no agent is written `"agent":{"name":"kbf-updater"}` right after its `node_id`, and one that named `hostkeeper-updater` 0.3.1 `"agent":{"name":"hostkeeper-updater","version":"0.3.1"}`, in `hosts` and in the hosts of kbf."""
    var rig = ApiRig(_setup(""))
    _set(rig, "kbf", String('{"version":"2.0",', _LIMITS, "}"))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    var named = beat("1.0")
    named.agent = Optional[Agent](Agent(AgentName.parse("hostkeeper-updater").value().copy(), version("0.3.1")))
    _beat(rig, "d2", "daemon", named^)
    var text = _text(rig)
    var status = parse_json_value(text)
    for list in range(2):
        var hosts = status.get("hosts")
        if list == 1:
            hosts = status.get("per_service").get("kbf").get("hosts")
        assert_equal(hosts.element_at(0).get("agent").serialize(), '{"name":"kbf-updater"}')
        assert_equal(hosts.element_at(1).get("agent").serialize(), '{"name":"hostkeeper-updater","version":"0.3.1"}')
        assert_equal(_keys_of(hosts.element_at(0))[1], "agent")
    assert_true(text.find('"node_id":"d2","agent":{"name":"hostkeeper-updater","version":"0.3.1"},"role":"daemon"').or_else(-1) >= 0)


# Catches: the counter's names not reaching the status, and the key written when nothing was dropped.
def test_a_bad_optional_fact_is_answered_and_counted_by_name() raises:
    """Proves: with nothing dropped the status has no `extras_dropped` key; after a drop of `step` and `commit` it is `"extras_dropped":{"commit":1,"step":1}` between `services_dropped` and `hosts`."""
    var rig = ApiRig(_setup(""))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    assert_false(parse_json_value(_text(rig)).has("extras_dropped"))
    var facts = List[String]()
    facts.append("step")
    facts.append("commit")
    _ = rig.api.coordinator.core.note_extras_dropped(who("d1", "daemon"), "bad optional facts", facts^)
    var text = _text(rig)
    assert_true('"services_dropped":0,"extras_dropped":{"commit":1,"step":1},"hosts":[' in text, text)
    assert_true(_is(_keys_of(parse_json_value(text)), "desired", "services", "quiet", "services_dropped", "extras_dropped", "hosts", "per_service", "commit"))


# Catches: a status route that answers the bytes of another reading than the build, or a content type other than JSON.
def test_the_status_answer_is_the_json_of_the_status() raises:
    """Proves: new. `status_answer` is 200, `application/json`, and its body is the text `status_json` writes for the same coordinator."""
    var rig = ApiRig(_setup(""))
    rig.at(2000)
    _beat(rig, "d1", "daemon", beat("1.0"))
    var answer = status_answer(rig.api)
    assert_equal(answer.status, 200)
    assert_equal(answer.header("content-type").value(), "application/json")
    assert_equal(answer.text(), _text(rig))
    assert_true(answer.text().startswith('{"desired":'))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
