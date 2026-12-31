# =============================================================================
# test_operate.mojo -- the operator's actions of the JSON route `/v1/operator`: `exclude`, `include`, `set_labels` and `clear_halt`.
# =============================================================================
#
# Port of crates/hostkeeper-coordinator/src/facts_tests.rs `a_set_labels_raises_its_host_and_a_refusal_or_an_exclusion_raises_nothing`,
# which drives `operate`; and the behaviour of operate.rs that the Rust tests of other files reach through the route, asserted
# here by exact equality of its refusals: what is not an action, the service, node, reason and labels each action names, the
# limits the file keeps, a clear of a halt in a coordinator that holds groups, and a store that cannot write.
#
# Not ported: the route's HTTP status of each refusal (the transport's, H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.ops_state import MAX_EXCLUDED, MAX_HOSTS, Exclusion, HostOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_groups.operate import OperateError
from hostkeeper_coordinator_groups.testing_farm import clear_web_halt, halt_web, operate_json
from hostkeeper_coordinator_groups.testing_group_farm import deploy_in, group_of, host_in, new_farm, seed_operator_halt, want
from hostkeeper_coordinator_groups.testing_host_groups import World


def _refused(mut world: World, body: String) -> String:
    """The refusal of the action `body` as the operator reads it, or empty when it is done."""
    try:
        _ = operate_json(world, body)
    except why:
        return String(why)
    return String()


def _labels(host: String, labels: String) -> String:
    return String('{"action":"set_labels","node_id":"', host, '","labels":', labels, "}")


def _exclude(service: String, host: String, reason: String) -> String:
    return String('{"action":"exclude","service":"', service, '","node_id":"', host, '","reason":"', reason, '"}')


# Proves: a set of labels raises the facts generation of its host to the audit number of the change, a refused set and an exclusion
# raise nothing, and a set of no labels (which removes them) raises it again.
# Catches: a raise before the commit, for a refused change, or for a change that is not the host's facts.
def test_a_set_labels_raises_its_host_and_a_refusal_or_an_exclusion_raises_nothing() raises:
    var world = new_farm()
    var base = world.rig.c.core.ops.facts_generation("d1")
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d2")), Int(base))

    var first = operate_json(world, _labels("d1", '{"zone":"a"}'))
    assert_true(first.seq > base)
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d1")), Int(first.seq))
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d2")), Int(base))

    var exclusion = operate_json(world, _exclude("web", "d2", "disk replaced"))
    assert_true(exclusion.seq > first.seq)
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d2")), Int(base))
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d1")), Int(first.seq))

    var nine = String()
    for n in range(1, 10):
        if n > 1:
            nine += ","
        nine += String('"k', n, '":"v"')
    assert_true(_refused(world, _labels("d1", String("{", nine, "}"))).byte_length() > 0)
    assert_true(_refused(world, _labels("Not A Node!", '{"zone":"a"}')).byte_length() > 0)
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d1")), Int(first.seq))
    assert_equal(Int(world.rig.c.core.ops.facts_generation("Not A Node!")), Int(base))

    var second = operate_json(world, _labels("d1", "{}"))
    assert_equal(Int(world.rig.c.core.ops.facts_generation("d1")), Int(second.seq))
    assert_true(second.seq > exclusion.seq)


# Proves: an exclusion is audited by its actor with its service, node and reason and kept in the operations state, an inclusion of
# it removes it and is audited as `include`, and including what was never excluded is audited all the same.
# Catches: an exclusion that is not kept, an inclusion that removes another host's or another service's, or one that leaves it.
def test_an_exclusion_is_kept_and_an_inclusion_removes_it() raises:
    var world = new_farm()
    _ = operate_json(world, _exclude("web", "d1", "disk replaced"))
    var kept = operate_json(world, _exclude("db", "d1", "disk replaced"))
    assert_equal(kept.action, "exclude")
    assert_equal(kept.service.value(), "db")
    assert_equal(kept.node_id.value(), "d1")
    assert_equal(kept.reason.value(), "disk replaced")
    assert_equal(len(world.ops().excluded), 2)

    var gone = operate_json(world, '{"action":"include","service":"web","node_id":"d1"}')

    assert_equal(gone.action, "include")
    assert_equal(gone.service.value(), "web")
    assert_equal(len(world.ops().excluded), 1)
    assert_equal(world.ops().excluded[0].service, "db")
    var again = operate_json(world, '{"action":"include","service":"web","node_id":"d1"}')
    assert_equal(again.action, "include")
    assert_equal(len(world.ops().excluded), 1)


