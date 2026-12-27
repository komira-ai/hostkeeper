# =============================================================================
# test_decide_groups.mojo -- the decision of a host group: the order of installs, the moves, the uninstalls.
# =============================================================================
#
# New behaviour tests (no Rust test pins them) of the rules of crates/hostkeeper-coordinator/src/decide.rs and
# install_order.rs that only a definition made for a host group reaches (the file and line are in the docstring of each):
#
#   - the order of installs (`InstallOrder`): `installed_on` against `heard`, the four skips that hold nothing back, a
#     halt that holds it back, a deferral that is read but not the clock (`waits_among`);
#   - the uninstalls of a group: the one that waits for another (`UninstallOrder`), a hold on a host that is moving, the
#     slot of the group's `max_updating` and the other services' live rollouts, which an admitted host goes past;
#   - the moves (`Moving`): before the membership and the uninstalls, while the facts are pending, while uninstalls are
#     pending, and the plan's gate an admitted host goes past.
#
# A package of a group is built here as `ServiceDef` as group_scope.rs `def_of` makes it (its roles are the group's name
# and its priority is its place counted from the end of the list), and a package the group took out as `leaving_def`
# makes it (no role, its priority minus its generation). The non-group rules are test_decide_rules.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import DeferredReport, Health, Heartbeat, PackageDigest, Platform, Token, Version

from hostkeeper_decide.assignment import ServiceAssignments
from hostkeeper_decide.consts import INSTALL_FEATURE, MAX_COUNT, QUIET_START
from hostkeeper_decide.decide import decide_why as raw_why
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.install_order import GroupPackage, uninstall_waits, waits, waits_among
from hostkeeper_decide.marks import HoldMark, HoldScope
from hostkeeper_decide.ordered import SMap, pair_key, sset_of
from hostkeeper_decide.picks_state import PickEntry, Release
from hostkeeper_decide.plan import Plan, RawStage
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import Canary, FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import (
    LEGACY,
    HostSpec,
    apt_entry,
    beat,
    decide_why,
    desired,
    digest,
    fleet,
    id,
    kbf_def,
    kbf_services,
    native,
    version,
)
from hostkeeper_decide.testing import updating as with_update

comptime NOW: Int = 1_000
comptime LATER: Int = 5_000
comptime GRP: StaticString = "grp"


# ---- builders -------------------------------------------------------------------------------------


def _gate(why: Gate) -> Decision:
    return Decision.gate(why)


def _skip(why: Skip) -> Decision:
    return Decision.skip(why)


def _update(target: String) raises -> Decision:
    return Decision.update(version(target))


def _install(target: String) raises -> Decision:
    """The install `native` makes possible: the digest of `native_release(1)`, no release index."""
    var parsed = PackageDigest.parse(digest(1))
    return Decision.install(version(target), parsed.take(), Optional[PackageDigest]())


def _uninstall_of(order_id: String, running: String) raises -> Decision:
    return Decision.uninstall(order_id, version(running))


def _token(text: String) -> Token:
    var parsed = Token.parse(text)
    return parsed.take()


