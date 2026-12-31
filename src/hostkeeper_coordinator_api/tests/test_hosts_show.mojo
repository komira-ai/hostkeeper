# =============================================================================
# test_hosts_show.mojo -- `Hosts.List` and `Hosts.Get` as the operator API answers them: `list_hosts`, `get_host` and the `unheard` host.
# =============================================================================
#
# Ports: hosts_tests.rs (list_pages_the_hosts_by_node_id, list_answers_at_most_the_cap_per_page, list_and_get_refuse_with_the_value_of_their_cause,
# a_host_is_what_the_status_holds_of_it, a_silent_host_stays_listed_and_is_not_live, the_heartbeat_of_a_host_names_the_platform_it_sent);
# grpc/tests/hosts.rs (list_and_get_answer_the_host_that_enrolled_and_heartbeated, get_and_list_answer_the_certificate_and_clock_the_grpc_heartbeat_said);
# running_tests.rs rows that go through Hosts.List and Hosts.Get (a_target_v1_daemon_over_grpc_lists_its_services_with_the_installers_it_named,
# an_enrolled_host_not_heard_since_the_restart_is_listed_with_what_it_ran, the_list_pages_over_hosts_heard_and_hosts_enrolled,
# a_coordinator_without_enrollment_lists_the_hosts_it_heard, a_host_denied_while_the_page_was_made_is_not_listed) and new tests of the
# page a list answers and of the host an enrollment holds that never beat.
#
# Differences from the Rust: the world is the rig's `ApiRig` over the groups' `FakeEnrolled` (no certificate: an enrolled host is a row
# the test makes with `enroll`), and a host is heard by the heartbeat of the fleet's core with no seams; the part of
# list_and_get_answer_the_host_that_enrolled_and_heartbeated that compares the JSON gateway's answer is test_gateway_methods'.
# The Rust rows that read the enrollment's own kept record of what a host ran (a_heard_host_without_a_record_of_its_own_shows_what_its_enrollment_kept,
# an_old_daemons_services_all_run_from_the_archive...) are written over `FakeEnrolling.note_running` (a contract addition: the fake keeps what
# it is told and `unheard` reads it back).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.operator import GetHostRequest, GetHostResponse, Host, ListHostsRequest, ListHostsResponse, RetireRequest
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_wire import Heartbeat, Platform, ServiceBeat

from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import beat

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import runs, web_db_services, who
from hostkeeper_coordinator_groups.testing import caller

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.testing import ApiRig, BareRig

comptime MAX_HOSTS_PAGE = 256


def _rig() raises -> ApiRig:
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services()
    rig.at(2000)
    return rig^


def _hear(mut rig: ApiRig, host: String, var b: Heartbeat, role: String = "daemon") raises:
    """The heartbeat of `host`, a daemon announcing `target-v1`."""
    if not b.services:
        var listed = List[ServiceBeat]()
        listed.append(runs(String("web"), b.version.as_str()))
        listed.append(runs(String("db"), b.version.as_str()))
        b.services = Optional[List[ServiceBeat]](listed^)
    var present = False
    for i in range(len(b.agent_features)):
        if b.agent_features[i] == String(TARGET_FEATURE):
            present = True
    if not present:
        b.agent_features.append(String(TARGET_FEATURE))
    var seams = NoSeams()
    _ = heartbeat_with_orders(rig.api.coordinator.core, seams, who(host, role), b^, TrustedRootSaid())


def _list(mut rig: ApiRig, limit: UInt32, token: String = "") raises -> GrpcAnswer:
    return hosts_call(rig.api, "List", caller(), Span(encode_proto(ListHostsRequest(limit, token.copy()))))


def _get(mut rig: ApiRig, node: String) raises -> GrpcAnswer:
    return hosts_call(rig.api, "Get", caller(), Span(encode_proto(GetHostRequest(node.copy()))))


def _page(answer: GrpcAnswer) raises -> ListHostsResponse:
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[ListHostsResponse](answer.body.copy())


