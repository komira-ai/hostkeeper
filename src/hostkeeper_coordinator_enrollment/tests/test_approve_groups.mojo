# =============================================================================
# test_approve_groups.mojo -- `Enrollment.Approve` by host group (docs/design/hostgroups.md sections 1.2 and 7.2): the
# group an approval names places its host, the refusals of a coordinator that holds groups and of one that holds none, a
# `replace` that must keep the group of the host it takes over, and an approval that names no group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/approve_groups.rs (`an_approval_naming_a_host_group_places_the_
# host_in_it`, `a_role_is_read_as_the_group_and_an_equal_role_is_accepted`, `each_approval_a_group_coordinator_cannot_
# place_is_refused_and_audited`, `a_replace_naming_another_group_is_refused_and_naming_the_same_keeps_it`, `a_coordinator_
# holding_no_group_refuses_a_host_group_and_approves_by_role`) and approve_ungrouped.rs (`an_approval_naming_no_group_
# enrolls_the_host_in_none`, `an_approval_with_no_reason_is_audited_with_the_approver_and_the_group`, `a_replace_naming_no_
# group_keeps_the_hosts_group`). The groups a coordinator holds are the `held` argument of `approve`.
#
# Not ported (they need the Coordinator, step H9, or the operator services, step H11):
# - approve_groups.rs `without_enrollment_only_a_group_not_held_is_unknown` (a coordinator without enrollment) and
#   `a_group_a_host_was_just_approved_into_is_not_removed` (`HostGroups.Remove`).
# - approve_ungrouped.rs `a_host_approved_with_no_group_is_ordered_nothing_until_it_is_moved` (orders) and
#   `the_facts_of_a_host_approved_with_no_group_name_none` (the host's facts).
# - What the Rust tests assert through `Hosts.Get` and of the ops state's assignments.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import NOW, HostKey, host_id

from hostkeeper_coordinator_enrollment.approve import ApproveInput, approve, token_of
from hostkeeper_coordinator_enrollment.testing import Rig, approval, enroll_request

comptime WHY = "new rack"


def _text(value: Optional[String]) -> String:
    if value:
        return String("some:") + value.value()
    return String("none")


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _held(*names: String) raises -> Optional[HostGroups]:
    """The groups a coordinator holds: one group of that name for each, listing hostkeeper."""
    var groups = HostGroups()
    for name in names:
        var group = HostGroup(_strings("hostkeeper"), Policy(), 1, "operator", 1800000000, OrderedMap[GroupDesired]())
        _ = groups.groups.insert(String(name), group^)
    return Optional[HostGroups](groups^)


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _ask(key: HostKey, host: String, role: String, host_group: String, services: List[String]) raises -> ApproveInput:
    """The approval of `key`'s request as `host`, naming `role`, `host_group` and `services`."""
    var input = approval(key, host)
    input.role = role
    input.host_group = host_group
    input.services = services.copy()
    input.reason = WHY
    return input^


def _tried(mut rig: Rig[MemoryRecords], input: ApproveInput, held: Optional[HostGroups]) raises -> String:
    """The token the approval is refused with, or `approved`."""
    try:
        _ = approve(rig.enrollment, input, held, "operator")
    except refusal:
        return token_of(refusal)
    return String("approved")


def _post(mut rig: Rig[MemoryRecords], machine: String) raises -> HostKey:
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, machine))
    return key^


def _after(rig: Rig[MemoryRecords], skip: Int) raises -> List[AuditEntry]:
    var all = rig.ops.entries()
    var out = List[AuditEntry]()
    for i in range(skip, len(all)):
        out.append(all[i].copy())
    return out^


def _check(
    entry: AuditEntry, action: String, node: Optional[String], host_group: Optional[String], reason: String
) raises:
    assert_equal(entry.by, "operator")
    assert_equal(entry.action, action)
    assert_equal(_text(entry.node_id), _text(node))
    assert_equal(_text(entry.host_group), _text(host_group))
    assert_equal(_text(entry.reason), String("some:") + reason)