def _wants(service: String, want: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put(service, want.copy())
    return out^


def _absent(running: String) raises -> Heartbeat:
    """A host that lists the service but does not run it: staged, never run."""
    var b = beat(running)
    b.health = Health.ABSENT
    return b^


def _deferring(var b: Heartbeat, target: String) raises -> Heartbeat:
    """`b`, which declined an update to `target`."""
    b.deferred = Optional[DeferredReport](DeferredReport(version(target), _token("busy"), UInt64(0)))
    return b^


def _list_of(var entry: PickEntry) -> List[PickEntry]:
    var out = List[PickEntry]()
    out.append(entry^)
    return out^


def _one(name: String, role_name: String, var b: Heartbeat) raises -> Fleet:
    """A fleet of one host that heartbeated the legacy service at `NOW`."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec(name, role_name, b^))
    return fleet(NOW, hosts)


def _ask(f: Fleet, want: Desired, host: String = "d1", now: Int = NOW) raises -> Decision:
    """The decision of the recorded kbf definition for `host`, over the hosts of `native`."""
    return decide_why(kbf_services(), _wants(String(LEGACY), want), String(LEGACY), f, id(host), now)


def _node(
    mut f: Fleet, host: String, role_name: String, features: List[String], listed: List[String], seen: Int = NOW
) raises:
    """The node of `host`: what its last heartbeat said of it as a whole."""
    var node = Node(role_name, Platform.LINUX_X86_64, seen)
    node.features = features.copy()
    for i in range(len(listed)):
        node.announced.put(listed[i], Health.HEALTHY)
    f.note_node(id(host), node^)


def _marks_with(mut f: Fleet, hold_on: String, excluded: String, host: String) raises:
    """A hold of `hold_on` on `host` (when named) and the exclusion of `host` from `excluded` (when named)."""
    var marks = f.marks()
    if hold_on.byte_length() > 0:
        marks.holds.append(HoldMark(hold_on, HoldScope.host(host)))
    if excluded.byte_length() > 0:
        _ = marks.excluded.add(pair_key(excluded, host))
    f.set_marks(marks^)


# ---- a host group's packages ---------------------------------------------------------------------------


def _group_scope(max_updating: Int) raises -> GroupScope:
    return GroupScope(GroupName.parse(String(GRP)), Optional[Int](), max_updating, FailedHosts.CONTINUE, False)


def _package(name: String, priority: Int, max_updating: Int = MAX_COUNT) raises -> ServiceDef:
    """A package of the group listed at the place that gives it `priority`, as `def_of` makes it."""
    var def_ = ServiceDef(name, [String(GRP)])
    def_.priority = priority
    def_.scope = Optional[GroupScope](_group_scope(max_updating))
    return def_^


def _leaving(name: String, generation: Int, max_updating: Int = MAX_COUNT) raises -> ServiceDef:
    """A package the group lists no longer, with the intent of `generation`, as `leaving_def` makes it."""
    var def_ = ServiceDef(name, List[String]())
    def_.priority = -generation
    def_.scope = Optional[GroupScope](_group_scope(max_updating))
    return def_^


def _services(a: ServiceDef, b: ServiceDef) -> Services:
    var defs = List[ServiceDef]()
    defs.append(a.copy())
    defs.append(b.copy())
    return Services.from_defs(defs)


def _both_wanted(a: String, b: String, want: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put(a, want.copy())
    out.put(b, want.copy())
    return out^


def _decide(services: Services, wants: SMap[Desired], service: String, f: Fleet, now: Int = NOW) raises -> Decision:
    """The decision for `h` over the hosts of `native`."""
    return decide_why(services, wants, service, f, id("h"), now)


def _intent(mut f: Fleet, service: String, generation: Int) raises:
    """An uninstall intent of `generation` of `service` for `h`."""
    var marks = f.marks()
    var entries = ServiceAssignments()
    entries.uninstall.put("h", UInt64(generation))
    marks.assignments.put(service, entries^)
    f.set_marks(marks^)


def _old_packages() raises -> Services:
    """`app`, and the two packages the group took out, `old-a` (the intent of generation 1) and `old-b` (2)."""
    var defs = List[ServiceDef]()
    defs.append(_package("app", 2))
    defs.append(_leaving("old-a", 1))
    defs.append(_leaving("old-b", 2))
    return Services.from_defs(defs)


def _old_fleet() raises -> Fleet:
    """`h` of the group, running `old-a` and `old-b`, with an intent to uninstall each."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("old-a", id("h"), "grp", beat("1.0"), NOW)
    f.record_named_in("old-b", id("h"), "grp", beat("1.0"), NOW)
    _node(f, "h", String(GRP), [String(INSTALL_FEATURE)], ["old-a", "old-b"])
    _intent(f, "old-a", 1)
    _intent(f, "old-b", 2)
    return f^


def test_an_uninstall_waits_for_the_package_with_a_lower_generation_that_is_still_on_the_host() raises:
    """install_order.rs:77-93, decide.rs:638-641: of two packages a group took out, the one with the higher generation
    waits (`UninstallOrder`) while the other is on the host; the other goes first. A package that is absent, or that the
    host's beat does not list, is not on the host.

    Catches: the comparison of the priorities reversed.
    """
    var services = _old_packages()
    var f = _old_fleet()
    var none = SMap[Desired]()
    assert_equal(_decide(services, none, "old-b", f), _gate(Gate.UNINSTALL_ORDER))
    assert_equal(_decide(services, none, "old-a", f), _uninstall_of("uninstall-1", "1.0"))
    var old_a = services.get("old-a").value().copy()
    var old_b = services.get("old-b").value().copy()
    assert_true(uninstall_waits(services, old_b, f, id("h")))
    assert_false(uninstall_waits(services, old_a, f, id("h")))
    assert_false(uninstall_waits(kbf_services(), kbf_def(), f, id("h")))
    var gone = f.copy()
    gone.record_named_in("old-a", id("h"), "grp", _absent("1.0"), NOW)
    assert_equal(_decide(services, none, "old-b", gone), _uninstall_of("uninstall-2", "1.0"))
    var unlisted = f.copy()
    _node(unlisted, "h", String(GRP), [String(INSTALL_FEATURE)], ["old-b"])
    assert_equal(_decide(services, none, "old-b", unlisted), _uninstall_of("uninstall-2", "1.0"))


def test_a_hold_on_the_earlier_package_of_a_moving_host_does_not_make_the_uninstall_wait() raises:
    """install_order.rs:84-85: a pair an operator holds on a host that is moving is gone around; held on a host that is
    not moving, it still holds the later uninstall back."""
    var services = _old_packages()
    var f = _old_fleet()
    _marks_with(f, "old-a", "", "h")
    var none = SMap[Desired]()
    assert_equal(_decide(services, none, "old-b", f), _gate(Gate.UNINSTALL_ORDER))
    f.moves.begin(id("h"), GroupName.parse(String(GRP)))
    f.moves.admit(id("h"), SMap[Version]())
    assert_equal(_decide(services, none, "old-b", f), _uninstall_of("uninstall-2", "1.0"))


def _slot_fleet(other_app: Bool) raises -> Fleet:
    """`h` of the group, holding `old` and an intent to uninstall it, and `o`, which updates `old` (or, with `other_app`,
    `app`)."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("old", id("h"), "grp", beat("1.0"), NOW)
    var features: List[String] = [String(INSTALL_FEATURE)]
    _node(f, "h", String(GRP), features, ["old"])
    var service = String("old")
    if other_app:
        service = String("app")
    f.record_named_in(service, id("o"), "grp", with_update(beat("1.0"), "2.0"), NOW)
    _node(f, "o", String(GRP), features, [service])
    _intent(f, "old", 1)
    return f^


def test_an_uninstall_takes_a_slot_of_the_group_unless_the_host_is_admitted() raises:
    """stages.rs:857-866, decide.rs:646-651: in a group whose `max_updating` is 1, an uninstall waits for a slot while
    another host updates the package; a host admitted to its move has its place, and goes past the gate."""
    var services = _services(_package("app", 1), _leaving("old", 1, 1))
    var none = SMap[Desired]()
    var f = _slot_fleet(False)
    assert_equal(_decide(services, none, "old", f), _gate(Gate.NO_SLOT))
    f.moves.begin(id("h"), GroupName.parse(String(GRP)))
    f.moves.admit(id("h"), SMap[Version]())
    assert_equal(_decide(services, none, "old", f), _uninstall_of("uninstall-1", "1.0"))


def test_an_uninstall_waits_for_the_other_services_live_rollouts_unless_the_host_is_admitted() raises:
    """stages.rs:857-860: another package's rollout that is live (a host updates it) and the coordinator's one live
    rollout at a time hold an uninstall `RolloutElsewhere`; a host admitted to its move goes past it."""
    var services = _services(_package("app", 1), _leaving("old", 1))
    var wants = _wants("app", desired("2.0", 0, 0))
    var f = _slot_fleet(True)
    assert_equal(_decide(services, wants, "old", f), _gate(Gate.ROLLOUT_ELSEWHERE))
    f.moves.begin(id("h"), GroupName.parse(String(GRP)))
    f.moves.admit(id("h"), SMap[Version]())
    assert_equal(_decide(services, wants, "old", f), _uninstall_of("uninstall-1", "1.0"))


# ---- the order of installs of a host group -----------------------------------------------------------


def _packages() raises -> Services:
    """`first`, listed before `second`."""
    return _services(_package("first", 2), _package("second", 1))


def _install_fleet(first_beat: Heartbeat, listed_first: Bool = True, seen: Int = NOW) raises -> Fleet:
    """`h` of the group with `first` as `first_beat` says and `second` listed but not run; its agent takes installs."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("first", id("h"), "grp", first_beat.copy(), seen)
    f.record_named_in("second", id("h"), "grp", _absent("1.0"), seen)
    var listed: List[String] = ["second"]
    if listed_first:
        listed.append("first")
    _node(f, "h", String(GRP), [String(INSTALL_FEATURE)], listed, seen)
    return f^


def _of_second(f: Fleet, now: Int = NOW) raises -> Decision:
    return _decide(_packages(), _both_wanted("first", "second", desired("2.0", 0, 0)), "second", f, now)


def test_a_package_waits_for_an_earlier_one_that_is_not_installed() raises:
    """install_order.rs:57-70, decide.rs:403-406: the package listed first, staged but not run, holds the second back
    (`InstallOrder`) and is itself ordered its install; once it runs, the second is ordered too.

    Catches: the check made after the plan's gate, or against the wrong side of the priorities.
    """
    var f = _install_fleet(_absent("1.0"))
    var wants = _both_wanted("first", "second", desired("2.0", 0, 0))
    assert_equal(_of_second(f), _gate(Gate.INSTALL_ORDER))
    assert_equal(_decide(_packages(), wants, "first", f), _install("2.0"))
    var second_def = _packages().get("second").value().copy()
    assert_true(waits(_packages(), second_def, wants, native(f, wants), id("h"), NOW))
    assert_equal(_of_second(_install_fleet(beat("1.0"))), _install("2.0"))


def test_a_package_the_host_runs_excluded_or_not_listed_is_installed_as_the_fleet_reads_it() raises:
    """decide.rs:446-455: `installed_on` counts the beat of a host an operator excluded from the earlier package, which
    the service's own hosts leave out; a package the host's last beat no longer lists is not installed; an excluded host
    that runs nothing of the package still holds the later one back."""
    var excluded = _install_fleet(beat("1.0"))
    excluded.record_outside_in("first", id("h"), "grp", beat("1.0"), NOW)
    _marks_with(excluded, "", "first", "h")
    assert_equal(_of_second(excluded), _install("2.0"))
    var staged = Fleet(0, QUIET_START)
    staged.record_named_in("second", id("h"), "grp", _absent("1.0"), NOW)
    staged.record_outside_in("first", id("h"), "grp", _absent("1.0"), NOW)
    _node(staged, "h", String(GRP), [String(INSTALL_FEATURE)], ["first", "second"])
    _marks_with(staged, "", "first", "h")
    assert_equal(_of_second(staged), _gate(Gate.INSTALL_ORDER))
    assert_equal(_of_second(_install_fleet(beat("1.0"), listed_first=False)), _gate(Gate.INSTALL_ORDER))


def test_an_earlier_package_the_host_cannot_be_ordered_holds_nothing_back() raises:
    """install_order.rs:106-129: the earlier package with no desired state, with no list for the host's platform, or no
    build its daemon lists is no word for the host to act on: the later package is ordered. A halt holds it back
    even then."""
    var f = _install_fleet(_absent("1.0"))
    var wants = _wants("second", desired("2.0", 0, 0))
    assert_equal(_decide(_packages(), wants, "second", f), _install("2.0"))
    var halted = f.copy()
    var marks = halted.marks()
    marks.group_halted.put(String(GRP), sset_of(["first"]))
    halted.set_marks(marks^)
    assert_equal(_decide(_packages(), wants, "second", halted), _gate(Gate.INSTALL_ORDER))
    var both = _both_wanted("first", "second", desired("2.0", 0, 0))
    var p = native(f, both)
    var no_target = Release()
    no_target.targets.put("linux-arm64", _list_of(apt_entry(1)))
    p.picks.keep_one("first", version("2.0"), no_target^)
    assert_equal(raw_why(_packages(), both, "second", p, id("h"), NOW), _install("2.0"))
    var other = native(f, both)
    var no_build = Release()
    no_build.targets.put("linux-x86_64", _list_of(PickEntry(String("snap"), digest(1))))
    other.picks.keep_one("first", version("2.0"), no_build^)
    assert_equal(raw_why(_packages(), both, "second", other, id("h"), NOW), _install("2.0"))
    var halted_both = native(halted, both)
    assert_equal(raw_why(_packages(), both, "second", halted_both, id("h"), NOW), _gate(Gate.INSTALL_ORDER))


def test_the_install_of_an_earlier_package_the_host_declined_holds_nothing_back_whatever_the_time() raises:
    """install_order.rs:112-128: the earlier package whose install the host declined at its desired version holds
    nothing back while the deferral stands (`now` is not read), and not after it ended; a deferral of another version is no
    decline of this one.

    Catches: the deferral read against `now`, which lets a host that declined be held on its expired wait.
    """
    var active = _install_fleet(_deferring(_absent("1.0"), "2.0"))
    assert_equal(_of_second(active), _install("2.0"))
    var expired = _install_fleet(_deferring(_absent("1.0"), "2.0"))
    expired.record_named_in("first", id("h"), "grp", _absent("1.0"), LATER)
    expired.record_named_in("second", id("h"), "grp", _absent("1.0"), LATER)
    _node(expired, "h", String(GRP), [String(INSTALL_FEATURE)], ["first", "second"], LATER)
    assert_equal(_of_second(expired, LATER), _install("2.0"))
    var never = _install_fleet(_absent("1.0"), True, LATER)
    assert_equal(_of_second(never, LATER), _gate(Gate.INSTALL_ORDER))
    var another = _install_fleet(_deferring(_absent("1.0"), "1.5"))
    assert_equal(_of_second(another), _gate(Gate.INSTALL_ORDER))


def test_waits_among_reads_the_deferral_but_not_the_clock() raises:
    """install_order.rs:57-70,100-129: the same fleet, asked at two times either side of the end of the deferral, says
    the install does not wait; with no deferral it waits at both. A service of the rollout file, an earlier package of
    a lower priority and one that runs on no role never hold an install back."""
    var wants = _both_wanted("first", "second", desired("2.0", 0, 0))
    var first = _packages().get("first").value().copy()
    var second = _packages().get("second").value().copy()
    var group = List[GroupPackage]()
    group.append(GroupPackage(first.copy(), Optional[Desired](desired("2.0", 0, 0))))
    group.append(GroupPackage(second.copy(), Optional[Desired](desired("2.0", 0, 0))))
    var declined = native(_install_fleet(_deferring(_absent("1.0"), "2.0")), wants)
    assert_false(waits_among(group, second, declined, id("h"), NOW))
    assert_false(waits_among(group, second, declined, id("h"), LATER))
    var plain = native(_install_fleet(_absent("1.0")), wants)
    assert_true(waits_among(group, second, plain, id("h"), NOW))
    assert_true(waits_among(group, second, plain, id("h"), LATER))
    assert_false(waits_among(group, first, plain, id("h"), NOW))
    assert_false(waits_among(group, kbf_def(), plain, id("h"), NOW))
    var leaving = _leaving("x", 1)
    leaving.priority = 5
    var more = List[GroupPackage]()
    more.append(GroupPackage(leaving^, Optional[Desired](desired("2.0", 0, 0))))
    assert_false(waits_among(more, second, plain, id("h"), NOW))


# ---- the moves ------------------------------------------------------------------------------------------


def _move_fleet(
    app_beat: Heartbeat, lists_old: Bool = True, hold_old: Bool = False, exclude_old: Bool = False
) raises -> Fleet:
    """`h` of the group, which runs `app` as `app_beat` says and `old`, an intent of which it has to uninstall."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("app", id("h"), "grp", app_beat.copy(), NOW)
    f.record_named_in("old", id("h"), "grp", beat("1.0"), NOW)
    var listed: List[String] = ["app"]
    if lists_old:
        listed.append("old")
    _node(f, "h", String(GRP), [String(INSTALL_FEATURE)], listed)
    _intent(f, "old", 1)
    var held = String("")
    var excluded = String("")
    if hold_old:
        held = String("old")
    if exclude_old:
        excluded = String("old")
    _marks_with(f, held, excluded, "h")
    return f^


def _moving(mut f: Fleet, app_version: String) raises:
    """`h` moving into the group, admitted to `app` at `app_version`."""
    f.moves.begin(id("h"), GroupName.parse(String(GRP)))
    var admitted = SMap[Version]()
    admitted.put("app", version(app_version))
    f.moves.admit(id("h"), admitted^)


def test_a_host_held_by_its_move_is_told_moving_before_anything_about_its_membership() raises:
    """decide.rs:358-360: a host of a group's package whose move has not admitted it is `Moving`, though an operator
    excluded it, it has no desired state or an uninstall intent; after the move it is `NoDesired` or `NotAMember`."""
    var services = _services(_package("app", 2), _leaving("old", 1))
    var f = _move_fleet(beat("1.0"))
    _marks_with(f, "", "app", "h")
    f.moves.begin(id("h"), GroupName.parse(String(GRP)))
    var wants = _wants("app", desired("2.0", 0, 0))
    assert_equal(_decide(services, wants, "app", f), _gate(Gate.MOVING))
    assert_equal(_decide(services, SMap[Desired](), "app", f), _gate(Gate.MOVING))
    var leaving = _move_fleet(beat("1.0"))
    leaving.moves.begin(id("h"), GroupName.parse(String(GRP)))
    assert_equal(_decide(services, SMap[Desired](), "old", leaving), _gate(Gate.MOVING))
    f.moves.drop(id("h"))
    assert_equal(_decide(services, wants, "app", f), _skip(Skip.NOT_A_MEMBER))
    assert_equal(_decide(services, SMap[Desired](), "app", f), _skip(Skip.NO_DESIRED))
    leaving.moves.drop(id("h"))
    assert_equal(_decide(services, SMap[Desired](), "old", leaving), _uninstall_of("uninstall-1", "1.0"))


def test_a_service_of_the_rollout_file_is_not_held_by_a_move() raises:
    """decide.rs:358: only a definition made for a group is held `Moving`; the legacy service's host is decided by its
    rules."""
    var f = _one("d1", "daemon", beat("1.0"))
    f.moves.begin(id("d1"), GroupName.parse(String(GRP)))
    assert_equal(_ask(f, desired("2.0", 0, 0)), _update("2.0"))


def test_a_host_admitted_is_held_while_its_facts_are_pending() raises:
    """moving.rs:114-120, decide.rs:358: an admitted host whose daemon has not reported the generation of its facts is
    `Moving`; once it has, the host is ordered."""
    var services = _services(_package("app", 2), _leaving("old", 1))
    var wants = _wants("app", desired("2.0", 0, 0))
    var f = _move_fleet(beat("1.0"), lists_old=False)
    _moving(f, "2.0")
    f.moves.await_facts(id("h"), True)
    assert_equal(_decide(services, wants, "app", f), _gate(Gate.MOVING))
    f.moves.await_facts(id("h"), False)
    assert_equal(_decide(services, wants, "app", f), _update("2.0"))


def test_an_admitted_host_waits_for_its_uninstalls_after_the_rules_before_the_plan() raises:
    """decide.rs:399-402, moving.rs:175-186: the host's installs and updates are `Moving` while an uninstall of a package
    it lists is pending; not when the host does not list it, an operator holds or excluded it; and a host already up to
    date is `UpToDate`, the rules before the plan coming first."""
    var services = _services(_package("app", 2), _leaving("old", 1))
    var wants = _wants("app", desired("2.0", 0, 0))
    var pending = _move_fleet(beat("1.0"))
    _moving(pending, "2.0")
    assert_equal(_decide(services, wants, "app", pending), _gate(Gate.MOVING))
    var unlisted = _move_fleet(beat("1.0"), lists_old=False)
    _moving(unlisted, "2.0")
    assert_equal(_decide(services, wants, "app", unlisted), _update("2.0"))
    var held = _move_fleet(beat("1.0"), hold_old=True)
    _moving(held, "2.0")
    assert_equal(_decide(services, wants, "app", held), _update("2.0"))
    var excluded = _move_fleet(beat("1.0"), exclude_old=True)
    _moving(excluded, "2.0")
    assert_equal(_decide(services, wants, "app", excluded), _update("2.0"))
    var current = _move_fleet(beat("2.0"))
    _moving(current, "2.0")
    assert_equal(_decide(services, wants, "app", current), _skip(Skip.UP_TO_DATE))


def test_a_host_admitted_at_the_desired_version_goes_past_the_plans_gate() raises:
    """decide.rs:408-413: a host admitted to the plan at this version has its place and is not held by the plan's
    gate; admitted at another version, or not moving, it is `NoSlot` as any host of the full role."""
    var app = _package("app", 1)
    var stages = List[RawStage]()
    stages.append(RawStage.of_percent(100))
    app.plan = Plan.read(Optional[List[RawStage]](stages^), Optional[Canary]())
    var services = _services(app, _leaving("old", 1))
    var wants = _wants("app", desired("2.0", 0, 0))
    var f = Fleet(0, QUIET_START)
    f.record_named_in("app", id("h"), "grp", beat("1.0"), NOW)
    f.record_named_in("app", id("o"), "grp", with_update(beat("1.0"), "2.0"), NOW)
    _node(f, "h", String(GRP), List[String](), ["app"])
    _node(f, "o", String(GRP), List[String](), ["app"])
    assert_equal(_decide(services, wants, "app", f), _gate(Gate.NO_SLOT))
    var other = f.copy()
    _moving(other, "1.5")
    assert_equal(_decide(services, wants, "app", other), _gate(Gate.NO_SLOT))
    _moving(f, "2.0")
    assert_equal(_decide(services, wants, "app", f), _update("2.0"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
