# =============================================================================
# test_decide.mojo -- one test per rule of the decision, each with the hosts that make the rule matter.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/decide_tests.rs: the reply a host is given
# (`decide`) and the reason it is held (`decide_why`) over fleets the tests build, at the one fixed
# time `NOW`. The recorded kbf service rolled in one stage (`stages = [100]`) puts every eligible
# host in the stage at once, so only the desired state's per-role limits hold an order there.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_wire import Heartbeat, Outcome, Reply

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import (
    KBF_ENTRY,
    LEGACY,
    HostSpec,
    beat,
    decide,
    decide_in,
    decide_why,
    desired,
    fleet,
    id,
    kbf_def,
    kbf_services,
    last,
    role,
    secs,
    unhealthy,
    updating,
    version,
)

comptime NOW: Int = 1_000


def _update(target: String) raises -> Reply:
    return Reply.update(version(target))


def _same(got: Reply, want: Reply, label: String = "") raises:
    """Reply is not `Writable`: the failed assert names the label alone."""
    assert_true(got == want, label)


def _ask(d: Desired, f: Fleet, host: String) raises -> Reply:
    return decide(d, f, id(host), NOW)


def _kbf_whole() raises -> Services:
    """The recorded kbf service rolled in one stage (`stages = [100]`): every eligible host is in the stage at once,
    so only the desired state's per-role limits (`max_updating`, `min_up`) hold an order."""
    return Services.parse(String(KBF_ENTRY) + "\nstages = [100]\n")


def _whole_wants(d: Desired) -> SMap[Desired]:
    var wants = SMap[Desired]()
    wants.put(String(LEGACY), d.copy())
    return wants^


def _ask_whole(d: Desired, f: Fleet, host: String) raises -> Reply:
    """What `host` is told under `d` when kbf rolls in one stage."""
    return decide_in(_kbf_whole(), _whole_wants(d), String(LEGACY), f, id(host), NOW)


def _why_whole(d: Desired, f: Fleet, host: String) raises -> Decision:
    """Why `host` is held under `d` when kbf rolls in one stage."""
    return decide_why(_kbf_whole(), _whole_wants(d), String(LEGACY), f, id(host), NOW)


def _add(mut hosts: List[HostSpec], name: String, kind: String, var b: Heartbeat):
    hosts.append(HostSpec(name, kind, b^))


def _daemons(var d1: Heartbeat) raises -> Fleet:
    """Two daemons: `d1` with the beat given, `d2` behind at 1.0."""
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", d1^)
    _add(hosts, "d2", "daemon", beat("1.0"))
    return fleet(NOW, hosts)


# Catches: a host that runs an older version than the desired one not being told to update, and a reply that carries
# anything but the desired version.
def test_a_host_behind_the_desired_version_is_told_to_update() raises:
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", beat("1.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "d1"), _update("2.0"))


# Catches: a host that already runs the desired version being told to update.
def test_a_host_at_the_desired_version_is_told_nothing() raises:
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", beat("2.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "d1"), Reply.nothing())


# Catches: a host that is in the middle of an update being told to update again.
def test_a_host_that_is_updating_is_told_nothing() raises:
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", updating(beat("1.0"), "2.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "d1"), Reply.nothing())


# Catches: a host the coordinator has never heard from being told anything.
def test_a_host_that_has_not_heartbeated_is_told_nothing() raises:
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", beat("1.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "d2"), Reply.nothing())


# Catches: the hosts that are updating not being counted, so a second daemon starts while one is updating under a
# daemon limit of one; and the slot not freeing when the update ends. With the default plan the second daemon also
# waits, for the first stage, which one host fills.
def test_a_host_updating_holds_the_slot_of_its_role_until_it_is_done() raises:
    var d = desired("2.0", 1, 1)
    _same(
        _ask(d, _daemons(updating(beat("1.0"), "2.0")), "d2"),
        Reply.nothing(),
        "the first stage holds one of the two hosts",
    )
    d.max_updating.set("daemon", 1)
    _same(
        _ask_whole(d, _daemons(updating(beat("1.0"), "2.0")), "d2"),
        Reply.nothing(),
        "one daemon updating fills a daemon limit of one",
    )
    _same(_ask_whole(d, _daemons(beat("2.0")), "d2"), _update("2.0"))
    d.max_updating.set("daemon", 2)
    _same(
        _ask_whole(d, _daemons(updating(beat("1.0"), "2.0")), "d2"),
        _update("2.0"),
        "a daemon limit of two has a place left",
    )


