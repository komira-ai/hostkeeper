# =============================================================================
# test_types_audit_filter.mojo -- Actor, Filter and Query.
# =============================================================================
#
# Ports the way store/conformance_tests.rs's `audit_pages` uses `Filter::keeps`: the ten filters it lists (every,
# by, action, actions, service, node, operator, ci, group, group and service) over the twelve lines of its `lines()`
# with the host groups it sets, and its expected sets (alpha: 1 3 5 7, beta: 2 6, gamma: none), asserted as the
# numbers each filter keeps. The paging itself (since_seq, limit, newest) belongs to the backends and is not ported
# here; `Query` is the plain record of it. `Actor::of` is asserted by name, as the Rust constants give it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import Actor, AuditEntry, Filter, Query


def _lines() -> List[AuditEntry]:
    """The entries of conformance_tests.rs's `lines(1, 12)`, with its host groups."""
    var out = List[AuditEntry]()
    var by = List[String]()
    by.append("alice")
    by.append("coordinator")
    by.append("ci")
    for seq in range(1, 13):
        var action = String()
        if seq % 2 == 0:
            action = String("exclude")
        else:
            action = String("halt")
        var entry = AuditEntry.new(by[seq % 3], action)
        entry.seq = UInt64(seq)
        if seq % 4 != 0:
            entry.service = Optional[String]("kbf") if seq <= 6 else Optional[String]("web")
        if seq % 5 != 0:
            entry.node_id = Optional[String](String("s") + String(seq % 3))
        entry.reason = Optional[String](String("change ") + String(seq))
        if seq <= 8 and seq % 2 == 1:
            entry.host_group = Optional[String]("alpha")
        elif seq == 2 or seq == 6:
            entry.host_group = Optional[String]("beta")
        out.append(entry^)
    return out^


def _kept(filter: Filter) -> String:
    """The numbers of the entries the filter keeps, separated by spaces."""
    var out = String()
    for entry in _lines():
        if filter.keeps(entry):
            if out.byte_length() > 0:
                out += " "
            out += String(entry.seq)
    return out^


def _actions(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n.copy())
    return out^


def _filter() -> Filter:
    return Filter()


# Proves: a name is the coordinator, CI or an operator, by the names `coordinator` and `ci`; any other, an empty one
# and a near-miss included, is an operator. Catches: a constant that drifted, a prefix match.
def test_an_actor_is_found_by_the_name_a_change_was_made_under() raises:
    assert_true(Actor.of("coordinator") == Actor.COORDINATOR)
    assert_true(Actor.of("ci") == Actor.CI)
    assert_true(Actor.of("alice") == Actor.OPERATOR)
    assert_true(Actor.of("") == Actor.OPERATOR)
    assert_true(Actor.of("ci-ops") == Actor.OPERATOR)
    assert_true(Actor.of("Coordinator") == Actor.OPERATOR)
    assert_true(Actor.OPERATOR != Actor.CI)
    assert_false(Actor.CI != Actor.CI)
    assert_equal(String(Actor.OPERATOR), "Operator")
    assert_equal(String(Actor.CI), "Ci")
    assert_equal(String(Actor.COORDINATOR), "Coordinator")


# Proves: the default filter keeps every entry (`every`). Catches: a default that drops entries.
def test_the_default_filter_keeps_everything() raises:
    assert_equal(_kept(_filter()), "1 2 3 4 5 6 7 8 9 10 11 12")


# Proves: a by-name filter keeps the entries of that name, whole-name, and an actions filter keeps the entries of any
# listed action (`by`, `action`, `actions`). Catches: a prefix match, an actions list read as all-of.
def test_a_name_and_a_list_of_actions_keep_what_they_name() raises:
    var by = _filter()
    by.by_name = Optional[String]("alice")
    assert_equal(_kept(by), "3 6 9 12")
    var nobody = _filter()
    nobody.by_name = Optional[String]("ali")
    assert_equal(_kept(nobody), "")
    var one = _filter()
    one.actions = _actions("halt")
    assert_equal(_kept(one), "1 3 5 7 9 11")
    var two = _filter()
    two.actions = _actions("halt", "exclude")
    assert_equal(_kept(two), "1 2 3 4 5 6 7 8 9 10 11 12")
    var none_of = _filter()
    none_of.actions = _actions("hold")
    assert_equal(_kept(none_of), "")


# Proves: a service, a node and a host group filter keep the entries that have exactly that context, and an entry
# with none does not match (`service`, `node`, `group`, gamma). Catches: an absent context read as a match.
def test_a_service_a_node_and_a_group_keep_the_entries_that_have_them() raises:
    var service = _filter()
    service.service = Optional[String]("web")
    assert_equal(_kept(service), "7 9 10 11")
    var node = _filter()
    node.node_id = Optional[String]("s1")
    assert_equal(_kept(node), "1 4 7")
    var alpha = _filter()
    alpha.host_group = Optional[String]("alpha")
    assert_equal(_kept(alpha), "1 3 5 7")
    var beta = _filter()
    beta.host_group = Optional[String]("beta")
    assert_equal(_kept(beta), "2 6")
    var gamma = _filter()
    gamma.host_group = Optional[String]("gamma")
    assert_equal(_kept(gamma), "")


# Proves: the actor filter keeps by what Actor::of says of `by` (`operator`, `ci`), and the conditions are AND-ed
# (`ci` with a service, `group and service`). Catches: conditions OR-ed, an actor read as a name.
def test_the_conditions_of_a_filter_are_all_required() raises:
    var operator = _filter()
    operator.actor = Optional[Actor](Actor.OPERATOR)
    assert_equal(_kept(operator), "3 6 9 12")
    var coordinator = _filter()
    coordinator.actor = Optional[Actor](Actor.COORDINATOR)
    assert_equal(_kept(coordinator), "1 4 7 10")
    var ci = _filter()
    ci.actor = Optional[Actor](Actor.CI)
    ci.service = Optional[String]("kbf")
    assert_equal(_kept(ci), "2 5")
    var both = _filter()
    both.host_group = Optional[String]("beta")
    both.service = Optional[String]("kbf")
    assert_equal(_kept(both), "2 6")


# Proves: the full constructor sets every condition, and a Query holds its filter and its bounds. Catches: a field
# crossed in the constructor.
def test_a_query_holds_its_bounds_and_its_filter() raises:
    var actions = List[String]()
    actions.append("halt")
    var filter = Filter(
        Optional[Actor](Actor.CI),
        Optional[String]("ci"),
        actions^,
        Optional[String]("kbf"),
        Optional[String]("s2"),
        Optional[String]("alpha"),
    )
    var query = Query(4, 3, True, filter^)
    assert_equal(query.since_seq, 4)
    assert_equal(query.limit, 3)
    assert_true(query.newest)
    assert_true(query.filter.actor.value() == Actor.CI)
    assert_equal(query.filter.by_name.value(), "ci")
    assert_equal(query.filter.actions[0], "halt")
    assert_equal(query.filter.service.value(), "kbf")
    assert_equal(query.filter.node_id.value(), "s2")
    assert_equal(query.filter.host_group.value(), "alpha")
    var entry = AuditEntry.new("ci", "halt")
    entry.service = Optional[String]("kbf")
    entry.node_id = Optional[String]("s2")
    entry.host_group = Optional[String]("alpha")
    assert_true(query.filter.keeps(entry))
    entry.host_group = Optional[String]()
    assert_false(query.filter.keeps(entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
