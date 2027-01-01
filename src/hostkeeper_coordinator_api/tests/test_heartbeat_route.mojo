# =============================================================================
# test_heartbeat_route.mojo -- `POST /v1/heartbeat`, the frozen JSON route of the agents (`heartbeat_answer`), and the final report of a
# retiring host (`final_report`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/:
#
#   http_tests.rs            identity_is_taken_from_the_certificate_when_the_body_disagrees        -> the same name
#                            a_forged_or_unknown_certificate_role_is_refused                       -> the same name
#                            the_reply_never_carries_anything_but_a_version                        -> the same name
#                            a_malformed_heartbeat_is_a_bad_request                                -> the same name (the failing body stream
#                                                                                                  is the listener's: test_serve_http)
#                            a_v0_0_18_updater_and_deploy_farm_get_the_bytes_they_always_got       -> the same name (the `/v1/desired`
#                                                                                                  half is `test_frozen_routes`'s)
#   http_tests/extras.rs     a_bad_optional_fact_is_answered_and_counted_by_name                   -> the same name
#   http_tests/features.rs   an_agent_that_announced_nothing_gets_the_reply_alone,
#                            an_agent_that_announced_features_gets_the_supported_subset           -> the same names
#   enrollment/tests/heartbeat.rs
#                            a_denied_host_is_refused_at_handshake...  (the JSON half)             -> a_denied_host_is_refused_denied...
#                            a_farm_host_is_not_tracked_and_a_final_report_releases_only_a_final_host -> the same name
#                            a_host_is_released_only_when_no_update_or_order_of_it_is_in_flight    -> the same name, through `final_report`
#
# Not portable: `a_body_that_never_arrives_is_a_bad_request` (Rust paused clock and a stalled body stream): the request is read whole
# by the listener before the route sees it (`ReadRefused`, `test_serve_http`), so the route has no body to wait for; and
# `each_listener_serves_its_own_routes` (the 404/405 matrix) is `test_route`'s. The route matrix row that belongs here, the
# heartbeat route on the control surface, is `test_route`'s too.
#
# The route runs on the `BareRig` (no enrollment: every heartbeat is admitted, a farm-CA updater is identified from its SAN prefixes
# alone, decision 18), except where the test says it asks the deny rows of an enrollment (`ApiRig`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from json import parse_json_bytes

from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.testing import KBF_ENTRY, beat, digest, updating
from hostkeeper_wire.wire import MAX_HEARTBEAT_BYTES

from hostkeeper_coordinator_api.heartbeat_route import final_report, heartbeat_answer
from hostkeeper_coordinator_api.testing import ApiRig, BareRig, RigSetup
from hostkeeper_coordinator_api.types import ApiResponse, Peer, Surface

comptime BEAT = '{"platform":"linux-x86_64","version":"1.0","health":"healthy"}'
comptime GOLDEN_BEAT = '{"platform":"linux-x86_64","version":"0.0.18+gabcdefabcdef-2","health":"healthy","last_update":{"target":"0.0.18+gabcdefabcdef-2","outcome":"succeeded"},"updating":null}'
comptime NOTHING = '{"reply":"nothing"}'
comptime FORBIDDEN = '{"error":"forbidden"}'
comptime DENIED = '{"error":"denied"}'
comptime BAD_REQUEST = '{"error":"bad_request"}'


def _der(uris: List[String], dns: List[String]) raises -> List[UInt8]:
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names = uris.copy()
    template.dns_names = dns.copy()
    template.client_auth = True
    return certificate_self_sign(template, P256PrivateKey.generate())


def _peer(sans: List[String]) raises -> Peer:
    """The leaf of a self-signed client certificate with `sans` (`dns:` names are DNS names, the rest URIs), as a listener hands it over."""
    var uris = List[String]()
    var dns = List[String]()
    for i in range(len(sans)):
        if sans[i].startswith("dns:"):
            var name = String()
            var bytes = sans[i].as_bytes()
            for k in range(4, len(bytes)):
                name += chr(Int(bytes[k]))
            dns.append(name)
        else:
            uris.append(sans[i])
    return Peer(Optional[List[UInt8]](_der(uris, dns)), Optional[String]())