# Proves: a body that is not an operator action is refused with the one text `the body is not an operator action`: no JSON, not an
# object, no action, an action of another name, a field the action does not take, a missing field, a field of the wrong type and
# a label key given twice; and each is refused before anything is written.
# Catches: a body read as another action than it says, a field ignored, or a refusal that writes before it refuses.
def test_a_body_that_is_no_operator_action_is_refused_with_one_text() raises:
    var world = new_farm()
    var before = world.state()
    var bodies = List[String]()
    bodies.append(String("not json"))
    bodies.append(String("[]"))
    bodies.append(String("{}"))
    bodies.append(String('{"action":"drain"}'))
    bodies.append(String('{"action":"exclude","service":"web","node_id":"d1","reason":"r","extra":1}'))
    bodies.append(String('{"action":"exclude","service":"web","node_id":"d1"}'))
    bodies.append(String('{"action":"include","service":"web"}'))
    bodies.append(String('{"action":"include","service":"web","node_id":"d1","reason":"r"}'))
    bodies.append(String('{"action":"set_labels","node_id":"d1"}'))
    bodies.append(String('{"action":"set_labels","node_id":"d1","labels":[]}'))
    bodies.append(String('{"action":"set_labels","node_id":"d1","labels":{"a":1}}'))
    bodies.append(String('{"action":"set_labels","node_id":"d1","labels":{"a":"x","a":"y"}}'))
    bodies.append(String('{"action":"clear_halt","service":"web"}'))
    bodies.append(String('{"action":"clear_halt","service":"web","reason":"r","node_id":"d1"}'))
    bodies.append(String('{"action":7}'))
    for i in range(len(bodies)):
        assert_equal(_refused(world, bodies[i]), "the body is not an operator action", bodies[i])
    assert_true(world.state().same(before))


# Proves: the parts of an action are judged each by its own text: a service the coordinator does not manage, a node that is no node
# id, a reason of no bytes, of more than 256 bytes or with a control character, and labels that are more than eight or whose key or
# value is empty, longer than 32 bytes or not of `[a-z0-9-]`; a service a host group lists is managed.
# Catches: an action over a service nobody runs, a reason that is kept whatever it holds, or a label that no reader can take.
def test_the_parts_of_an_action_are_each_judged_by_their_own_text() raises:
    var world = new_farm()
    group_of(world, "alpha", "cfg")
    assert_equal(_refused(world, _exclude("nosuch", "d1", "r")), "service is not one this coordinator manages")
    assert_equal(_refused(world, _exclude("web", "Not A Node!", "r")), "node_id is not a node id")
    var reason = "reason must be 1 to 256 bytes with no control character"
    assert_equal(_refused(world, _exclude("web", "d1", "")), reason)
    assert_equal(_refused(world, _exclude("web", "d1", "a\\u0007b")), reason)
    var long = String()
    for _ in range(257):
        long += "x"
    assert_equal(_refused(world, _exclude("web", "d1", long)), reason)
    assert_equal(_refused(world, _exclude("cfg", "d1", "kept for a group")), "")
    assert_equal(_refused(world, '{"action":"include","service":"nosuch","node_id":"d1"}'), "service is not one this coordinator manages")
    assert_equal(_refused(world, '{"action":"include","service":"web","node_id":"Not A Node!"}'), "node_id is not a node id")
    assert_equal(_refused(world, '{"action":"clear_halt","service":"nosuch","reason":"r"}'), "service is not one this coordinator manages")
    assert_equal(_refused(world, '{"action":"clear_halt","service":"web","reason":""}'), reason)

    var labels = "labels are at most 8, each key and value 1 to 32 bytes of [a-z0-9-]"
    var thirty_three = String()
    for _ in range(33):
        thirty_three += "k"
    assert_equal(_refused(world, _labels("d1", '{"":"v"}')), labels)
    assert_equal(_refused(world, _labels("d1", '{"k":""}')), labels)
    assert_equal(_refused(world, _labels("d1", '{"K":"v"}')), labels)
    assert_equal(_refused(world, _labels("d1", '{"k":"V_"}')), labels)
    assert_equal(_refused(world, _labels("d1", String('{"', thirty_three, '":"v"}'))), labels)
    assert_equal(_refused(world, _labels("d1", String('{"k":"', thirty_three, '"}'))), labels)
    assert_equal(_refused(world, _labels("d1", '{"zone-1":"a-b2"}')), "")
    assert_equal(_refused(world, _labels("Not A Node!", "{}")), "node_id is not a node id")