def _group_reason(key: HostKey, machine: String, group: String) raises -> String:
    return String("request ") + key.key_hash().to_hex() + "; group " + group + "; claims machine_id=" + machine + "; " + WHY


def _group_of(rig: Rig[MemoryRecords], host: String) raises -> String:
    """The group the host is in: empty for none (a host in no group may or may not have a membership row)."""
    var membership = rig.enrollment.store.membership(host_id(host))
    if membership:
        assert_false(Bool(membership.value().moving_from))
        return membership.value().host_group
    return String()


def _still_pending(rig: Rig[MemoryRecords], key: HostKey, host: String) raises:
    """The request of `key` is still pending and no approval or host is written."""
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")
    assert_equal(len(rig.enrollment.store.recorded_approvals()), 0)
    assert_false(Bool(rig.enrollment.store.enrolled_host(host_id(host))))


# Proves: an approval that names `host_group` puts the host in it: the host's membership is the group (not moving), its role
# in the store is the group's name, the recorded approval holds the group and no services, and the audit entry is
# `enroll_approve` by the operator about the host with `host_group` web and the reason
# `request <id>; group web; claims ...; <reason>`.
# Catches: a host placed with no group, a group approval that also assigns services, or an audit entry that names a role
# and services instead of the group.
def test_an_approval_naming_a_host_group_places_the_host_in_it() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var key = _post(rig, "machine-1")
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _ask(key, "w1", "", "web", List[String]()), held), "approved")

    assert_equal(_group_of(rig, "w1"), "web")
    assert_equal(rig.enrollment.store.enrolled_host(host_id("w1")).value().role.as_str(), "web")
    var recorded = rig.enrollment.store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_true(recorded[0].request_id == key.key_hash())
    assert_equal(recorded[0].host_id, "w1")
    assert_equal(recorded[0].role, "web")
    assert_equal(recorded[0].host_group, "web")
    assert_equal(len(recorded[0].services), 0)
    assert_false(recorded[0].replace)
    assert_equal(recorded[0].approver, "operator")
    assert_equal(recorded[0].approved_unix, NOW)
    assert_equal(recorded[0].reason, WHY)
    assert_equal(recorded[0].claims.machine_id, "machine-1")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0], "enroll_approve", Optional[String]("w1"), Optional[String]("web"), _group_reason(key, "machine-1", "web")
    )


# Proves: a role beside no `host_group` is read as the group's name, and a role equal to the `host_group` is accepted: both
# place the host in the group, as the audit entry (`group web`) and the host's membership show.
# Catches: a client that still names a role losing its placement, or an equal role refused `invalid_role`.
def test_a_role_is_read_as_the_group_and_an_equal_role_is_accepted() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var hosts = _strings("w1", "w2")
    var groups = _strings("", "web")
    for i in range(len(hosts)):
        var machine = String("machine-") + hosts[i]
        var key = _post(rig, machine)
        var before = len(rig.ops.entries())

        assert_equal(_tried(rig, _ask(key, hosts[i], "web", groups[i], List[String]()), held), "approved")

        assert_equal(_group_of(rig, hosts[i]), "web")
        var lines = _after(rig, before)
        assert_equal(len(lines), 1)
        _check(
            lines[0],
            "enroll_approve",
            Optional[String](hosts[i]),
            Optional[String]("web"),
            _group_reason(key, machine, "web"),
        )