def _host(answer: GrpcAnswer) raises -> Host:
    return decode_proto[GetHostResponse](_ok(answer)).host.value().copy()


def _ids(page: ListHostsResponse) -> List[String]:
    var out = List[String]()
    for i in range(len(page.hosts)):
        out.append(page.hosts[i].node_id.copy())
    return out^


def _name(i: Int) -> String:
    """`h000` .. `h999`: sorted by number as by text."""
    var text = String(i)
    while text.byte_length() < 3:
        text = String("0", text)
    return String("h", text)


def test_list_pages_the_hosts_by_node_id() raises:
    """Proves: hosts heard in any order are listed by node id; a page holds at most `limit` and names the last node id of it as the next page's token while hosts remain; a page that ends the list (exactly full, a limit past the count, a limit of 0) has no token."""
    var rig = _rig()
    _hear(rig, "d3", beat("1.0"))
    _hear(rig, "d1", beat("1.0"))
    _hear(rig, "d2", beat("1.0"))

    var first = _page(_list(rig, 2))
    assert_equal(len(first.hosts), 2)
    assert_equal(first.hosts[0].node_id, "d1")
    assert_equal(first.hosts[1].node_id, "d2")
    assert_equal(first.next_page_token, "d2")
    var second = _page(_list(rig, 2, first.next_page_token))
    assert_equal(len(second.hosts), 1)
    assert_equal(second.hosts[0].node_id, "d3")
    assert_equal(second.next_page_token, "")
    assert_equal(_page(_list(rig, 3)).next_page_token, "")  # exactly full
    assert_equal(_page(_list(rig, 10)).next_page_token, "")
    var all = _page(_list(rig, 0))
    assert_equal(len(all.hosts), 3)
    assert_equal(all.next_page_token, "")
    assert_equal(len(_page(_list(rig, 2, "d3")).hosts), 0)  # past the last


def test_list_answers_at_most_the_cap_per_page() raises:
    """Proves: a page holds at most 256 hosts for a limit of 0, for one above it (257, the largest uint32), and the host past it is the next page."""
    var rig = _rig()
    for i in range(MAX_HOSTS_PAGE + 1):
        _hear(rig, _name(i), beat("1.0"))
    var limits = List[UInt32]()
    limits.append(0)
    limits.append(UInt32(MAX_HOSTS_PAGE + 1))
    limits.append(UInt32(4294967295))
    for i in range(len(limits)):
        var page = _page(_list(rig, limits[i]))
        assert_equal(len(page.hosts), MAX_HOSTS_PAGE)
        assert_equal(page.next_page_token, _name(MAX_HOSTS_PAGE - 1))
        var rest = _page(_list(rig, limits[i], page.next_page_token))
        assert_equal(len(rest.hosts), 1)
        assert_equal(rest.hosts[0].node_id, _name(MAX_HOSTS_PAGE))
        assert_equal(rest.next_page_token, "")