# Catches: the slot counted across roles (a storage host updating holding a daemon back), a limit above one not letting
# a second host of its role go, a limit reached not holding the role, and a limit of zero not holding its role. The
# plan is of one stage, so only the limits decide.
def test_max_updating_caps_a_role_within_a_stage() raises:
    var hosts = List[HostSpec]()
    _add(hosts, "s1", "storage", updating(beat("1.0"), "2.0"))
    _add(hosts, "s2", "storage", beat("1.0"))
    _add(hosts, "s3", "storage", beat("1.0"))
    _add(hosts, "d1", "daemon", beat("1.0"))
    _add(hosts, "m1", "mac-daemon", beat("1.0"))
    var busy = fleet(NOW, hosts)
    var d = desired("2.0", 0, 0)
    _same(_ask_whole(d, busy, "d1"), _update("2.0"), "a storage host updating holds no slot of the daemons")
    _same(_ask_whole(d, busy, "m1"), _update("2.0"))
    assert_equal(_why_whole(d, busy, "s2"), Decision.gate(Gate.NO_SLOT), "the storage limit of one is reached")
    d.max_updating.set("storage", 2)
    _same(_ask_whole(d, busy, "s2"), _update("2.0"), "a storage limit of two has a place left")
    var more = List[HostSpec]()
    _add(more, "s1", "storage", updating(beat("1.0"), "2.0"))
    _add(more, "s2", "storage", updating(beat("1.0"), "2.0"))
    _add(more, "s3", "storage", beat("1.0"))
    var full = fleet(NOW, more)
    assert_equal(
        _why_whole(d, full, "s3"), Decision.gate(Gate.NO_SLOT), "two storage hosts updating fill a limit of two"
    )
    d.max_updating.set("daemon", 0)
    assert_equal(_why_whole(d, busy, "d1"), Decision.gate(Gate.NO_SLOT), "a limit of zero holds the role")
    _same(_ask_whole(d, busy, "m1"), _update("2.0"), "and no other role")


def _frontends(var other: Heartbeat, seen: Int) raises -> Fleet:
    """The frontend f1 behind at 1.0, and the frontend f2 with the beat given, heard at `seen`."""
    var hosts = List[HostSpec]()
    _add(hosts, "f1", "frontend", beat("1.0"))
    var f = fleet(NOW, hosts)
    f.record_in(String(LEGACY), id("f2"), role("frontend"), other^, seen)
    return f^


# Catches: the last frontend that is up held back by a floor of one or by a minimum: with the desired state naming no
# frontend up, a lone frontend, one beside a silent frontend and one beside an unhealthy frontend are each told to
# update; only a frontend that is updating beside it holds the slot.
def test_the_last_frontend_that_is_up_is_told_to_update_like_any_host() raises:
    var d = desired("2.0", 1, 0)
    _same(_ask(d, _frontends(beat("1.0"), NOW), "f1"), _update("2.0"))
    _same(_ask(d, _frontends(beat("1.0"), secs(900)), "f1"), _update("2.0"), "f2 silent")
    _same(_ask(d, _frontends(unhealthy(beat("1.0")), NOW), "f1"), _update("2.0"), "f2 unhealthy")
    _same(_ask(d, _frontends(updating(beat("1.0"), "2.0"), NOW), "f1"), Reply.nothing(), "f2 holds the slot")
    var one = List[HostSpec]()
    _add(one, "f1", "frontend", beat("1.0"))
    var alone = fleet(NOW, one)
    _same(_ask(d, alone, "f1"), _update("2.0"), "the only frontend")