# Proves: each approval a coordinator that holds groups cannot place is refused with its own token, audited
# `enroll_approve_refused` with the reason `<token>; request <id>` and no host, and changes nothing else: services named
# (`services_retired`), a group not held or a name that breaks the grammar (`unknown_host_group`), a role that names no held
# group (`unknown_host_group`), a role that breaks the grammar or differs from the `host_group` (`invalid_role`).
# Catches: a refusal given another field's token, an approval written before the group is checked, or a refusal that goes
# unaudited.
def test_each_approval_a_group_coordinator_cannot_place_is_refused_and_audited() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var key = _post(rig, "machine-1")
    var web = _strings("web")
    var none = List[String]()
    var cases = List[ApproveInput]()
    var tokens = List[String]()
    cases.append(_ask(key, "w1", "", "web", web))
    tokens.append("services_retired")
    cases.append(_ask(key, "w1", "web", "", web))
    tokens.append("services_retired")
    cases.append(_ask(key, "w1", "", "db", none))
    tokens.append("unknown_host_group")
    cases.append(_ask(key, "w1", "", "Web", none))
    tokens.append("unknown_host_group")
    cases.append(_ask(key, "w1", "", "-web", none))
    tokens.append("unknown_host_group")
    cases.append(_ask(key, "w1", "web", "web!", none))
    tokens.append("invalid_role")
    cases.append(_ask(key, "w1", "db", "", none))
    tokens.append("unknown_host_group")
    cases.append(_ask(key, "w1", "Web", "", none))
    tokens.append("invalid_role")
    cases.append(_ask(key, "w1", "1web", "", none))
    tokens.append("invalid_role")
    cases.append(_ask(key, "w1", "db", "web", none))
    tokens.append("invalid_role")
    var before = len(rig.ops.entries())

    for i in range(len(cases)):
        assert_equal(_tried(rig, cases[i], held), tokens[i], String("case ") + String(i))

    var lines = _after(rig, before)
    assert_equal(len(lines), len(tokens))
    for i in range(len(lines)):
        _check(
            lines[i],
            "enroll_approve_refused",
            Optional[String](),
            Optional[String](),
            tokens[i] + "; request " + key.key_hash().to_hex(),
        )
    _still_pending(rig, key, "w1")
    assert_false(Bool(rig.enrollment.store.membership(host_id("w1"))))


# Proves: a `replace` of a host that is in a group, naming another group, is refused `host_group_differs`, audited with the
# host named, and leaves the host, its membership and its role as they were and the new request pending; naming the host's
# own group then succeeds, is audited `enroll_replace` with `host_group` web, and keeps the host in web.
# Catches: a replacement that moves a host to another group by the way, or one that loses the host's group.
def test_a_replace_naming_another_group_is_refused_and_naming_the_same_keeps_it() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web", "db")
    var first = _post(rig, "machine-1")
    assert_equal(_tried(rig, _ask(first, "w1", "", "web", List[String]()), held), "approved")
    var second = _post(rig, "machine-2")
    var other = _ask(second, "w1", "", "db", List[String]())
    other.replace = True
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, other, held), "host_group_differs")

    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_approve_refused",
        Optional[String]("w1"),
        Optional[String](),
        String("host_group_differs; request ") + second.key_hash().to_hex(),
    )
    assert_equal(_group_of(rig, "w1"), "web")
    assert_equal(rig.enrollment.store.enrolled_host(host_id("w1")).value().role.as_str(), "web")
    assert_equal(len(rig.enrollment.store.recorded_approvals()), 1)
    assert_equal(rig.enrollment.store.request(second.key_hash(), NOW).value().state, "pending")
    before = len(rig.ops.entries())

    var same = _ask(second, "w1", "", "web", List[String]())
    same.replace = True
    assert_equal(_tried(rig, same, held), "approved")

    lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_replace",
        Optional[String]("w1"),
        Optional[String]("web"),
        _group_reason(second, "machine-2", "web"),
    )
    assert_equal(_group_of(rig, "w1"), "web")