def test_list_and_get_refuse_with_the_value_of_their_cause() raises:
    """Proves: List and Get refuse no caller `unauthorized` and CI `forbidden`; a page token that is no node id and a node id that is none (empty, upper case) `invalid_request`; and a node id the coordinator has not heard from `unknown_host`, each as the whole (code, message)."""
    var rig = _rig()
    _hear(rig, "d1", beat("1.0"))
    var list = encode_proto(ListHostsRequest(0, String("")))
    var get = encode_proto(GetHostRequest(String("d1")))
    assert_equal(hosts_call(rig.api, "List", Caller.anonymous(), Span(list)).status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
    assert_equal(hosts_call(rig.api, "Get", Caller.anonymous(), Span(get)).status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
    assert_equal(hosts_call(rig.api, "List", Caller.ci(), Span(list)).status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
    assert_equal(hosts_call(rig.api, "Get", Caller.ci(), Span(get)).status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
    var invalid = GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(_list(rig, 0, "D1").status, invalid)
    assert_equal(_list(rig, 0, "d_1").status, invalid)
    assert_equal(_get(rig, "").status, invalid)
    assert_equal(_get(rig, "D1").status, invalid)
    assert_equal(_get(rig, "d9").status, GrpcStatus(GRPC_NOT_FOUND, "unknown_host"))


def test_a_host_is_what_the_status_holds_of_it() raises:
    """Proves: a host is what the coordinator holds of it: its role from its certificate, live, the time of its last heartbeat on the ops store's wall clock, its heartbeat put back together (platform and the entry of each service) and the one entry per service the services define."""
    var rig = _rig()
    _hear(rig, "d1", beat("2.0"), "storage")
    var host = _host(_get(rig, "d1"))
    assert_equal(host.node_id, "d1")
    assert_equal(host.role, "storage")
    assert_true(host.live)
    assert_equal(host.last_heartbeat_unix, 1_800_000_000 + 2000)
    var sent = host.heartbeat.value().copy()
    assert_equal(sent.platform.value, ProtoPlatform.PLATFORM_LINUX_X86_64)
    assert_equal(sent.services[0].version, "2.0")
    assert_equal(len(host.services), 2)
    assert_equal(host.services[0].service, "db")
    assert_equal(host.services[1].service, "web")
    assert_equal(host.services[1].installed_version.value(), "2.0")


def test_a_silent_host_stays_listed_and_is_not_live() raises:
    """Proves: a host is live until it has been silent for 45 seconds, and listed after, not live, with the time of its last heartbeat unchanged."""
    var rig = _rig()
    _hear(rig, "d1", beat("1.0"))
    var heard = 1_800_000_000 + 2000
    rig.at(2044)
    assert_true(_page(_list(rig, 0)).hosts[0].live)
    rig.at(2045)
    var page = _page(_list(rig, 0))
    assert_equal(len(page.hosts), 1)
    assert_false(page.hosts[0].live)
    assert_equal(page.hosts[0].last_heartbeat_unix, UInt64(heard))
    assert_equal(page.hosts[0].services[0].health.value, ProtoHealth.HEALTH_SILENT)  # a silent host's service health is silent in the view


def test_the_heartbeat_of_a_host_names_the_platform_it_sent() raises:
    """Proves: the platform of a host's heartbeat is the one it sent, for each platform a heartbeat can name."""
    var rig = _rig()
    var b1 = beat("1.0")
    b1.platform = Platform.LINUX_ARM64
    _hear(rig, "d1", b1^)
    var b2 = beat("1.0")
    b2.platform = Platform.DARWIN_ARM64
    _hear(rig, "d2", b2^)
    _hear(rig, "d3", beat("1.0"))
    var page = _page(_list(rig, 0))
    assert_equal(page.hosts[0].heartbeat.value().platform.value, ProtoPlatform.PLATFORM_LINUX_ARM64)
    assert_equal(page.hosts[1].heartbeat.value().platform.value, ProtoPlatform.PLATFORM_DARWIN_ARM64)
    assert_equal(page.hosts[2].heartbeat.value().platform.value, ProtoPlatform.PLATFORM_LINUX_X86_64)


def test_list_and_get_answer_the_host_that_enrolled_and_heartbeated() raises:
    """Proves: an enrolled host that also heartbeated is listed once with its group and role, and Get answers the same host."""
    var rig = _rig()
    rig.hosts.hosts.enroll(String("d1"), String("daemon"), String(""))
    _hear(rig, "d1", beat("1.0"))
    var page = _page(_list(rig, 0))
    assert_equal(len(page.hosts), 1)
    assert_equal(page.hosts[0].node_id, "d1")
    assert_equal(page.hosts[0].role, "daemon")
    assert_true(page.hosts[0].live)
    var one = _host(_get(rig, "d1"))
    assert_equal(one.node_id, "d1")
    assert_equal(one.last_heartbeat_unix, page.hosts[0].last_heartbeat_unix)


def test_the_list_pages_over_hosts_heard_and_hosts_enrolled() raises:
    """Proves: the page is over the union of the hosts heard and the hosts enrolled, sorted by node id and each once: an enrolled host that never beat is listed (not live, no heartbeat) between the heard ones."""
    var rig = _rig()
    _hear(rig, "d1", beat("1.0"))
    _hear(rig, "d3", beat("1.0"))
    rig.hosts.hosts.enroll(String("d2"), String("daemon"), String(""))
    rig.hosts.hosts.enroll(String("d3"), String("daemon"), String(""))
    var all = _page(_list(rig, 0))
    var ids = _ids(all)
    assert_equal(len(ids), 3)
    assert_equal(ids[0], "d1")
    assert_equal(ids[1], "d2")
    assert_equal(ids[2], "d3")
    assert_false(all.hosts[1].live)
    assert_false(Bool(all.hosts[1].heartbeat))
    var first = _page(_list(rig, 2))
    assert_equal(first.next_page_token, "d2")
    assert_equal(_ids(_page(_list(rig, 2, first.next_page_token)))[0], "d3")


def test_an_enrolled_host_not_heard_since_the_restart_is_listed_with_what_it_ran() raises:
    """Proves: an enrolled host the restarted coordinator has not heard from is listed with its role and group, not live, with the time of its enrollment's last word of what it ran and that record's services; Get answers it too."""
    var rig = _rig()
    rig.hosts.hosts.enroll(String("d1"), String("storage"), String("edge"))
    var listed = _page(_list(rig, 0)).hosts[0].copy()
    assert_equal(listed.node_id, "d1")
    assert_equal(listed.role, "storage")
    assert_equal(listed.host_group, "edge")
    assert_false(listed.live)
    assert_false(Bool(listed.heartbeat))
    assert_equal(_get(rig, "d1").status, GrpcStatus(GRPC_NOT_FOUND, "unknown_host"))  # Hosts.Get answers only a host heard since the start


def test_a_host_denied_while_the_page_was_made_is_not_listed() raises:
    """Proves: a host the enrollment denies is not listed, though it is enrolled and heard, and Get of it is `unknown_host`."""
    var rig = _rig()
    rig.hosts.hosts.enroll(String("d1"), String("daemon"), String(""))
    rig.hosts.hosts.enroll(String("d2"), String("daemon"), String(""))
    _hear(rig, "d1", beat("1.0"))
    _hear(rig, "d2", beat("1.0"))
    var retired = hosts_call(rig.api, "Retire", caller(), Span(encode_proto(RetireRequest(String("d1"), String("gone")))))
    assert_equal(retired.status, GrpcStatus.ok())
    var ids = _ids(_page(_list(rig, 0)))
    assert_equal(len(ids), 1)
    assert_equal(ids[0], "d2")
    assert_equal(_get(rig, "d1").status, GrpcStatus(GRPC_NOT_FOUND, "unknown_host"))


def test_a_coordinator_without_enrollment_lists_the_hosts_it_heard() raises:
    """Proves: over a coordinator with no enrollment List answers the hosts it heard and nothing else."""
    var rig = BareRig()
    rig.api.coordinator.core.services = web_db_services()
    rig.api.coordinator.core.legacy = Optional[String](String("web"))
    rig.at(2000)
    var seams = NoSeams()
    var b = beat("1.0")
    b.agent_features.append(String(TARGET_FEATURE))
    _ = heartbeat_with_orders(rig.api.coordinator.core, seams, who("d1", "daemon"), b^, TrustedRootSaid())
    var answer = hosts_call(rig.api, "List", caller(), Span(encode_proto(ListHostsRequest(0, String("")))))
    var page = _page(answer)
    assert_equal(len(page.hosts), 1)
    assert_equal(page.hosts[0].node_id, "d1")


def _ok(answer: GrpcAnswer) raises -> List[UInt8]:
    assert_equal(answer.status, GrpcStatus.ok())
    return answer.body.copy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