# Catches: the desired state's `min_up` of a role not read: an order that would leave fewer of the role's live hosts up
# than the minimum given anyway, with the hosts alone, silent or unhealthy; and the hosts that stay up not counted, so
# an order the minimum allows is held. The numbers are kept in the state.
def test_min_up_holds_an_order_that_would_leave_too_few_of_the_role_up() raises:
    var d = desired("2.0", 3, 3)
    var lone_hosts = List[HostSpec]()
    _add(lone_hosts, "s1", "storage", beat("1.0"))
    _add(lone_hosts, "f1", "frontend", beat("1.0"))
    var lone = fleet(NOW, lone_hosts)
    assert_equal(_why_whole(d, lone, "s1"), Decision.gate(Gate.BELOW_MIN_UP))
    assert_equal(_why_whole(d, lone, "f1"), Decision.gate(Gate.BELOW_MIN_UP))
    var sick_hosts = List[HostSpec]()
    _add(sick_hosts, "s1", "storage", beat("1.0"))
    _add(sick_hosts, "s2", "storage", unhealthy(beat("1.0")))
    var sick = fleet(NOW, sick_hosts)
    _same(_ask(d, sick, "s1"), Reply.nothing())
    var silent_hosts = List[HostSpec]()
    _add(silent_hosts, "s1", "storage", beat("1.0"))
    var silent = fleet(NOW, silent_hosts)
    silent.record_in(String(LEGACY), id("s2"), role("storage"), beat("1.0"), secs(900))
    _same(_ask(d, silent, "s1"), Reply.nothing())
    assert_equal(d.min_up.min_up_of("storage"), 3)
    assert_equal(d.min_up.min_up_of("frontend"), 3)
    # The same hosts under a minimum of one: the host that stays up allows the order.
    var one = desired("2.0", 1, 1)
    var pair_hosts = List[HostSpec]()
    _add(pair_hosts, "s1", "storage", beat("1.0"))
    _add(pair_hosts, "s2", "storage", beat("1.0"))
    var pair = fleet(NOW, pair_hosts)
    _same(_ask(one, pair, "s1"), _update("2.0"))
    _same(_ask(one, sick, "s1"), Reply.nothing(), "s2 is not up")
    _same(_ask(one, silent, "s1"), Reply.nothing(), "s2 is silent")
    _same(_ask(one, lone, "s1"), Reply.nothing(), "s1 is the only one")


# Catches: an order given while the coordinator is still within 30 seconds of starting, and one held back after them.
def test_no_order_is_given_within_thirty_seconds_of_starting() raises:
    var d = desired("2.0", 1, 1)
    var f = Fleet(secs(1_000), QUIET_START)
    f.record_in(String(LEGACY), id("d1"), role("daemon"), beat("1.0"), secs(1_029))
    _same(decide(d, f, id("d1"), secs(1_000)), Reply.nothing())
    _same(decide(d, f, id("d1"), secs(1_029)), Reply.nothing())
    _same(decide(d, f, id("d1"), secs(1_030)), _update("2.0"))


def _with_other(other: String, kind: String, var other_beat: Heartbeat, seen: Int) raises -> Fleet:
    """The frontends f1 and f2 behind at 1.0, and the host `other` of the role `kind` with the beat given."""
    var hosts = List[HostSpec]()
    _add(hosts, "f1", "frontend", beat("1.0"))
    _add(hosts, "f2", "frontend", beat("1.0"))
    var f = fleet(NOW, hosts)
    f.record_in(String(LEGACY), id(other), role(kind), other_beat^, seen)
    return f^


# Catches: a role waiting for another: a frontend (or any role) told nothing while a host of another role is behind.
# With nothing ordered, the frontend is told to update whether a storage, daemon or Mac host is behind, at the version,
# silent or not; it waits only while that host's update fills the first stage.
def test_no_role_waits_for_another_role() raises:
    var d = desired("2.0", 0, 1)
    var kinds = List[String]()
    kinds.append("storage")
    kinds.append("daemon")
    kinds.append("mac-daemon")
    for i in range(len(kinds)):
        var kind = kinds[i]
        _same(_ask(d, _with_other("x1", kind, beat("1.0"), NOW), "f1"), _update("2.0"), kind + " behind")
        _same(
            _ask(d, _with_other("x1", kind, updating(beat("1.0"), "2.0"), NOW), "f1"),
            Reply.nothing(),
            kind + " updating",
        )
        _same(_ask(d, _with_other("x1", kind, beat("2.0"), NOW), "f1"), _update("2.0"), kind + " at the version")
        _same(_ask(d, _with_other("x1", kind, beat("1.0"), secs(900)), "f1"), _update("2.0"), kind + " down")
        var f = _with_other("x1", kind, beat("1.0"), NOW)
        _same(_ask(d, f, "x1"), _update("2.0"), kind + " goes while frontends wait for nothing")


# Catches: a failed host giving its slot back before it heartbeats healthy (a bad version would then roll on through
# the role), and keeping it after. The plan is of one stage and the daemon limit is one, so the slot is the only thing
# that holds the second daemon.
def test_a_failed_host_keeps_its_slot_until_it_heartbeats_healthy() raises:
    var d = desired("2.0", 1, 1)
    d.max_updating.set("daemon", 1)
    var failed = last(beat("1.0"), "2.0", Outcome.FAILED)
    assert_equal(_why_whole(d, _daemons(unhealthy(failed.copy())), "d2"), Decision.gate(Gate.NO_SLOT))
    _same(_ask_whole(d, _daemons(failed.copy()), "d2"), _update("2.0"))


