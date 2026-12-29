# =============================================================================
# test_silent.mojo -- a host silent mid-update: its last word and its orders hold nothing after the bound.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/silent_tests.rs: a host whose last word of an update running holds its update slot
# and its service's rollout place for less than `SILENT_UPDATE_AFTER` of silence, and nothing from then on; a failure it last
# reported holds what it held; and a host that comes back. Every time is explicit; the fleets are built beat by beat, and the
# asking host beats just before each question, as a live host does.
#
# Ported: the_bound_is_an_hour, another_service_is_ordered_once_a_host_silent_mid_update_reaches_the_bound,
# a_pending_promotion_of_a_silent_host_holds_until_the_bound, a_silent_mid_update_host_frees_its_slot_at_the_bound,
# a_silent_failed_host_keeps_its_own_slot_past_the_bound, a_host_that_comes_back_is_read_from_its_first_beat and
# a_stale_update_of_another_service_keeps_the_host_busy_only_until_the_bound. The two Rust tests of the alert
# (the_alert_names_the_host_from_the_bound_on, no_alert_without_an_update_running_or_once_the_host_is_back) assert the
# `Alert` the alerts' step builds (H12) with `derive`; `silent_updates` answers the data of the alert here, and the new tests
# below assert the same cases of it. `the_kind_is_critical_with_its_token_and_value` is the alert kind's (H12).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome

from hostkeeper_decide.consts import ORDER_AGE, QUIET_START, SILENT_UPDATE_AFTER
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import LiveWhy, why_live
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import beat, decide_why, id, last, role, unhealthy, updating, version

from hostkeeper_coordinator_fleet.silent import SilentUpdate, lost_orders, silent_updates

comptime SERVICES: StaticString = """[[service]]
name = "store"
roles = ["daemon"]
[[service]]
name = "web"
roles = ["daemon"]
"""
"""`store` and `web` both run on daemons, with the default plan. One daemon may update each at a time (`max_updating`), and
none needs to stay up."""

comptime LAST = 100
"""When the silent host last beat."""

comptime BOUND = 3600
"""The bound, in seconds."""


def _want(target: String) raises -> Desired:
    var limit = RoleLimits()
    limit.set("daemon", 1)
    var min_up = RoleLimits()
    min_up.set("storage", 0)
    min_up.set("frontend", 0)
    return Desired(version(target), limit^, min_up^)


struct _Farm(Movable):
    var services: Services
    var all: SMap[Desired]
    var fleet: Fleet

    def __init__(out self) raises:
        """Both services want 2.0."""
        self.services = Services.parse(String(SERVICES))
        self.all = SMap[Desired]()
        self.all.put("store", _want("2.0"))
        self.all.put("web", _want("2.0"))
        self.fleet = Fleet(0, QUIET_START)

    @staticmethod
    def after(var said: Heartbeat) raises -> Self:
        """The farm after `d1` last said `said` of `store` at `LAST`, and nothing since."""
        var farm = Self()
        farm.beat("store", "d1", said^, LAST)
        return farm^

    def beat(mut self, service: String, host: String, var b: Heartbeat, at: Int) raises:
        self.fleet.record_in(service, id(host), role("daemon"), b^, at)

    def ask(mut self, service: String, host: String, at: Int) raises -> Decision:
        """What the host `host`, which beats 1.0 of `service` just before, is told at `at`."""
        self.beat(service, host, beat("1.0"), at)
        return decide_why(self.services, self.all, service, self.fleet, id(host), at)

    def live(self, service: String, at: Int) raises -> Optional[LiveWhy]:
        """Why `service`'s rollout is live at `at`, if it is."""
        var def_ = self.services.get(service).value().copy()
        var live = why_live(def_, self.all.get(service), self.fleet, at)
        if not live:
            return Optional[LiveWhy]()
        return Optional[LiveWhy](live.value().why)

    def d1_holds(self, at: Int) raises -> Bool:
        """Whether `d1` holds a slot of `store` at `at`."""
        var host = self.fleet.get_in("store", id("d1")).value().copy()
        return self.fleet.holds_slot("store", id("d1"), host, at)


def _go() raises -> Decision:
    return Decision.update(version("2.0"))


def _pending(running: String) raises -> Heartbeat:
    var b = beat(running)
    b.promotion_pending = True
    return b^


def _is(found: Optional[LiveWhy], wanted: LiveWhy) -> Bool:
    return Bool(found) and found.value() == wanted


# Proves: the bound is an hour.
# Catches: the bound changed without its reasoning changing.
def test_the_bound_is_an_hour() raises:
    """The bound is an hour."""
    assert_equal(SILENT_UPDATE_AFTER, BOUND)