# Proves: the file keeps at most `MAX_EXCLUDED` exclusions and `MAX_HOSTS` hosts with labels, and a call past either is refused with
# the text that names the constant and the most; a host that has labels already is set again at the limit, and nothing is written
# by the refusal.
# Catches: a file that grows without bound, a refusal that does not say what to raise, or a limit that stops a host that already
# holds a place.
def test_the_file_keeps_at_most_the_limits_and_says_which_was_reached() raises:
    var world = new_farm()
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    for n in range(MAX_EXCLUDED):
        open.state.excluded.append(Exclusion(String("web"), String("x", n), String("seeded")))
    for n in range(MAX_HOSTS):
        _ = open.state.hosts.insert(String("h", n), HostOps(OrderedMap[String]()))
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    var before = world.state()

    assert_equal(
        _refused(world, _exclude("web", "d1", "r")),
        "the ops file holds at most 4096 exclusions (MAX_EXCLUDED): remove some, or raise the constant in ops.rs",
    )
    assert_equal(
        _refused(world, _labels("d1", '{"zone":"a"}')),
        "the ops file holds at most 4096 hosts with labels (MAX_HOSTS): remove some, or raise the constant in ops.rs",
    )
    assert_true(world.state().same(before))
    assert_equal(_refused(world, _labels("h7", '{"zone":"a"}')), "")
    assert_equal(_refused(world, _labels("h7", "{}")), "")
    assert_equal(_refused(world, _labels("d1", '{"zone":"a"}')), "")


# Proves: a clear of a halt in a coordinator that holds groups is the group's: with no halt standing in the group it is refused
# `the service is not halted` and writes nothing, and a service no group lists is not one this coordinator manages.
# Catches: a clear in group mode that counts a generation no halt has, or reads the rollout file's marks for a group's package.
def test_a_clear_in_a_group_with_no_halt_is_refused_and_writes_nothing() raises:
    var world = new_farm()
    group_of(world, "alpha", "cfg")
    host_in(world, "a1", "alpha")
    want(world, "alpha", "cfg", "2.0")
    var before = world.state()

    assert_equal(
        _refused(world, '{"action":"clear_halt","service":"cfg","reason":"disk replaced"}'), "the service is not halted"
    )

    assert_true(world.state().same(before))


# Proves: a store that cannot write answers every action with the store's own failure, as a refusal that is not the caller's, and
# changes nothing: an exclusion, an inclusion and a set of labels alike.
# Catches: an action answered as done when the file did not take it, or one that is taken for a mistake of the body.
def test_a_store_that_cannot_write_refuses_every_action_and_changes_nothing() raises:
    var world = new_farm()
    var before = world.state()
    world.rig.fake.refuse(store_failure())
    var bodies = List[String]()
    bodies.append(_exclude("web", "d1", "r"))
    bodies.append(String('{"action":"include","service":"web","node_id":"d1"}'))
    bodies.append(_labels("d1", '{"zone":"a"}'))
    for i in range(len(bodies)):
        var failed = Optional[OperateError]()
        try:
            _ = operate_json(world, bodies[i])
        except why:
            failed = Optional[OperateError](why^)
        assert_equal(failed.value().kind, OperateError.STORE, bodies[i])
    world.rig.fake.heal()
    assert_true(world.state().same(before))


# Proves: a clear of a halt that cannot be written is refused with the store's own failure and leaves the halt standing, in a
# coordinator that holds no group and in one that holds groups (where the clear is made over every group that lists the service);
# when the store is well again the same clear is done.
# Catches: a halt lifted in memory that the file never took, or a clear refused as a mistake of the body.
def test_a_clear_that_cannot_be_written_leaves_the_halt_standing() raises:
    var world = new_farm()
    deploy_in(world, "", "web", "1.0", 1)
    halt_web(world, "disk tainted")
    world.rig.fake.refuse(store_failure())
    var failed = Optional[OperateError]()
    try:
        _ = operate_json(world, '{"action":"clear_halt","service":"web","reason":"disk replaced"}')
    except why:
        failed = Optional[OperateError](why^)
    assert_equal(failed.value().kind, OperateError.STORE)
    assert_true(String(failed.value()).byte_length() > 0)
    world.rig.fake.heal()
    assert_true(Bool(world.rig.c.core.ops.marks(String("web")).halt))
    _ = clear_web_halt(world)
    assert_false(Bool(world.rig.c.core.ops.marks(String("web")).halt))

    var grouped = new_farm()
    group_of(grouped, "alpha", "cfg")
    seed_operator_halt(grouped, "alpha", "cfg", "2.0")
    grouped.rig.fake.refuse(store_failure())
    failed = Optional[OperateError]()
    try:
        _ = operate_json(grouped, '{"action":"clear_halt","service":"cfg","reason":"disk replaced"}')
    except why:
        failed = Optional[OperateError](why^)
    assert_equal(failed.value().kind, OperateError.STORE)
    grouped.rig.fake.heal()
    assert_equal(_refused(grouped, '{"action":"clear_halt","service":"cfg","reason":"disk replaced"}'), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
