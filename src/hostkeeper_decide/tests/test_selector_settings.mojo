# =============================================================================
# test_selector_settings.mojo -- the selector of a service, the settings a definition holds, and the plans that
# compare equal.
# =============================================================================
#
# The port of the selector tests of crates/hostkeeper-coordinator/src/membership_tests.rs
# (`selector_new_refuses_with_a_typed_error_that_prints_the_old_text`, and the roles and labels of
# `a_selector_naming_a_role_the_definition_lacks_is_refused` that `Selector::new` decides), the checks of
# `DeferBackoff::check` (defer.rs:87), `GroupName` (host_groups.rs:81) and the equalities the Rust types derive
# (`Canary`, `GroupScope`, `Plan`, `Selector`) that the decision's other tests do not tell apart.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.ordered import SMap, SSet, sset_of
from hostkeeper_decide.plan import Plan, RawStage
from hostkeeper_decide.selector import RawSelector, Selector, SelectorError
from hostkeeper_decide.settings import (
    BadGroupName,
    Canary,
    DeferBackoff,
    FailedHosts,
    GroupName,
    GroupScope,
    VersionScheme,
)
from hostkeeper_decide.testing import version


def _roles(names: List[String]) -> SSet:
    return sset_of(names)


def _raw(roles: List[String], pairs: List[String]) -> RawSelector:
    """A raw selector naming `roles` and the labels `pairs`, as key, value, key, value."""
    var raw = RawSelector()
    raw.roles = roles.copy()
    var i = 0
    while i + 1 < len(pairs):
        raw.labels.put(pairs[i], pairs[i + 1])
        i += 2
    return raw^


def _selector(roles: List[String], pairs: List[String], service_roles: SSet) raises -> Selector:
    return Selector.new(_raw(roles, pairs), service_roles)


def _refusal(roles: List[String], pairs: List[String], service_roles: SSet) raises -> SelectorError:
    """Why `Selector`'s `new` refuses the raw selector; raises when it accepts it."""
    try:
        _ = Selector.new(_raw(roles, pairs), service_roles)
    except e:
        return e.copy()
    raise Error("accepted")


def _held(pairs: List[String]) -> Optional[SMap[String]]:
    """The labels a host carries, as key, value, key, value."""
    var held = SMap[String]()
    var i = 0
    while i + 1 < len(pairs):
        held.put(pairs[i], pairs[i + 1])
        i += 2
    return Optional[SMap[String]](held^)


def _pair(key: String, value: String) -> List[String]:
    var out = List[String]()
    out.append(key)
    out.append(value)
    return out^


def _none() -> List[String]:
    return List[String]()