# Catches: a host that failed the desired version being told it again as soon as it is healthy (a retry loop on a bad
# version), and the block outliving a new desired version; a host that failed another version being held back by its
# own old failure.
def test_a_host_that_failed_a_version_is_not_told_it_again() raises:
    var failed = last(beat("1.0"), "2.0", Outcome.FAILED)
    var hosts = List[HostSpec]()
    _add(hosts, "d1", "daemon", failed.copy())
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "d1"), Reply.nothing())
    _same(_ask(desired("3.0", 1, 1), f, "d1"), _update("3.0"))
    var own_hosts = List[HostSpec]()
    _add(own_hosts, "d1", "daemon", unhealthy(failed.copy()))
    var own = fleet(NOW, own_hosts)
    _same(_ask(desired("3.0", 1, 1), own, "d1"), _update("3.0"), "its own slot")
    var succeeded = last(beat("1.0"), "2.0", Outcome.SUCCEEDED)
    var ok_hosts = List[HostSpec]()
    _add(ok_hosts, "d1", "daemon", succeeded^)
    var ok = fleet(NOW, ok_hosts)
    _same(_ask(desired("2.0", 1, 1), ok, "d1"), _update("2.0"))


# Catches: a rollback (the desired version older than the one the hosts run) not ordered, or ordered under other rules
# than an update: the first stage holds one host whatever its role, the others wait for it, and the `min_up` of the
# role holds it as it holds an update.
def test_a_rollback_is_an_older_desired_version_under_the_same_rules() raises:
    var d = desired("1.0", 2, 1)
    var hosts = List[HostSpec]()
    _add(hosts, "s1", "storage", beat("2.0"))
    _add(hosts, "s2", "storage", beat("2.0"))
    _add(hosts, "s3", "storage", beat("2.0"))
    _add(hosts, "f1", "frontend", beat("2.0"))
    _add(hosts, "f2", "frontend", beat("2.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(d, f, "s1"), _update("1.0"))
    _same(_ask(d, f, "f1"), _update("1.0"), "no role goes first")
    var busy_hosts = List[HostSpec]()
    _add(busy_hosts, "s1", "storage", beat("2.0"))
    _add(busy_hosts, "s2", "storage", updating(beat("2.0"), "1.0"))
    _add(busy_hosts, "s3", "storage", beat("2.0"))
    var busy = fleet(NOW, busy_hosts)
    assert_equal(_why_whole(d, busy, "s1"), Decision.gate(Gate.NO_SLOT), "the storage limit of one")
    assert_equal(
        decide_why(kbf_services(), _whole_wants(d), String(LEGACY), busy, id("s1"), NOW),
        Decision.gate(Gate.STAGE_WAIT),
        "the first stage is full",
    )
    var thin_hosts = List[HostSpec]()
    _add(thin_hosts, "s1", "storage", beat("2.0"))
    _add(thin_hosts, "s2", "storage", beat("2.0"))
    var thin = fleet(NOW, thin_hosts)
    _same(_ask(d, thin, "s1"), Reply.nothing(), "two storage hosts do not leave two up")
    _same(_ask(desired("3.0", 2, 1), thin, "s1"), Reply.nothing(), "an update is held the same")


# Catches: a host whose role the service's definition does not name being ordered to update: it is recorded but gets
# nothing, however far behind it is.
def test_a_role_the_code_does_not_name_is_ordered_nothing() raises:
    var cache = role("cache")
    var hosts = List[HostSpec]()
    _add(hosts, "c1", cache.name(), beat("1.0"))
    var f = fleet(NOW, hosts)
    _same(_ask(desired("2.0", 1, 1), f, "c1"), Reply.nothing())


# Catches: a definition that names a role outside the format's four being refused an order: a role the definition names
# is ordered like any role, and a host whose role it does not name is ordered nothing.
def test_a_definition_that_names_an_unnamed_role_orders_it_by_the_default() raises:
    var cache = role("cache")
    var def_ = kbf_def()
    _ = def_.roles.add(cache.name())
    var services = kbf_services()
    services.put(def_^)
    var d = desired("2.0", 1, 1)
    var wants = _whole_wants(d)
    var hosts = List[HostSpec]()
    _add(hosts, "c1", cache.name(), beat("1.0"))
    var f = fleet(NOW, hosts)
    _same(decide_in(services, wants, String(LEGACY), f, id("c1"), NOW), _update("2.0"))
    var other = role("queue")
    var queued = List[HostSpec]()
    _add(queued, "q1", other.name(), beat("1.0"))
    var g = fleet(NOW, queued)
    _same(decide_in(services, wants, String(LEGACY), g, id("q1"), NOW), Reply.nothing())
    var behind_hosts = List[HostSpec]()
    _add(behind_hosts, "d1", "daemon", beat("1.0"))
    var behind = fleet(NOW, behind_hosts)
    _same(decide_in(services, wants, String(LEGACY), behind, id("d1"), NOW), _update("2.0"))


def _pool() -> Services:
    """The service `pool`, which runs on one role, `builder`."""
    var roles = List[String]()
    roles.append("builder")
    var defs = List[ServiceDef]()
    defs.append(ServiceDef("pool", roles^))
    return Services.from_defs(defs)


def _pool_wants(text: String) raises -> SMap[Desired]:
    """The desired state of `pool` that `text` is."""
    var wants = SMap[Desired]()
    wants.put("pool", Desired.parse(text))
    return wants^


comptime POOL_PLAIN: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'


def _builders(hosts: List[String]) raises -> Fleet:
    var f = Fleet(0, QUIET_START)
    for i in range(len(hosts)):
        f.record_named_in("pool", id(hosts[i]), "builder", beat("1.0"), NOW)
    return f^


def _pool_ask(wants: SMap[Desired], f: Fleet, host: String) raises -> Reply:
    return decide_in(_pool(), wants, "pool", f, id(host), NOW)


# Catches: a role the definition names but the desired state does not mention getting no order: host `b1` is ordered,
# and while its order stands `b2` is told nothing and `b1` is told the same again.
def test_a_role_the_definition_names_with_no_overrides_gets_the_default_and_is_ordered() raises:
    var wants = _pool_wants(String(POOL_PLAIN))
    var names = List[String]()
    names.append("b1")
    names.append("b2")
    var f = _builders(names)
    _same(_pool_ask(wants, f, "b1"), _update("2.0"))
    f.order("pool", id("b1"), version("2.0"), NOW)
    _same(_pool_ask(wants, f, "b2"), Reply.nothing())
    _same(_pool_ask(wants, f, "b1"), _update("2.0"))


# Catches: a host whose role no definition names being ordered for that service: a `stranger` host of `pool` (which
# runs on `builder`) and a storage host of a service that runs on daemons are both told nothing, with every other rule
# satisfied.
def test_a_host_whose_role_no_definition_names_is_never_ordered() raises:
    var names = List[String]()
    names.append("b1")
    var f = _builders(names)
    f.record_named_in("pool", id("x1"), "stranger", beat("1.0"), NOW)
    var wants = _pool_wants(String(POOL_PLAIN))
    _same(_pool_ask(wants, f, "x1"), Reply.nothing())
    _same(_pool_ask(wants, f, "b1"), _update("2.0"))

    var other = Services.parse('[[service]]\nname = "other"\nroles = ["daemon"]\n')
    var g = Fleet(0, QUIET_START)
    g.record_in("other", id("s1"), role("storage"), beat("1.0"), NOW)
    g.record_in("other", id("d1"), role("daemon"), beat("1.0"), NOW)
    var all = SMap[Desired]()
    all.put("other", Desired.parse(String(POOL_PLAIN)))
    _same(decide_in(other, all, "other", g, id("s1"), NOW), Reply.nothing())
    _same(decide_in(other, all, "other", g, id("d1"), NOW), _update("2.0"))


# Catches: the desired state's limit or minimum for a role no format key names not read: a limit of 0 for `builder`
# holds the role (`no_slot`), a minimum of 3 hosts up with three builders holds every order (`below_min_up`), and a
# minimum of 2 lets the first builder go.
def test_a_limit_or_a_minimum_for_a_named_role_is_read() raises:
    var names = List[String]()
    names.append("b1")
    names.append("b2")
    names.append("b3")
    var f = _builders(names)
    var limit = _pool_wants('{"version":"2.0","max_updating":{"builder":0},"min_up":{"storage":0,"frontend":0}}')
    assert_equal(decide_why(_pool(), limit, "pool", f, id("b1"), NOW), Decision.gate(Gate.NO_SLOT))
    var minimum = _pool_wants('{"version":"2.0","min_up":{"storage":0,"frontend":0,"builder":3}}')
    assert_equal(decide_why(_pool(), minimum, "pool", f, id("b1"), NOW), Decision.gate(Gate.BELOW_MIN_UP))
    var two = _pool_wants('{"version":"2.0","min_up":{"storage":0,"frontend":0,"builder":2}}')
    _same(_pool_ask(two, f, "b1"), _update("2.0"))
    f.order("pool", id("b1"), version("2.0"), NOW)
    var others = List[String]()
    others.append("b2")
    others.append("b3")
    for i in range(len(others)):
        _same(_pool_ask(two, f, others[i]), Reply.nothing(), others[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