def _names(*sans: String) -> List[String]:
    var out = List[String]()
    for san in sans:
        out.append(san)
    return out^


def _updater(name: String, host_role: String) raises -> Peer:
    return _peer(_names("urn:kbf:role:updater", "urn:kbf:host-role:" + host_role, "dns:" + name))


def _setup() -> RigSetup:
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    return setup^


def _set_desired(mut rig: BareRig, text: String, n: Int = 1) raises:
    """CI sets kbf to `text` (a JSON desired state) with the release whose one platform lists the entry `apt` pinned by digest `n`."""
    var wanted = StoreDesired.parse(text)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(n), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.api.coordinator.core.desired.record_as(
        String("kbf"), wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^)
    )
    rig.api.coordinator.core.waits.changed()


def _post(mut rig: BareRig, peer: Peer, body: String) -> ApiResponse:
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), body, peer=peer.copy())
    return heartbeat_answer(rig.api, request^)


def _heard(rig: BareRig) -> Int:
    return len(rig.api.coordinator.core.fleet_state().fleet.node_ids())


def _heard_names(rig: BareRig) -> String:
    var ids = rig.api.coordinator.core.fleet_state().fleet.node_ids()
    var out = String()
    for i in range(len(ids)):
        if i > 0:
            out += ","
        out += ids[i].as_str()
    return out^


def test_identity_is_taken_from_the_certificate_when_the_body_disagrees() raises:
    """Proves: a body that claims another node id, role and host role is noted under what the certificate names, and the host the body names is not known."""
    var rig = BareRig(_setup())
    var lying = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy",'
        '"node_id":"frontend-1","role":"frontend","host_role":"frontend","host-role":"frontend"}'
    )
    var answer = _post(rig, _updater("real-host", "storage"), lying)
    assert_equal(answer.status, 200)
    assert_equal(_heard_names(rig), "real-host")