def _rep(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


# membership_tests.rs `selector_new_refuses_with_a_typed_error_that_prints_the_old_text` (membership.rs:94, :69).
def test_a_selector_naming_a_role_the_service_lacks_is_refused_naming_it() raises:
    """Proves: a role the service lacks is `UNKNOWN_ROLE` carrying the role, printed as `names storage, a role it does
    not have`, and when several are missing the first named is the one reported. Catches a selector for a role no
    host of the service has being accepted, or the wrong role named."""
    var service = _roles(["daemon"])
    var lacking = _refusal(["storage"], _none(), service)
    assert_true(lacking == SelectorError(SelectorError.UNKNOWN_ROLE, "storage"))
    assert_equal(lacking.kind, SelectorError.UNKNOWN_ROLE)
    assert_equal(lacking.role, "storage")
    assert_equal(String(lacking), "names storage, a role it does not have")
    var first = _refusal(["daemon", "zeta", "alpha"], _none(), service)
    assert_equal(String(first), "names zeta, a role it does not have")
    assert_true(lacking != SelectorError(SelectorError.UNKNOWN_ROLE, "frontend"))
    assert_true(lacking != SelectorError(SelectorError.BAD_LABEL, "storage"))


def test_a_label_outside_the_grammar_is_refused_as_a_bad_label() raises:
    """Proves: a label key or value that is upper case, empty or 33 bytes, and nine labels, are each `BAD_LABEL`
    printed as the whole text of the rollout file, while eight labels and a 32-byte key and value are taken. Catches a
    label the operator's grammar refuses being accepted, or the cap off by one."""
    var service = _roles(["daemon"])
    var said = "has a bad label: at most 8, each key and value 1 to 32 bytes of [a-z0-9-]"
    var bad = List[List[String]]()
    bad.append(_pair("Zone", "a"))
    bad.append(_pair("zone", "A"))
    bad.append(_pair("zone", ""))
    bad.append(_pair("", "a"))
    bad.append(_pair("zone", _rep("a", 33)))
    bad.append(_pair(_rep("a", 33), "a"))
    bad.append(_pair("a b", "a"))
    for i in range(len(bad)):
        var refused = _refusal(_none(), bad[i], service)
        assert_true(refused == SelectorError(SelectorError.BAD_LABEL, ""))
        assert_equal(String(refused), said)
        assert_equal(refused.role, "")
    var nine = List[String]()
    for i in range(9):
        nine.append("k" + String(i))
        nine.append("v")
    assert_equal(String(_refusal(_none(), nine, service)), said)
    var eight = List[String]()
    for i in range(8):
        eight.append("k" + String(i))
        eight.append("v")
    assert_equal(len(_selector(_none(), eight, service).labels), 8)
    var widest = _selector(_none(), _pair(_rep("a", 32), _rep("b", 32)), service)
    assert_equal(widest.labels.get(_rep("a", 32)).value(), _rep("b", 32))
    var dashes = _selector(_none(), ["zone-1", "a-0"], service)
    assert_equal(dashes.labels.get("zone-1").value(), "a-0")


def test_a_selector_with_no_roles_selects_every_role_of_the_service_and_named_roles_narrow_it() raises:
    """Proves: a selector that names no roles has the service's roles, one that names roles has those alone, and the
    labels are kept. Catches a selector that names no role selecting none."""
    var service = _roles(["daemon", "storage", "frontend"])
    var every = _selector(_none(), _none(), service)
    assert_true(every.roles == service)
    assert_equal(len(every.labels), 0)
    var narrowed = _selector(["storage", "daemon"], ["zone", "a"], service)
    assert_true(narrowed.roles == sset_of(["daemon", "storage"]))
    assert_equal(narrowed.labels.get("zone").value(), "a")


# membership.rs:113 `Selector::selects`: the role is one of the selector's, and each label is held with its value.
def test_a_selector_selects_a_host_of_its_roles_that_holds_every_label() raises:
    """Proves: a host is selected when its role is one of the selector's and it holds each label with the selector's
    value; a role the selector leaves out, a host with no labels, a missing label and a label with another value are
    not. Catches a label that is held with a wrong value, or a host with no labels, being selected."""
    var service = _roles(["daemon", "storage"])
    var zone = _selector(["daemon"], ["zone", "a", "tier", "web"], service)
    assert_true(zone.selects("daemon", _held(["zone", "a", "tier", "web"])))
    assert_true(zone.selects("daemon", _held(["zone", "a", "tier", "web", "extra", "x"])))
    assert_false(zone.selects("storage", _held(["zone", "a", "tier", "web"])))
    assert_false(zone.selects("daemon", Optional[SMap[String]]()))
    assert_false(zone.selects("daemon", _held(_none())))
    assert_false(zone.selects("daemon", _held(["zone", "a"])))
    assert_false(zone.selects("daemon", _held(["zone", "b", "tier", "web"])))
    assert_false(zone.selects("daemon", _held(["zone", "a", "tier", "db"])))
    var plain = _selector(["daemon"], _none(), service)
    assert_true(plain.selects("daemon", Optional[SMap[String]]()))
    assert_true(plain.selects("daemon", _held(["zone", "a"])))
    assert_false(plain.selects("storage", Optional[SMap[String]]()))


def test_selectors_are_equal_when_their_roles_and_labels_are() raises:
    """Proves: two selectors are equal when they select the same roles and carry the same labels with the same values,
    and a different role set, a different number of labels, a different key or a different value is not equal. Catches
    an equality that ignores the labels."""
    var service = _roles(["daemon", "storage"])
    var base = _selector(["daemon"], ["zone", "a"], service)
    assert_true(base == _selector(["daemon"], ["zone", "a"], service))
    assert_false(base != _selector(["daemon"], ["zone", "a"], service))
    assert_true(base != _selector(["storage"], ["zone", "a"], service))
    assert_true(base != _selector(["daemon"], ["zone", "a", "tier", "web"], service))
    assert_true(base != _selector(["daemon"], _none(), service))
    assert_true(base != _selector(["daemon"], ["rack", "a"], service))
    assert_true(base != _selector(["daemon"], ["zone", "b"], service))


def test_a_canary_is_equal_to_a_canary_of_the_same_count() raises:
    """Proves: canaries are equal when their counts are. Catches an equality that always holds."""
    assert_true(Canary(2) == Canary(2))
    assert_false(Canary(2) != Canary(2))
    assert_false(Canary(2) == Canary(3))
    assert_true(Canary(2) != Canary(3))


# defer.rs:87 `DeferBackoff::check`: each rule in the order the Rust `if` chain tests them.
def test_a_backoff_that_cannot_be_used_is_refused_with_its_first_reason() raises:
    """Proves: an initial wait of 0, a factor of 0 or over 16, a cap under the initial wait and a cap over a week are
    each refused with their own words, the first rule broken in that order wins, and the defaults and both edges of
    each range are accepted. Catches a backoff that does not wait, or one that grows without a bound."""
    var zero = DeferBackoff(0, 2, 3600).check()
    assert_equal(zero.value(), "initial_secs is 0")
    assert_equal(DeferBackoff(0, 0, 0).check().value(), "initial_secs is 0")
    assert_equal(DeferBackoff(300, 0, 3600).check().value(), "factor is not 1 to 16")
    assert_equal(DeferBackoff(300, 17, 3600).check().value(), "factor is not 1 to 16")
    assert_equal(DeferBackoff(300, 17, 100).check().value(), "factor is not 1 to 16")
    assert_equal(DeferBackoff(300, 2, 299).check().value(), "max_secs is under initial_secs")
    assert_equal(DeferBackoff(300, 2, 604801).check().value(), "max_secs is over 604800")
    assert_false(Bool(DeferBackoff.default().check()))
    assert_false(Bool(DeferBackoff(1, 1, 1).check()))
    assert_false(Bool(DeferBackoff(300, 16, 604800).check()))


# host_groups.rs:81: a group is named as a role is, and any other text is `BadGroupName`.
def test_a_group_name_is_a_role_name_and_any_other_text_is_refused() raises:
    """Proves: `GroupName.parse` takes the names a role may have and refuses an empty text, upper case, a first digit,
    a trailing or a doubled hyphen and a name of 33 bytes with the text of `BadGroupName`. Catches a group name that
    would not be a role."""
    var ok: List[String] = ["build", "canary-1", "a"]
    ok.append(_rep("a", 32))
    for i in range(len(ok)):
        assert_equal(GroupName.parse(ok[i]).as_str(), ok[i])
    var bad: List[String] = ["", "Bad", "1a", "-a", "a-", "a--b", "a b"]
    bad.append(_rep("a", 33))
    for i in range(len(bad)):
        var refused = String()
        try:
            _ = GroupName.parse(bad[i])
        except e:
            refused = String(e)
        assert_equal(
            refused,
            "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
            bad[i],
        )
    assert_true(BadGroupName() == BadGroupName())
    assert_false(BadGroupName() != BadGroupName())


def _scope(
    group: String, live: Optional[Int], max_updating: Int, failed: FailedHosts, paused: Bool
) raises -> GroupScope:
    return GroupScope(GroupName.parse(group), live, max_updating, failed, paused)


def test_group_scopes_are_equal_when_every_field_is() raises:
    """Proves: two scopes are equal when the group, the live rollouts, `max_updating`, the failed-hosts policy and the
    self-heal pause all are, and differing in any one makes them unequal. Catches an equality that leaves a field
    out, which would let a changed policy pass for the old one."""
    var base = _scope("build", Optional[Int](2), 3, FailedHosts.STOP, True)
    assert_true(base == _scope("build", Optional[Int](2), 3, FailedHosts.STOP, True))
    assert_false(base != _scope("build", Optional[Int](2), 3, FailedHosts.STOP, True))
    assert_true(base != _scope("other", Optional[Int](2), 3, FailedHosts.STOP, True))
    assert_true(base != _scope("build", Optional[Int](), 3, FailedHosts.STOP, True))
    assert_true(base != _scope("build", Optional[Int](4), 3, FailedHosts.STOP, True))
    assert_true(base != _scope("build", Optional[Int](2), 4, FailedHosts.STOP, True))
    assert_true(base != _scope("build", Optional[Int](2), 3, FailedHosts.CONTINUE, True))
    assert_true(base != _scope("build", Optional[Int](2), 3, FailedHosts.STOP, False))


def _plan(percents: List[Int], canary: Optional[Canary]) raises -> Plan:
    var stages = List[RawStage]()
    for i in range(len(percents)):
        stages.append(RawStage.of_percent(percents[i]))
    return Plan.read(Optional[List[RawStage]](stages^), canary)


# stages.rs:144 `Plan::read`; the Rust `Plan` derives `PartialEq` over its stages.
def test_plans_are_equal_when_their_stages_are() raises:
    """Proves: plans are equal when every stage is, the default plan equals the plan that names its percents, and
    plans of a different number of stages, of a different percent or with a canary are not. Catches a plan that
    ignores a stage when it is compared."""
    var none = Optional[Canary]()
    assert_true(Plan() == _plan([1, 10, 50, 100], none))
    assert_false(Plan() != _plan([1, 10, 50, 100], none))
    assert_true(Plan() != _plan([100], none))
    assert_true(_plan([100], none) != Plan())
    assert_true(_plan([10, 100], none) != _plan([50, 100], none))
    assert_true(_plan([10, 100], none) != _plan([10, 90, 100], none))
    assert_true(_plan([100], none) != _plan([100], Optional[Canary](Canary(1))))
    assert_true(_plan([100], Optional[Canary](Canary(1))) == _plan([100], Optional[Canary](Canary(1))))


# state_safety_digest_tests.rs `the_semver_scheme_reads_release_numbers_and_a_suffix_only`, with the 64-bit edge.
def test_the_semver_scheme_reads_release_numbers_and_a_suffix_only() raises:
    """Proves: `VersionScheme.SEMVER` reads a version made of release numbers (decimal, split by single dots, no
    leading zero but `0` itself, each fitting 64 bits) that ends or goes on with `-`, `+` or `~`, and no other.
    `18446744073709551615` is the largest number read and one more is refused. Catches the scheme reading a version it
    would order by a guess: an empty number, a leading zero, a letter after the numbers, or a number past 64 bits."""
    var good: List[String] = [
        "1",
        "0",
        "1.0",
        "0.1.10+g0123456789ab-8",
        "1.2.3~rc1-1",
        "7.0.0-1~deb12u1",
        "20261021.1+git9ba38c2-2",
        "18446744073709551615.0",
    ]
    for i in range(len(good)):
        assert_true(VersionScheme.SEMVER.parses(version(good[i])), good[i])
    var bad: List[String] = [
        "1..2",
        "1.",
        "1.0a",
        "01.2",
        "1.02",
        "00",
        "99999999999999999999.0",
        "18446744073709551616.0",
    ]
    for i in range(len(bad)):
        assert_false(VersionScheme.SEMVER.parses(version(bad[i])), bad[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