# Proves: a coordinator that holds no group refuses an approval that names a `host_group` as `unknown_host_group`, audited,
# with the request still pending and nothing written, and refuses it before it reads the other fields (a request id that is
# no id is `unknown_host_group` too, audited with no request); an approval by role and services is as before groups: the
# host's role is the role, and the audit reason is `request <id>; role storage; services web; claims ...` with no group on
# the entry.
# Catches: group placement leaking into a coordinator that holds no group, or the legacy approval's audit reason changed.
def test_a_coordinator_holding_no_group_refuses_a_host_group_and_approves_by_role() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = _post(rig, "machine-1")
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _ask(key, "s1", "storage", "web", _strings("web")), _none()), "unknown_host_group")

    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_approve_refused",
        Optional[String](),
        Optional[String](),
        String("unknown_host_group; request ") + key.key_hash().to_hex(),
    )
    _still_pending(rig, key, "s1")
    before = len(rig.ops.entries())

    # The group is refused before the other fields are read, as before groups.
    var malformed = _ask(key, "s1", "storage", "web", List[String]())
    malformed.request_id = "not a key hash"
    assert_equal(_tried(rig, malformed, _none()), "unknown_host_group")
    lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(lines[0], "enroll_approve_refused", Optional[String](), Optional[String](), "unknown_host_group")
    _still_pending(rig, key, "s1")
    before = len(rig.ops.entries())

    assert_equal(_tried(rig, _ask(key, "s1", "storage", "", _strings("web")), _none()), "approved")

    lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_approve",
        Optional[String]("s1"),
        Optional[String](),
        String("request ")
        + key.key_hash().to_hex()
        + "; role storage; services web; claims machine_id=machine-1; "
        + WHY,
    )
    assert_equal(rig.enrollment.store.enrolled_host(host_id("s1")).value().role.as_str(), "storage")
    assert_equal(rig.enrollment.store.recorded_approvals()[0].host_group, "")


# Proves: an approval that names neither a `host_group` nor a role is accepted by a coordinator that holds groups: the host
# is in no group (not moving), its role in the store is the placeholder `ungrouped`, the recorded approval holds no group and
# no services, and the audit entry is `enroll_approve` by the operator about the host with no `host_group` and the reason
# `request <id>; no group; claims ...; <reason>`.
# Catches: an approval with no group refused `invalid_role`, or a host put in a group nobody named.
def test_an_approval_naming_no_group_enrolls_the_host_in_none() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var key = _post(rig, "machine-1")
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _ask(key, "w1", "", "", List[String]()), held), "approved")

    assert_equal(_group_of(rig, "w1"), "")
    assert_equal(rig.enrollment.store.enrolled_host(host_id("w1")).value().role.as_str(), "ungrouped")
    var recorded = rig.enrollment.store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_equal(recorded[0].host_id, "w1")
    assert_equal(recorded[0].role, "ungrouped")
    assert_equal(recorded[0].host_group, "")
    assert_equal(len(recorded[0].services), 0)
    assert_equal(recorded[0].approver, "operator")
    assert_equal(recorded[0].approved_unix, NOW)
    assert_equal(recorded[0].reason, WHY)
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_approve",
        Optional[String]("w1"),
        Optional[String](),
        String("request ") + key.key_hash().to_hex() + "; no group; claims machine_id=machine-1; " + WHY,
    )


# Proves: an approval with an empty reason is accepted, records an empty reason, and is audited with the approver and the
# group and no trailing reason: `request <id>; group web; claims ...`.
# Catches: an empty reason refused `invalid_request`, or an audit reason that ends with a dangling separator.
def test_an_approval_with_no_reason_is_audited_with_the_approver_and_the_group() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var key = _post(rig, "machine-1")
    var before = len(rig.ops.entries())
    var request = _ask(key, "w1", "", "web", List[String]())
    request.reason = ""

    assert_equal(_tried(rig, request, held), "approved")

    assert_equal(rig.enrollment.store.recorded_approvals()[0].reason, "")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    _check(
        lines[0],
        "enroll_approve",
        Optional[String]("w1"),
        Optional[String]("web"),
        String("request ") + key.key_hash().to_hex() + "; group web; claims machine_id=machine-1",
    )


# Proves: a `replace` that names no group of a host that is in one keeps the host in that group (`HostGroups.Move` is the
# only way out).
# Catches: a replacement with no group silently taking the host out of its group.
def test_a_replace_naming_no_group_keeps_the_hosts_group() raises:
    var rig = Rig[MemoryRecords].memory()
    var held = _held("web")
    var first = _post(rig, "machine-1")
    assert_equal(_tried(rig, _ask(first, "w1", "", "web", List[String]()), held), "approved")
    var second = _post(rig, "machine-2")
    var replacing = _ask(second, "w1", "", "", List[String]())
    replacing.replace = True

    assert_equal(_tried(rig, replacing, held), "approved")

    assert_equal(_group_of(rig, "w1"), "web")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
