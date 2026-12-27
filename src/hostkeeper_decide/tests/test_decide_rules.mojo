# =============================================================================
# test_decide_rules.mojo -- the order of the decision's rules, and the traps in it.
# =============================================================================
#
# New behaviour tests (no Rust test pins them) of the rules of crates/hostkeeper-coordinator/src/decide.rs and halt.rs,
# each derived from the Rust code on main (the file and line are in the docstring of the test):
#
#   - `consider`'s rules, each reached when the rules before it pass: a host failing every rule at once is told the first,
#     and the host that mends it is told the next; the picks, the rollback, the failure and the deferral after them;
#   - `NoDesired` before `NotAMember`, a host the service has no word of, the install of a host that lists every service;
#   - the uninstall path: its rules in their order, the deferral keyed by the version the host runs, the order id a
#     failure must name;
#   - the halt wrapper: a host's own halt is `StaleHaltHere` only above the generation issued (strictly).
#
# The decision of a host group (the order of installs, the moves, the uninstalls of a group) is test_decide_groups.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_wire import (
    DeferredReport,
    Health,
    Heartbeat,
    LocalHalt,
    OrderId,
    Outcome,
    PackageDigest,
    Platform,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_decide.assignment import Entry, ServiceAssignments
from hostkeeper_decide.consts import (
    FORCE_ROLLBACK_FEATURE,
    HEARTBEAT_V2,
    INSTALL_FEATURE,
    QUIET_START,
    TARGET_FEATURE,
)
from hostkeeper_decide.decide import decide_why as raw_why
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.halt_decide import decide as halt_decide
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import HaltReport, HaltScope, HoldMark, HoldScope
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.picks_state import Heard, PickEntry, Release
from hostkeeper_decide.testing import (
    LEGACY,
    HostSpec,
    apt_entry,
    beat,
    decide_marked,
    decide_why,
    desired,
    digest,
    fleet,
    id,
    kbf_services,
    native,
    version,
)
from hostkeeper_decide.testing import updating as with_update

comptime NOW: Int = 1_000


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