# Proves: a host whose last word of `store` is an update running, and that then goes silent, keeps `store`'s rollout live, and
# `web` on another host waits `rollout_elsewhere`, until it has been silent for exactly the bound: from then on `store` holds no
# place and `web` is ordered.
# Catches: a silent mid-update host that holds the farm's one live rollout for ever, and a bound off by a second either way.
def test_another_service_is_ordered_once_a_host_silent_mid_update_reaches_the_bound() raises:
    """Another service is ordered once a host silent mid-update reaches the bound."""
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    var edge = LAST + BOUND
    assert_true(_is(farm.live("store", edge - 1), LiveWhy.UPDATING))
    assert_equal(farm.ask("web", "d2", edge - 1), Decision.gate(Gate.ROLLOUT_ELSEWHERE))
    assert_false(Bool(farm.live("store", edge)))
    assert_equal(farm.ask("web", "d2", edge), _go())


# Proves: a pending promotion holds the same way: the rollout is live, and `web` waits, until the bound; then neither.
# Catches: the bound applied to `updating` and not to `promotion_pending`.
def test_a_pending_promotion_of_a_silent_host_holds_until_the_bound() raises:
    """A pending promotion of a silent host holds until the bound."""
    var farm = _Farm.after(_pending("2.0"))
    var edge = LAST + BOUND
    assert_true(_is(farm.live("store", edge - 1), LiveWhy.PROMOTION_PENDING))
    assert_equal(farm.ask("web", "d2", edge - 1), Decision.gate(Gate.ROLLOUT_ELSEWHERE))
    assert_false(Bool(farm.live("store", edge)))
    assert_equal(farm.ask("web", "d2", edge), _go())


# Proves: within its own service, a silent mid-update host takes the role's one update slot, so another daemon of `store` gets
# `no_slot`, until the bound; from then on the slot is free and that daemon is ordered. `holds_slot` says the same.
# Catches: the place freed but the slot kept, which holds the service's own fix behind the silent host.
def test_a_silent_mid_update_host_frees_its_slot_at_the_bound() raises:
    """A silent mid-update host frees its slot at the bound."""
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    var edge = LAST + BOUND
    assert_true(farm.d1_holds(edge - 1))
    assert_equal(farm.ask("store", "d2", edge - 1), Decision.gate(Gate.NO_SLOT))
    assert_false(farm.d1_holds(edge))
    assert_equal(farm.ask("store", "d2", edge), _go())


# Proves: a host whose last word is a failure, unhealthy, keeps the slot of its own service past the bound: an operator frees it.
# It holds no other service's rollout, before the bound or after.
# Catches: the bound freeing a failed host's slot, which would let the plan pile failures on.
def test_a_silent_failed_host_keeps_its_own_slot_past_the_bound() raises:
    """A silent failed host keeps its own slot past the bound."""
    var farm = _Farm.after(unhealthy(last(beat("1.0"), "2.0", Outcome.FAILED)))
    var edge = LAST + BOUND
    assert_true(farm.d1_holds(edge))
    assert_true(farm.d1_holds(edge + 10 * BOUND))
    assert_equal(farm.ask("web", "d2", edge - 1), _go())


# Proves: a host that comes back after the bound is read from its first beat: still updating, it holds `store`'s rollout and slot
# again from that beat on; at the version, healthy and done, it holds neither.
# Catches: a returning host whose update is ignored for good, and one whose old silence is still held against a beat that says it
# is done.
def test_a_host_that_comes_back_is_read_from_its_first_beat() raises:
    """A host that comes back is read from its first beat."""
    var edge = LAST + BOUND
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    assert_false(Bool(farm.live("store", edge)))
    farm.beat("store", "d1", updating(beat("1.0"), "2.0"), edge + 5)
    assert_true(_is(farm.live("store", edge + 5), LiveWhy.UPDATING))
    assert_true(farm.d1_holds(edge + 5))
    assert_equal(farm.ask("web", "d2", edge + 5), Decision.gate(Gate.ROLLOUT_ELSEWHERE))

    var again = _Farm.after(updating(beat("1.0"), "2.0"))
    again.beat("store", "d1", beat("2.0"), edge + 5)
    assert_false(again.d1_holds(edge + 5))
    assert_false(_is(again.live("store", edge + 5), LiveWhy.UPDATING))


# Proves: a host that keeps heartbeating `web` while its last word of `store` is an update running is busy for `web` until that word
# is the bound old, and not from then on.
# Catches: a stale word of one service that keeps a live host from every other service's update for good.
def test_a_stale_update_of_another_service_keeps_the_host_busy_only_until_the_bound() raises:
    """A stale update of another service keeps the host busy only until the bound."""
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    var edge = LAST + BOUND
    farm.beat("web", "d1", beat("1.0"), edge - 1)
    assert_true(farm.fleet.is_busy_besides("web", id("d1"), edge - 1))
    farm.beat("web", "d1", beat("1.0"), edge)
    assert_false(farm.fleet.is_busy_besides("web", id("d1"), edge))


def _packages(names: List[String]) -> SSet:
    var out = SSet()
    for i in range(len(names)):
        _ = out.add(names[i])
    return out^