def test_a_forged_or_unknown_certificate_role_is_refused() raises:
    """Proves: a certificate that is no updater's (a storage node's, a frontend's, the coordinator's, an unknown role, a host with no host role or with two, no node id, bytes that are no certificate, no certificate at all) is told 403 `{"error":"forbidden"}` and the host is not noted."""
    var rig = BareRig(_setup())
    var cases = List[Peer]()
    cases.append(_peer(_names("urn:kbf:role:storage", "urn:kbf:host-role:storage", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:frontend", "urn:kbf:host-role:frontend", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:coordinator", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:root", "urn:kbf:host-role:storage", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:updater", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:updater", "urn:kbf:host-role:storage", "urn:kbf:host-role:daemon", "dns:h1")))
    cases.append(_peer(_names("urn:kbf:role:updater", "urn:kbf:host-role:storage")))
    cases.append(Peer(Optional[List[UInt8]](List[UInt8](String("not DER").as_bytes())), Optional[String]()))
    cases.append(Peer())
    for i in range(len(cases)):
        var answer = _post(rig, cases[i], String(BEAT))
        assert_equal(answer.status, 403, String("case ", i))
        assert_equal(answer.text(), FORBIDDEN, String("case ", i))
    assert_equal(_heard(rig), 0)


def test_the_reply_never_carries_anything_but_a_version() raises:
    """Proves: a host told nothing gets the one key `reply`, and a host behind the desired version is told nothing as well, since the JSON route carries no order."""
    var rig = BareRig(_setup())
    var d1 = _updater("d1", "daemon")
    var first = _post(rig, d1, String(BEAT))
    assert_equal(first.status, 200)
    assert_equal(first.text(), NOTHING)
    _set_desired(rig, '{"version":"2.0","min_up":{"storage":1,"frontend":1}}')
    rig.at(2000)
    var behind = _post(rig, d1, String(BEAT))
    assert_equal(behind.status, 200)
    assert_equal(behind.text(), NOTHING)
    var keys = parse_json_bytes(behind.body)
    assert_equal(keys.num_members(), 1)
    assert_equal(keys.key_at(0), "reply")


def test_a_malformed_heartbeat_is_a_bad_request() raises:
    """Proves: not JSON, JSON of another shape, a version the host-side rule refuses and a body over the cap are each 400 `{"error":"bad_request"}`, and no host is noted."""
    var rig = BareRig(_setup())
    var who_calls = _updater("d1", "daemon")
    var long = String('{"platform":"linux-x86_64","version":"1.0","health":"healthy","pad":"')
    for _ in range(MAX_HEARTBEAT_BYTES):
        long += "x"
    long += '"}'
    var bodies = List[String]()
    bodies.append(String("not json"))
    bodies.append(String("{}"))
    bodies.append(String('{"platform":"linux-x86_64","version":"-1","health":"healthy"}'))
    bodies.append(long^)
    for i in range(len(bodies)):
        var answer = _post(rig, who_calls, bodies[i])
        assert_equal(answer.status, 400, String("body ", i))
        assert_equal(answer.text(), BAD_REQUEST, String("body ", i))
    assert_equal(_heard(rig), 0)


def test_a_v0_0_18_updater_and_deploy_farm_get_the_bytes_they_always_got() raises:
    """Proves: a heartbeat of a v0.0.18 updater is read as it was written and the updater behind the desired version is answered exactly the bytes `{"reply":"nothing"}` with status 200, as is a current one."""
    var rig = BareRig(_setup())
    _set_desired(rig, '{"version":"0.0.19+g123456abcdef-1","min_up":{"storage":2,"frontend":1}}')
    rig.at(2000)
    var behind = _post(rig, _updater("d1", "daemon"), String(GOLDEN_BEAT))
    assert_equal(behind.status, 200)
    assert_equal(behind.text(), NOTHING)
    var current = String(GOLDEN_BEAT).replace("0.0.18+gabcdefabcdef-2", "0.0.19+g123456abcdef-1")
    var nothing = _post(rig, _updater("d2", "daemon"), current)
    assert_equal(nothing.status, 200)
    assert_equal(nothing.text(), NOTHING)
    assert_equal(behind.header("content-type").value(), "application/json")


def test_a_bad_optional_fact_is_answered_and_counted_by_name() raises:
    """Proves: a beat with a bad `step` and a bad `commit` is answered 200 and counts one for each by name, and a good beat counts nothing."""
    var rig = BareRig(_setup())
    rig.at(2000)
    var who_calls = _updater("d1", "daemon")
    var good = _post(rig, who_calls, String(BEAT))
    assert_equal(good.status, 200)
    assert_equal(rig.api.coordinator.core.extras_counts().__len__(), 0)
    var bad = _post(
        rig,
        who_calls,
        String(
            '{"platform":"linux-x86_64","version":"1.0","health":"healthy",'
            '"step":{"name":"verify"},"commit":"maybe"}'
        ),
    )
    assert_equal(bad.status, 200)
    assert_equal(rig.api.coordinator.core.extras_dropped("commit"), UInt64(1))
    assert_equal(rig.api.coordinator.core.extras_dropped("step"), UInt64(1))
    assert_equal(rig.api.coordinator.core.extras_counts().__len__(), 2)


def test_an_agent_that_announced_nothing_gets_the_reply_alone() raises:
    """Proves: an agent that announced no features is answered `{"reply":"nothing"}` with no `features` key, whether up to date or behind."""
    var rig = BareRig(_setup())
    rig.at(2000)
    var up_to_date = _post(rig, _updater("d1", "daemon"), String('{"platform":"linux-x86_64","version":"2.0","health":"healthy"}'))
    assert_equal(up_to_date.text(), NOTHING)
    var behind = _post(rig, _updater("d2", "daemon"), String(BEAT))
    assert_equal(behind.text(), NOTHING)


def test_an_agent_that_announced_features_gets_the_supported_subset() raises:
    """Proves: an agent that announced features is answered the ones the coordinator advertises, in its order, and an agent that announced only unknown ones is answered an empty `features` list."""
    var rig = BareRig(_setup())
    rig.at(2000)
    var who_calls = _updater("d1", "daemon")
    var both = _post(
        rig,
        who_calls,
        String(
            '{"platform":"linux-x86_64","version":"2.0","health":"healthy",'
            '"agent_features":["halt-v1","unknown-v9","deferred-v1"]}'
        ),
    )
    assert_equal(both.text(), '{"reply":"nothing","features":["deferred-v1","halt-v1"]}')
    var unknown = _post(
        rig,
        who_calls,
        String('{"platform":"linux-x86_64","version":"2.0","health":"healthy","agent_features":["unknown-v9"]}'),
    )
    assert_equal(unknown.text(), '{"reply":"nothing","features":[]}')


def test_a_denied_host_is_refused_denied_and_a_retiring_one_is_heard_for_its_final_report() raises:
    """Proves: with an enrollment, a farm-CA updater whose host id has a deny row is refused 403 `{"error":"denied"}` (the deny rows are read by host id for any identity), a retiring one is heard for its final report first (the fleet notes it) and still refused, a final denial is refused, and another host is answered."""
    var rig = ApiRig(_setup())
    rig.hosts.hosts.enroll("d1", "daemon", "")
    var d1 = _updater("d1", "daemon")
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), String(BEAT), peer=d1.copy())
    assert_equal(heartbeat_answer(rig.api, request.copy()).status, 200)

    assert_true(rig.hosts.hosts.deny_host("d1"))
    assert_true(rig.hosts.hosts.is_retiring("d1"))
    var retiring = heartbeat_answer(rig.api, request.copy())
    assert_equal(retiring.status, 403)
    assert_equal(retiring.text(), DENIED)
    assert_true(rig.hosts.hosts.is_denied("d1"))

    rig.hosts.hosts.retire("d1")
    assert_false(rig.hosts.hosts.is_retiring("d1"))
    var final = heartbeat_answer(rig.api, request.copy())
    assert_equal(final.status, 403)
    assert_equal(final.text(), DENIED)

    var other = rig.request(
        "POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), String(BEAT), peer=_updater("d2", "daemon")
    )
    assert_equal(heartbeat_answer(rig.api, other^).status, 200)


def test_a_farm_host_is_not_tracked_and_a_final_report_releases_only_a_final_host() raises:
    """Proves: the final report of a host whose update is still running releases nothing (False), and the final report of one whose update ended releases it (True), for a farm-CA host with no enrollment."""
    var rig = BareRig(_setup())
    rig.at(2000)
    var farm_host = who("d1", "storage")
    assert_false(final_report(rig.api, farm_host.copy(), updating(beat("1.0"), "2.0")))
    assert_true(final_report(rig.api, farm_host.copy(), beat("2.0")))


def test_a_host_is_released_only_when_no_update_or_order_of_it_is_in_flight() raises:
    """Proves: a final report keeps the host while it is updating or its promotion is pending, releases it once both ended, and forgets that host alone: another host heard before it is kept."""
    var rig = BareRig(_setup())
    rig.at(2000)
    assert_equal(_post(rig, _updater("s2", "storage"), String(BEAT)).status, 200)
    var s1 = who("s1", "storage")
    assert_false(final_report(rig.api, s1.copy(), updating(beat("1.0"), "2.0")), "updating")
    var promoting = beat("2.0")
    promoting.promotion_pending = True
    assert_false(final_report(rig.api, s1.copy(), promoting^), "its promotion is pending")
    assert_true(_heard_names(rig).find("s1").or_else(-1) >= 0)
    assert_true(final_report(rig.api, s1.copy(), beat("2.0")), "nothing in flight")
    assert_equal(_heard_names(rig), "s2")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