def _failed_by(var b: Heartbeat, target: String, reason: String = "", order_id: String = "") raises -> Heartbeat:
    """`b`, whose last update to `target` failed for `reason` and ended the order `order_id` (each when named)."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    if reason.byte_length() > 0:
        report.reason = Optional[Token](_token(reason))
    if order_id.byte_length() > 0:
        report.order_id = OrderId.parse(order_id)
    b.last_update = Optional[UpdateResult](report^)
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


def _ask_picked(p: Fleet, want: Desired, host: String = "d1") raises -> Decision:
    """The same over the fleet `p`, which the test has made picked (and changed) itself."""
    return raw_why(kbf_services(), _wants(String(LEGACY), want), String(LEGACY), p, id(host), NOW)


def _node(
    mut f: Fleet, host: String, role_name: String, features: List[String], listed: List[String], seen: Int = NOW
) raises:
    """The node of `host`: what its last heartbeat said of it as a whole."""
    var node = Node(role_name, Platform.LINUX_X86_64, seen)
    node.features = features.copy()
    for i in range(len(listed)):
        node.announced.put(listed[i], Health.HEALTHY)
    f.note_node(id(host), node^)


def _drop_feature(mut f: Fleet, host: String, feature: String) raises:
    """The node of `host` without `feature`, which `native` always announces."""
    var found = f.node(id(host))
    var node = found.take()
    var kept = List[String]()
    for i in range(len(node.features)):
        if node.features[i] != feature:
            kept.append(node.features[i])
    node.features = kept^
    f.note_node(id(host), node^)


def _marks_with(mut f: Fleet, hold_on: String, excluded: String, host: String) raises:
    """A hold of `hold_on` on `host` (when named) and the exclusion of `host` from `excluded` (when named)."""
    var marks = f.marks()
    if hold_on.byte_length() > 0:
        marks.holds.append(HoldMark(hold_on, HoldScope.host(host)))
    if excluded.byte_length() > 0:
        _ = marks.excluded.add(pair_key(excluded, host))
    f.set_marks(marks^)


# ---- consider: the rules before the plan, in their order ---------------------------------------------


def _consider_fleet(
    held: Bool = False,
    quiet: Bool = False,
    below: Bool = False,
    is_updating: Bool = False,
    cordoned: Bool = False,
    maintenance: Bool = False,
) raises -> Fleet:
    """A daemon `d1` running 1.0, failing the rules named."""
    var f = Fleet(NOW if quiet else 0, QUIET_START)
    var b: Heartbeat
    if is_updating:
        b = with_update(beat("1.0"), "2.0")
    else:
        b = beat("1.0")
    f.record_named_in(String(LEGACY), id("d1"), "daemon", b^, NOW)
    var marks = f.marks()
    if held:
        marks.holds.append(HoldMark(String(LEGACY), HoldScope.host("d1")))
    if below:
        var entries = ServiceAssignments()
        entries.role_min_versions.put("daemon", version("3.0"))
        marks.assignments.put(String(LEGACY), entries^)
    if cordoned:
        _ = marks.cordoned_for_repair.add("d1")
    if maintenance:
        _ = marks.in_maintenance.add("d1")
    f.set_marks(marks^)
    return f^


def _marked(f: Fleet, bad_two: Bool) raises -> Decision:
    """The decision for `d1` of 2.0, with 2.0 marked bad when `bad_two`."""
    var bad = List[Version]()
    if bad_two:
        bad.append(version("2.0"))
    var d = desired("2.0", 0, 0)
    return decide_marked(
        kbf_services(), _wants(String(LEGACY), d), bad, String(LEGACY), f, id("d1"), NOW
    )


def test_the_rules_before_the_plan_are_named_in_their_order() raises:
    """decide.rs:528-571: a host failing the hold, the quiet start, a bad version, the minimum version, an update of its
    own, the repair cordon and a maintenance turn all at once is told the hold; each rule mended, the next is told, and
    with none left the host is ordered the update.

    Catches: two of these rules swapped.
    """
    var held = _consider_fleet(True, True, True, True, True, True)
    assert_equal(_marked(held, True), _gate(Gate.HELD))
    var quiet = _consider_fleet(False, True, True, True, True, True)
    assert_equal(_marked(quiet, True), _gate(Gate.QUIET))
    var bad = _consider_fleet(False, False, True, True, True, True)
    assert_equal(_marked(bad, True), _gate(Gate.BAD))
    assert_equal(_marked(bad, False), _gate(Gate.BELOW_MIN_VERSION))
    var floor = _consider_fleet(False, False, False, True, True, True)
    assert_equal(_marked(floor, False), _gate(Gate.UPDATING))
    var cordon = _consider_fleet(False, False, False, False, True, True)
    assert_equal(_marked(cordon, False), _gate(Gate.CORDONED_FOR_REPAIR))
    var busy = _consider_fleet(False, False, False, False, False, True)
    assert_equal(_marked(busy, False), _gate(Gate.BUSY_ELSEWHERE))
    var clean = _consider_fleet()
    assert_equal(_marked(clean, False), _update("2.0"))


def test_a_minimum_version_at_or_below_the_desired_one_holds_nothing() raises:
    """decide.rs:532-537: only a floor above the desired version is `BelowMinVersion`; a floor equal to it is not."""
    var f = _consider_fleet(below=True)
    var marks = f.marks()
    var entries = ServiceAssignments()
    entries.role_min_versions.put("daemon", version("2.0"))
    marks.assignments.put(String(LEGACY), entries^)
    f.set_marks(marks^)
    assert_equal(_marked(f, False), _update("2.0"))


def test_a_host_busy_in_a_maintenance_turn_is_busy_elsewhere_though_nothing_else_runs() raises:
    """decide.rs:546-549: the second half of the busy rule: a maintenance turn alone, no other service updating."""
    var f = _one("d1", "daemon", beat("1.0"))
    var marks = f.marks()
    _ = marks.in_maintenance.add("d1")
    f.set_marks(marks^)
    assert_equal(_ask(f, desired("2.0", 0, 0)), _gate(Gate.BUSY_ELSEWHERE))


def test_an_absent_host_is_not_up_to_date_and_cannot_install_without_the_feature() raises:
    """decide.rs:480,551-556: a host that lists the service as absent at the desired version is not `UpToDate` (nothing
    runs), and a daemon that announced no install is `Unsupported`; the same version running is `UpToDate`."""
    var d = desired("2.0", 0, 0)
    assert_equal(_ask(_one("d1", "daemon", _absent("2.0")), d), _skip(Skip.UNSUPPORTED))
    assert_equal(_ask(_one("d1", "daemon", beat("2.0")), d), _skip(Skip.UP_TO_DATE))


def test_a_pick_that_finds_no_entry_is_named_before_the_failure_of_the_host() raises:
    """decide.rs:558-560,564: the installer the host runs is one the release no longer lists: `InstallerDropped`, though
    the host also failed the version (`FailedHere` is after the picks)."""
    var d = desired("2.0", 0, 0)
    var f = _one("d1", "daemon", _failed_by(beat("1.0"), "2.0"))
    var p = native(f, _wants(String(LEGACY), d))
    assert_equal(_ask_picked(p, d), _skip(Skip.FAILED_HERE))
    var running = SMap[String]()
    running.put(String(LEGACY), "snap")
    var heard = Heard.of(["apt"], running^)
    p.picks.hear("d1", heard.take())
    assert_equal(_ask_picked(p, d), _skip(Skip.INSTALLER_DROPPED))


def test_a_release_without_a_list_for_the_platform_is_no_target_before_the_rollback_and_the_failure() raises:
    """decide.rs:558-564: a release with no list for the host's platform holds as `NoTarget`, before the rollback a
    daemon without `force-rollback-v1` cannot take and before the failed update."""
    var d = desired("2.0", 0, 0)
    var f = _one("d1", "daemon", _failed_by(beat("3.0"), "2.0"))
    var p = native(f, _wants(String(LEGACY), d))
    _drop_feature(p, "d1", String(FORCE_ROLLBACK_FEATURE))
    assert_equal(_ask_picked(p, d), _skip(Skip.UNSUPPORTED))
    var release = Release()
    release.targets.put("linux-arm64", _list_of(apt_entry(1)))
    p.picks.keep_one(String(LEGACY), version("2.0"), release^)
    assert_equal(_ask_picked(p, d), _skip(Skip.NO_TARGET))


def test_a_version_with_no_release_kept_is_no_build_for_host() raises:
    """decide.rs:558-560, picks.rs pick: a desired version the fleet keeps no release of picks no host a build, and says
    so before the failed update."""
    var f = _one("d1", "daemon", _failed_by(beat("1.0"), "2.0"))
    var p = native(f, _wants(String(LEGACY), desired("9.0", 0, 0)))
    assert_equal(_ask_picked(p, desired("2.0", 0, 0)), _skip(Skip.NO_BUILD_FOR_HOST))


def test_a_daemon_whose_installer_list_is_not_read_holds_as_not_a_member() raises:
    """decide.rs:484-485,558: the coordinator has read no list of the daemon's installers: the pick says
    `NotAMember`, though the host heartbeated and failed the version."""
    var d = desired("2.0", 0, 0)
    var f = _one("d1", "daemon", _failed_by(beat("1.0"), "2.0"))
    var p = native(f, _wants(String(LEGACY), d))
    p.picks.forget("d1")
    assert_equal(_ask_picked(p, d), _skip(Skip.NOT_A_MEMBER))


def test_an_entry_with_no_package_digest_is_no_digest() raises:
    """decide.rs:561: an install whose picked entry carries no digest that parses orders nothing: `NoDigest`."""
    var d = desired("2.0", 0, 0)
    var f = _one("d1", "daemon", _absent("1.0"))
    _node(f, "d1", "daemon", [String(INSTALL_FEATURE)], [String(LEGACY)])
    var p = native(f, _wants(String(LEGACY), d))
    assert_equal(_ask_picked(p, d), _install("2.0"))
    var release = Release()
    release.targets.put("linux-x86_64", _list_of(PickEntry(String("apt"), String("not-a-digest"))))
    p.picks.keep_one(String(LEGACY), version("2.0"), release^)
    assert_equal(_ask_picked(p, d), _skip(Skip.NO_DIGEST))


def _rollback_fleet(failed: Bool, deferred: Bool) raises -> Fleet:
    """`d1` running 3.0, behind a desired 2.0 (a rollback), that failed 2.0 and declined it as asked."""
    var b = beat("3.0")
    if failed:
        b = _failed_by(b^, "2.0")
    if deferred:
        b = _deferring(b^, "2.0")
    return _one("d1", "daemon", b^)


def test_the_rollback_failure_and_deferral_rules_are_named_in_their_order() raises:
    """decide.rs:526-527,563-570: a rollback to a daemon that did not announce `force-rollback-v1` is `Unsupported`;
    announced, the failed update is `FailedHere`; with that mended, the open deferral is `Deferred`; with that mended, the
    rollback is ordered as an update.

    Catches: `FailedHere` and `Deferred` swapped, or the rollback rule read after them.
    """
    var d = desired("2.0", 0, 0)
    var both = native(_rollback_fleet(True, True), _wants(String(LEGACY), d))
    _drop_feature(both, "d1", String(FORCE_ROLLBACK_FEATURE))
    assert_equal(_ask_picked(both, d), _skip(Skip.UNSUPPORTED))
    assert_equal(_ask(_rollback_fleet(True, True), d), _skip(Skip.FAILED_HERE))
    assert_equal(_ask(_rollback_fleet(False, True), d), _skip(Skip.DEFERRED))
    assert_equal(_ask(_rollback_fleet(False, False), d), _update("2.0"))


def test_a_refusal_of_a_rollback_as_an_update_is_no_failure_of_the_version() raises:
    """decide.rs:502-508, force_rollback.rs refused_as_update: a failed update to a version below the running one with
    the reason `below_running` is the old daemon's refusal of the `update`: the host is ordered the rollback. Another
    reason, or a version not below the running one, is a failure."""
    var d = desired("2.0", 0, 0)
    var refused = _failed_by(beat("3.0"), "2.0", reason="below_running")
    assert_equal(_ask(_one("d1", "daemon", refused^), d), _update("2.0"))
    var other = _failed_by(beat("3.0"), "2.0", reason="disk_full")
    assert_equal(_ask(_one("d1", "daemon", other^), d), _skip(Skip.FAILED_HERE))
    var above = _failed_by(beat("1.0"), "2.0", reason="below_running")
    assert_equal(_ask(_one("d1", "daemon", above^), d), _skip(Skip.FAILED_HERE))


def test_a_deferral_holds_until_its_backoff_ends() raises:
    """decide.rs:565-569: the open deferral of the desired version holds the host while `now` is before its end (the
    recorded time plus the default backoff of 300 seconds), and not at it."""
    var d = desired("2.0", 0, 0)
    var f = _one("d1", "daemon", _deferring(beat("1.0"), "2.0"))
    assert_equal(_ask(f, d, "d1", NOW + 299), _skip(Skip.DEFERRED))
    assert_equal(_ask(f, d, "d1", NOW + 300), _update("2.0"))
    var other = _one("d1", "daemon", _deferring(beat("1.0"), "3.0"))
    assert_equal(_ask(other, d), _update("2.0"))


def test_no_desired_state_is_named_before_a_host_that_is_not_a_member() raises:
    """decide.rs:368-373: a service with no desired state is `NoDesired` whoever asks, a host that is no member
    included; with a desired state the same host is `NotAMember`."""
    var f = _one("d1", "daemon", beat("1.0"))
    _marks_with(f, "", String(LEGACY), "d1")
    assert_equal(decide_why(kbf_services(), SMap[Desired](), String(LEGACY), f, id("d1"), NOW), _skip(Skip.NO_DESIRED))
    assert_equal(_ask(f, desired("2.0", 0, 0)), _skip(Skip.NOT_A_MEMBER))
    assert_equal(decide_why(kbf_services(), SMap[Desired](), String(LEGACY), f, id("d9"), NOW), _skip(Skip.NO_DESIRED))
    assert_equal(_ask(f, desired("2.0", 0, 0), "d9"), _skip(Skip.NOT_A_MEMBER))


def test_a_host_with_no_word_of_the_service_is_a_member_only_if_its_agent_lists_every_service() raises:
    """decide.rs:471-478: a host the service has no word of is not a member for an agent that did not announce
    `heartbeat-v2`; for one that did, whose list says it does not run the service, it is ordered the install."""
    var d = desired("2.0", 0, 0)
    var old = Fleet(0, QUIET_START)
    _node(old, "d2", "daemon", [String(INSTALL_FEATURE), String(TARGET_FEATURE)], List[String]())
    assert_equal(_ask(old, d, "d2"), _skip(Skip.NOT_A_MEMBER))
    var every = Fleet(0, QUIET_START)
    var features: List[String] = [String(HEARTBEAT_V2), String(INSTALL_FEATURE), String(TARGET_FEATURE)]
    _node(every, "d2", "daemon", features, List[String]())
    var heard = Heard.of(["apt"], SMap[String]())
    every.picks.hear("d2", heard.take())
    assert_equal(_ask(every, d, "d2"), _install("2.0"))


# ---- the uninstall path -------------------------------------------------------------------------------


def _uninstall_fleet(
    held: Bool = False,
    quiet: Bool = False,
    is_updating: Bool = False,
    cordoned: Bool = False,
    maintenance: Bool = False,
    install: Bool = True,
    failed: Int = 0,
    deferred: String = "",
    listed: Bool = True,
    excluded: Bool = False,
) raises -> Fleet:
    """`d1` of the legacy service, running 1.0, left out of it by an assignment and ordered by `uninstall-7` to uninstall
    it; `failed` is 1 for a failed update that names that order, 2 for one that names another, 3 for one that names none,
    and `deferred` the version it declined."""
    var f = Fleet(NOW if quiet else 0, QUIET_START)
    var b = beat("1.0")
    if is_updating:
        b = with_update(b^, "2.0")
    if failed == 1:
        b = _failed_by(b^, "1.0", order_id="uninstall-7")
    elif failed == 2:
        b = _failed_by(b^, "1.0", order_id="uninstall-6")
    elif failed == 3:
        b = _failed_by(b^, "1.0")
    if deferred.byte_length() > 0:
        b = _deferring(b^, deferred)
    f.record_named_in(String(LEGACY), id("d1"), "daemon", b^, NOW)
    var features = List[String]()
    if install:
        features.append(String(INSTALL_FEATURE))
    var names = List[String]()
    if listed:
        names.append(String(LEGACY))
    _node(f, "d1", "daemon", features, names)
    var marks = f.marks()
    var entries = ServiceAssignments()
    entries.hosts.put("d1", Entry.EXCLUDE)
    entries.uninstall.put("d1", UInt64(7))
    marks.assignments.put(String(LEGACY), entries^)
    if held:
        marks.holds.append(HoldMark(String(LEGACY), HoldScope.host("d1")))
    if cordoned:
        _ = marks.cordoned_for_repair.add("d1")
    if maintenance:
        _ = marks.in_maintenance.add("d1")
    if excluded:
        _ = marks.excluded.add(pair_key(String(LEGACY), "d1"))
    f.set_marks(marks^)
    return f^


def _uninstall_of_d1(f: Fleet, now: Int = NOW) raises -> Decision:
    """The decision about `kbf` for `d1`, with no desired state of any service."""
    return decide_why(kbf_services(), SMap[Desired](), String(LEGACY), f, id("d1"), now)


def test_a_host_left_out_of_a_service_with_an_uninstall_intent_is_ordered_to_uninstall() raises:
    """decide.rs:362-367,652-655: a host not assigned the service, with an intent for it, is ordered the uninstall by its
    order id, naming the version it runs, with no desired state of the service at all (the uninstall comes before
    `NoDesired`)."""
    assert_equal(_uninstall_of_d1(_uninstall_fleet()), _uninstall_of("uninstall-7", "1.0"))


def test_an_excluded_host_or_one_that_does_not_list_the_service_is_not_ordered_to_uninstall() raises:
    """decide.rs:362-364,603-608: a host an operator excluded from the service is no uninstall (and, with no desired
    state, `NoDesired`); one whose last beat does not list the service is `NotAMember`."""
    assert_equal(_uninstall_of_d1(_uninstall_fleet(excluded=True)), _skip(Skip.NO_DESIRED))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(listed=False)), _skip(Skip.NOT_A_MEMBER))


def test_the_uninstall_rules_are_named_in_their_order() raises:
    """decide.rs:615-642: the hold, the quiet start, an update of its own, the repair cordon, a maintenance turn and an
    agent that takes no install are named in that order for an uninstall; with none left it is ordered."""
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(True, True, True, True, True, False)), _gate(Gate.HELD)
    )
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(False, True, True, True, True, False)), _gate(Gate.QUIET)
    )
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(False, False, True, True, True, False)), _gate(Gate.UPDATING)
    )
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(False, False, False, True, True, False)),
        _gate(Gate.CORDONED_FOR_REPAIR),
    )
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(False, False, False, False, True, False)), _gate(Gate.BUSY_ELSEWHERE)
    )
    assert_equal(
        _uninstall_of_d1(_uninstall_fleet(False, False, False, False, False, False)), _skip(Skip.UNSUPPORTED)
    )
    assert_equal(_uninstall_of_d1(_uninstall_fleet()), _uninstall_of("uninstall-7", "1.0"))


def test_an_uninstall_failure_and_deferral_are_named_after_the_install_feature() raises:
    """decide.rs:627-637: an agent that takes no install is `Unsupported` before the failed uninstall, which is
    `FailedHere` before the declined one, which is `Deferred`."""
    assert_equal(_uninstall_of_d1(_uninstall_fleet(install=False, failed=1, deferred="1.0")), _skip(Skip.UNSUPPORTED))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(failed=1, deferred="1.0")), _skip(Skip.FAILED_HERE))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(deferred="1.0")), _skip(Skip.DEFERRED))


def test_only_a_failure_that_names_this_uninstall_holds_it() raises:
    """decide.rs:609-614: the failed report must carry this uninstall's order id; one that names another order, or
    none, is no failure of it."""
    assert_equal(_uninstall_of_d1(_uninstall_fleet(failed=2)), _uninstall_of("uninstall-7", "1.0"))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(failed=3)), _uninstall_of("uninstall-7", "1.0"))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(failed=1)), _skip(Skip.FAILED_HERE))


def test_an_uninstall_deferral_is_keyed_by_the_version_the_host_runs() raises:
    """decide.rs:632-637: the host declined the uninstall while running 1.0: a deferral of 1.0 holds it until the
    backoff ends (not at its end); a deferral of any other version holds nothing.

    Catches: the deferral looked up under the desired version, which an uninstall has none of.
    """
    var held = _uninstall_fleet(deferred="1.0")
    assert_equal(_uninstall_of_d1(held, NOW + 299), _skip(Skip.DEFERRED))
    assert_equal(_uninstall_of_d1(held, NOW + 300), _uninstall_of("uninstall-7", "1.0"))
    assert_equal(_uninstall_of_d1(_uninstall_fleet(deferred="2.0")), _uninstall_of("uninstall-7", "1.0"))


# ---- the halt wrapper ------------------------------------------------------------------------------------


def _halted_fleet(generation: Int) raises -> Fleet:
    """`d1` of the legacy service, behind 2.0, holding a halt of its own of `generation`."""
    var b = beat("1.0")
    b.local_halt = Optional[LocalHalt](LocalHalt(Optional[Token](), UInt64(generation), Optional[UInt64]()))
    return native(_one("d1", "daemon", b^), _wants(String(LEGACY), desired("2.0", 0, 0)))


def _under_halt(
    f: Fleet, scope: Optional[HaltScope], issued: Int, bad_two: Bool, with_want: Bool = True
) raises -> Decision:
    """`halt.rs decide` for `d1`: whom the halt holds, the generation issued and whether 2.0 is marked bad."""
    var bad = List[Version]()
    if bad_two:
        bad.append(version("2.0"))
    var wants = SMap[Desired]()
    if with_want:
        wants = _wants(String(LEGACY), desired("2.0", 0, 0))
    return halt_decide(scope.copy(), UInt64(issued), bad, kbf_services(), wants, String(LEGACY), f, id("d1"), NOW)


def test_a_host_halt_is_stale_only_above_the_generation_issued() raises:
    """halt.rs:667-671: the halt a host holds of its own is `HaltedHere` at the generation this coordinator issued, or
    below it, and `StaleHaltHere` strictly above it.

    Catches: `>=` for `>`, which tells a host that holds the issued generation that its halt is another coordinator's.
    """
    var none = Optional[HaltScope]()
    assert_equal(_under_halt(_halted_fleet(3), none, 3, False), _gate(Gate.HALTED_HERE))
    assert_equal(_under_halt(_halted_fleet(2), none, 3, False), _gate(Gate.HALTED_HERE))
    assert_equal(_under_halt(_halted_fleet(4), none, 3, False), _gate(Gate.STALE_HALT_HERE))
    assert_equal(_under_halt(_halted_fleet(0), none, 0, False), _gate(Gate.HALTED_HERE))
    assert_equal(_under_halt(_halted_fleet(1), none, 0, False), _gate(Gate.STALE_HALT_HERE))


def test_a_host_halt_is_told_before_the_rules_and_a_standing_halt_before_it() raises:
    """halt.rs:659-678: a host's own halt is told whatever the desired state and the versions marked bad say, and a
    standing halt that holds the host is `Halted` before it."""
    var none = Optional[HaltScope]()
    assert_equal(_under_halt(_halted_fleet(1), none, 1, True, False), _gate(Gate.HALTED_HERE))
    assert_equal(_under_halt(_halted_fleet(1), none, 1, True), _gate(Gate.HALTED_HERE))
    var operator = Optional[HaltScope](HaltScope.of(True, List[HaltReport]()))
    assert_equal(_under_halt(_halted_fleet(9), operator, 1, True), _gate(Gate.HALTED))


def test_a_halt_that_names_reports_holds_every_host_at_a_reported_version_and_the_reporters_after() raises:
    """halt.rs:589-640,664-666: a halt raised for a report of 2.0 holds every host while 2.0 or no version is desired;
    once another is, only the host that reported it, the others being decided by the rules (here a version marked bad)."""
    var reports = List[HaltReport]()
    reports.append(HaltReport(String("d2"), version("2.0")))
    var scope = Optional[HaltScope](HaltScope.of(False, reports))
    var f = native(_one("d1", "daemon", beat("1.0")), _wants(String(LEGACY), desired("2.0", 0, 0)))
    assert_equal(_under_halt(f, scope, 0, False), _gate(Gate.HALTED))
    assert_equal(_under_halt(f, scope, 0, False, False), _gate(Gate.HALTED))
    var bad = List[Version]()
    bad.append(version("3.0"))
    var wants = _wants(String(LEGACY), desired("3.0", 0, 0))
    var other = native(_one("d1", "daemon", beat("1.0")), wants)
    var d1 = halt_decide(scope.copy(), UInt64(0), bad, kbf_services(), wants, String(LEGACY), other, id("d1"), NOW)
    assert_equal(d1, _gate(Gate.BAD))
    var d2 = halt_decide(scope.copy(), UInt64(0), bad, kbf_services(), wants, String(LEGACY), other, id("d2"), NOW)
    assert_equal(d2, _gate(Gate.HALTED))


def test_without_a_halt_the_rules_decide_and_only_this_services_halt_is_read() raises:
    """halt.rs:672-677: no standing halt and no halt of the host's own for this service leaves the decision to the rules:
    a version marked bad is `Bad`, else the update; a halt the host holds of another service is not read, and one it
    holds on a record the service no longer counts is."""
    var none = Optional[HaltScope]()
    var f = native(_one("d1", "daemon", beat("1.0")), _wants(String(LEGACY), desired("2.0", 0, 0)))
    assert_equal(_under_halt(f, none, 0, False), _update("2.0"))
    assert_equal(_under_halt(f, none, 0, True), _gate(Gate.BAD))
    var b = beat("1.0")
    b.local_halt = Optional[LocalHalt](LocalHalt(Optional[Token](), UInt64(1), Optional[UInt64]()))
    f.record_named_in("other", id("d1"), "daemon", b.copy(), NOW)
    assert_equal(_under_halt(f, none, 1, False), _update("2.0"))
    var outside = native(_one("d1", "daemon", beat("1.0")), _wants(String(LEGACY), desired("2.0", 0, 0)))
    outside.record_outside_in(String(LEGACY), id("d1"), "daemon", b^, NOW)
    assert_equal(_under_halt(outside, none, 1, False), _gate(Gate.HALTED_HERE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