def _of(farm: _Farm, at: Int) -> List[SilentUpdate]:
    return silent_updates(farm.fleet, _packages(["store", "web"]), at)


# Proves: a host silent mid-update is named from the bound on, with the service, the update's target and how long it has been
# silent, and not a second before; a pending promotion is named at the version the host runs.
# Catches: a place freed with no one told, an alert raised before the place is freed, and an alert that names the wrong version.
def test_silent_updates_name_the_host_from_the_bound_on() raises:
    """`silent_updates` names the host from the bound on."""
    var edge = LAST + BOUND
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    assert_equal(len(_of(farm, edge - 1)), 0)
    var found = _of(farm, edge)
    assert_equal(len(found), 1)
    assert_equal(found[0], SilentUpdate("store", "d1", "2.0", BOUND, SilentUpdate.REPORTED))
    assert_equal(_of(farm, edge + 60)[0].silent_secs, BOUND + 60)
    var promoting = _Farm.after(_pending("2.0"))
    var named = _of(promoting, edge)
    assert_equal(len(named), 1)
    assert_equal(named[0].version, "2.0")
    assert_equal(String(named[0]), "d1 store 2.0 silent 3600 s")


# Proves: no host is named whose last word is no update running (a failure, or settled), nor one that came back, nor one of a
# service that is not asked about.
# Catches: every silent host named, or a host kept named after it is heard again.
def test_silent_updates_name_no_host_without_an_update_running_or_once_the_host_is_back() raises:
    """`silent_updates` names no host without an update running or once the host is back."""
    var edge = LAST + BOUND
    var failed = _Farm.after(unhealthy(last(beat("1.0"), "2.0", Outcome.FAILED)))
    assert_equal(len(_of(failed, edge)), 0)
    var settled = _Farm.after(beat("1.0"))
    assert_equal(len(_of(settled, edge)), 0)
    var back = _Farm.after(updating(beat("1.0"), "2.0"))
    back.beat("store", "d1", updating(beat("1.0"), "2.0"), edge + 5)
    assert_equal(len(_of(back, edge + 5)), 0)
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    assert_equal(len(silent_updates(farm.fleet, _packages(["web"]), edge)), 0)


# Proves: a host ordered an update it never reported is named from the time it has been silent as long as the bound, with the
# version ordered (for an uninstall, the version it ran), after the hosts named by their last word of the same service; an order
# younger than the order's age, and the order of a host never heard of, are not.
# Catches: an order that holds the farm for ever, and a silent host named twice.
def test_silent_updates_name_the_host_ordered_an_update_it_never_reported() raises:
    """`silent_updates` names a host ordered an update it never reported."""
    var edge = LAST + BOUND
    var farm = _Farm.after(beat("1.0"))
    farm.fleet.order("store", id("d1"), version("2.0"), LAST)
    assert_equal(len(_of(farm, edge - 1)), 0)
    var found = _of(farm, edge)
    assert_equal(len(found), 1)
    assert_equal(found[0], SilentUpdate("store", "d1", "2.0", BOUND, SilentUpdate.ORDERED))
    farm.fleet.order("store", id("ghost"), version("2.0"), LAST)
    assert_equal(len(lost_orders(farm.fleet, "store", edge)), 1)
    var fresh = _Farm.after(beat("1.0"))
    fresh.fleet.order("store", id("d1"), version("2.0"), edge - ORDER_AGE + 1)
    assert_equal(len(lost_orders(fresh.fleet, "store", edge)), 0)
    var uninstall = _Farm.after(beat("1.0"))
    uninstall.fleet.order_uninstall("store", id("d1"), version("1.0"), "order-1", LAST)
    var lost = lost_orders(uninstall.fleet, "store", edge)
    assert_equal(len(lost), 1)
    assert_equal(lost[0].version.as_str(), "1.0")
    assert_equal(lost[0].silent, BOUND)
    assert_equal(len(lost_orders(uninstall.fleet, "web", edge)), 0)


# Proves: the packages are walked in name order, each with the hosts named by their word before those named by their order.
# Catches: the alerts of one list changing order between two reads.
def test_silent_updates_walk_the_packages_in_order() raises:
    """`silent_updates` walks the packages in order."""
    var edge = LAST + BOUND
    var farm = _Farm.after(updating(beat("1.0"), "2.0"))
    farm.beat("web", "d3", updating(beat("1.0"), "2.0"), LAST)
    farm.beat("web", "d4", beat("1.0"), LAST)
    farm.fleet.order("web", id("d4"), version("2.0"), LAST)
    var found = _of(farm, edge)
    assert_equal(len(found), 3)
    assert_equal(found[0].service, "store")
    assert_equal(found[1].node_id, "d3")
    assert_true(found[1].said == SilentUpdate.REPORTED)
    assert_equal(found[2].node_id, "d4")
    assert_true(found[2].said == SilentUpdate.ORDERED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
