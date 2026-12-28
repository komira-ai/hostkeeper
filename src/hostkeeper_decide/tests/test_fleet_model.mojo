# =============================================================================
# test_fleet_model.mojo -- the fleet's orders, tries, silence, releases and moves, a host's slot, the book of orders,
# and the deferral of an installer the host does not list.
# =============================================================================
#
# The pure tests of crates/hostkeeper-coordinator/src/fleet_orders_tests.rs (the order slot of a silent and of a beating
# host, any word of the host counted as heard, an order to a host never heard), try_refusal_tests.rs (the record try
# joins the highest try heard) and moving_tests.rs (the fleet's move of a host, an update outside the counted services
# holds a moving host), ported to the fleet of this package, with new behaviour tests of the parts of fleet.rs, book
# (fleet.rs `order_try`), host.rs (silent.rs, agent_service.rs) and defer.rs that no Rust test reaches without a
# coordinator's rig: a refusal for the try, an uninstall that ends at its verdict, a release of a host, the order given
# again, the latest word of a host, `admitted_at`, `uninstalls_listed`. The tests that read the operator's marks
# through the fleet, the assignments, the marks, the cluster and the ordered containers are test_fleet_marks.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    Agent,
    AgentName,
    Class,
    DeferredReport,
    Health,
    Heartbeat,
    ORDER_FEATURE,
    OrderId,
    Outcome,
    Phase,
    Platform,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_decide.assignment import ServiceAssignments
from hostkeeper_decide.book import Order, OrderBook
from hostkeeper_decide.consts import (
    DOWN_AFTER,
    INSTALLER_NOT_LISTED,
    MAX_COUNT,
    ORDER_AGE,
    QUIET_START,
    SILENT_UPDATE_AFTER,
)
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host, Node, runs_itself
from hostkeeper_decide.marks import HoldMark, HoldScope
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import DeferBackoff, FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import beat, id, last, unhealthy, updating, version

comptime AT: Int = 100
"""When `s1` is heard and ordered, as fleet_orders_tests.rs's `T`."""


def _heard(mut f: Fleet, host: String, at: Int) raises:
    """The host `host` of the role `storage` beating `web` at 1.0 at `at`."""
    f.record_named_in("web", id(host), "storage", beat("1.0"), at)


def _ordered() raises -> Fleet:
    """A fleet that heard `s1` running 1.0 of `web` at `AT` and ordered it 2.0 then (fleet_orders_tests.rs
    `ordered`)."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "s1", AT)
    f.order("web", id("s1"), version("2.0"), AT)
    return f^


def _node(seen: Int) -> Node:
    """A node of the role `storage` heard at `seen` that announces `web`."""
    var out = Node("storage", Platform.LINUX_X86_64, seen)
    out.announced.put("web", Health.HEALTHY)
    return out^


def _held(f: Fleet, now: Int) raises -> Bool:
    """Whether the order of `s1` holds at `now`, as each reader of it says, all agreeing (fleet_orders_tests.rs
    `held`)."""
    var found = f.get_in("web", id("s1"))
    var host = found.take()
    var ordered = f.is_ordered("web", id("s1"), now)
    assert_equal(f.holds_slot("web", id("s1"), host, now), ordered)
    assert_equal(f.is_up("web", id("s1"), host, now), host.is_up(now) and not ordered)
    assert_equal(f.is_busy_besides("other", id("s1"), now), ordered)
    return ordered


def _with_result(var b: Heartbeat, var result: UpdateResult) -> Heartbeat:
    """`b`, with `result` as its last update."""
    b.last_update = Optional[UpdateResult](result^)
    return b^


def _refusal(target: String, reason: String, order_try: Int) raises -> UpdateResult:
    """The refusal of the update to `target` for `reason`: failed, with no phase and no class, naming the try
    `order_try` (none when it is 0)."""
    var out = UpdateResult(version(target), Outcome.FAILED)
    out.reason = Token.parse(reason)
    if order_try > 0:
        out.order_try = Optional[UInt64](UInt64(order_try))
    return out^


def _declined(target: String, reason: String, retry_after_secs: Int) raises -> Heartbeat:
    """A heartbeat of a host running 1.0 that declined `target` for `reason`."""
    var b = beat("1.0")
    var token = Token.parse(reason)
    b.deferred = Optional[DeferredReport](DeferredReport(version(target), token.take(), UInt64(retry_after_secs)))
    return b^


def _group_def(group: String, name: String) raises -> ServiceDef:
    """The package `name` of the host group `group`."""
    var def_ = ServiceDef(name, List[String]())
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse(group), Optional[Int](), MAX_COUNT, FailedHosts.STOP, False)
    )
    return def_^


def _int(found: Optional[Int]) -> Int:
    """The number `found` holds, or -1 for none."""
    if not found:
        return -1
    return found.value()


def _ver(found: Optional[Version]) -> String:
    """The text of the version `found` holds, or `none`."""
    if not found:
        return String("none")
    return found.value().as_str()


def _str(found: Optional[String]) -> String:
    """The text `found` holds, or `none`."""
    if not found:
        return String("none")
    return found.value().copy()


def _with_record_try(running: String, order_try: Int) raises -> Heartbeat:
    """A heartbeat of a host running `running` that says its step record holds the try `order_try`."""
    var b = beat(running)
    b.record_try = Optional[UInt64](UInt64(order_try))
    return b^


# ---- the tries -----------------------------------------------------------------------------------------------------


def _hear(mut f: Fleet, record_try: Optional[UInt64], last_try: Optional[UInt64]) raises -> Int:
    """The try the next order of `d1` carries after a beat of `web` that holds `record_try` and whose last update is
    at the try `last_try`."""
    var b = beat("1.0")
    b.record_try = record_try.copy()
    if last_try:
        var done = UpdateResult(version("1.0"), Outcome.SUCCEEDED)
        done.order_try = last_try.copy()
        b.last_update = Optional[UpdateResult](done^)
    f.record_named_in("web", id("d1"), "daemon", b^, 1)
    return Int(f.next_try("web", id("d1")))


def test_the_record_try_joins_the_highest_try_heard() raises:
    """try_refusal_tests.rs:332: the fleet's try of a host and service is the highest of the verdicts' and the records':
    a record try above the verdict's moves it, one below or absent never lowers it, and a record at try 0 starts the
    next order at 1. Catches a record try that replaces the highest heard instead of joining it, and one that is not
    read at all."""
    var f = Fleet(0, 0)
    assert_equal(_hear(f, Optional[UInt64](UInt64(3)), Optional[UInt64](UInt64(6))), 7)
    assert_equal(_hear(f, Optional[UInt64](UInt64(9)), Optional[UInt64](UInt64(6))), 10)
    assert_equal(_hear(f, Optional[UInt64](), Optional[UInt64]()), 10, "an absent record try lowers nothing")
    assert_equal(_hear(f, Optional[UInt64](UInt64(2)), Optional[UInt64]()), 10)
    var other = Fleet(0, 0)
    other.record_named_in("web", id("d2"), "daemon", _with_record_try("1.0", 0), 1)
    assert_equal(Int(other.next_try("web", id("d2"))), 1, "a record at try 0 starts at 1")


def test_a_refusal_for_the_orders_try_ends_that_order_and_moves_the_try() raises:
    """fleet.rs:579-660 (`note`): a daemon's refusal of an order for its try alone ends the order of the try it
    refused, is not kept as the host's report, and moves the try past the refused one; a refusal naming an older try
    leaves the order of the newer try standing; one naming no try is taken as the outstanding order's. Catches a
    refusal kept as the host failing the version, one that leaves the order holding its slot, a stale refusal that
    ends the newer order, and a try that is not moved past the refusal."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "d1", AT)
    f.order("web", id("d1"), version("2.0"), AT)
    assert_equal(Int(f.next_try("web", id("d1"))), 1)
    assert_equal(Int(f.order_try("web", id("d1"), version("2.0"), False, AT + 1)), 1, "the order carries the first try")
    assert_true(f.is_ordered("web", id("d1"), AT + 1))

    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _refusal("2.0", "try_conflict", 1)), AT + 5)
    var after = f.get_in("web", id("d1"))
    assert_false(Bool(after.value().beat.last_update), "a refusal for the try is no report of the host")
    assert_false(f.is_ordered("web", id("d1"), AT + 5), "the refusal of its try ended the order")
    assert_equal(Int(f.next_try("web", id("d1"))), 2)

    f.order("web", id("d1"), version("2.0"), AT + 10)
    assert_equal(Int(f.order_try("web", id("d1"), version("2.0"), False, AT + 11)), 2, "past the refused try")
    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _refusal("2.0", "stale_try", 1)), AT + 15)
    assert_true(f.is_ordered("web", id("d1"), AT + 15), "a refusal of the older try leaves the newer order standing")
    assert_equal(Int(f.order_try("web", id("d1"), version("2.0"), False, AT + 16)), 2)
    assert_equal(Int(f.next_try("web", id("d1"))), 2)

    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _refusal("2.0", "stale_try", 0)), AT + 20)
    assert_false(f.is_ordered("web", id("d1"), AT + 20), "a refusal that names no try ends the outstanding order")
    assert_equal(Int(f.next_try("web", id("d1"))), 3)


def _other_failure(kind: Int) raises -> UpdateResult:
    """The failure of 2.0 at try 1 that is no refusal for the try: `kind` 0 names a phase and a class (the reason of a
    refusal, but with where it happened), 1 a class, 2 another reason."""
    if kind == 2:
        return _refusal("2.0", "package_digest_mismatch", 1)
    var out = _refusal("2.0", "try_conflict", 1)
    if kind == 0:
        out.phase = Optional[Phase](Phase.AFTER_COMMIT)
        out.class_ = Optional[Class](Class.RELEASE)
    else:
        out.class_ = Optional[Class](Class.ENVIRONMENT)
    return out^


def test_other_failures_stay_the_hosts_report() raises:
    """try_refusal_tests.rs:300 (`other_failures_still_fail_the_host_here`), at the fleet: a failure of the target that
    names a phase or a class, or whose reason is not a refusal of the try, is kept as the host's last update (so the
    rules read it as the host failing the version) and ends the order, as a failure of the target does. Catches a
    refusal test that takes every `try_conflict` for a disagreement on the try."""
    for kind in range(3):
        var f = Fleet(0, QUIET_START)
        _heard(f, "d1", AT)
        f.order("web", id("d1"), version("2.0"), AT)
        f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _other_failure(kind)), AT + 5)
        var host = f.get_in("web", id("d1"))
        assert_true(Bool(host.value().beat.last_update), String("the failure is kept, case ", kind))
        assert_false(f.is_ordered("web", id("d1"), AT + 5), String("the failure ends the order, case ", kind))


def _verdict(order_id: String) raises -> UpdateResult:
    """A verdict of the uninstall of 1.0, naming the order `order_id` (none when empty)."""
    var out = UpdateResult(version("1.0"), Outcome.SUCCEEDED)
    if order_id.byte_length() > 0:
        out.order_id = OrderId.parse(order_id)
    return out^


def test_an_uninstall_order_ends_at_its_own_verdict_whatever_version_the_host_runs() raises:
    """fleet.rs:600-613: an uninstall order stands while the host still runs the version, and while it reports no
    verdict, or the verdict of another order id; it ends at the verdict that names its own order id. Catches an
    uninstall order ended by the host running the version it was told to remove, or by any verdict."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "d1", AT)
    f.order_uninstall("web", id("d1"), version("1.0"), "uninstall-1", AT)
    assert_true(f.is_ordered("web", id("d1"), AT))
    _heard(f, "d1", AT + 5)
    assert_true(f.is_ordered("web", id("d1"), AT + 5), "the host running the version ends no uninstall")
    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _verdict("")), AT + 10)
    assert_true(f.is_ordered("web", id("d1"), AT + 10), "a verdict that names no order")
    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _verdict("uninstall-2")), AT + 15)
    assert_true(f.is_ordered("web", id("d1"), AT + 15), "a verdict of another order id")
    f.record_named_in("web", id("d1"), "storage", _with_result(beat("1.0"), _verdict("uninstall-1")), AT + 20)
    assert_false(f.is_ordered("web", id("d1"), AT + 20), "the verdict of its own order id")


def test_an_order_given_again_is_past_the_try_it_replaces() raises:
    """fleet.rs:374-397, 706-734: an order that replaces another (of another target, or of the other kind) carries a try
    past the one it replaces, and the replaced try is no longer outstanding; asking again for the same order while it
    holds changes nothing; an order that aged out with no word of it and is given again carries the next try. Catches
    an order that repeats the try of the one it replaces, which a host refuses as `try_conflict`."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "d1", AT)
    f.order("web", id("d1"), version("2.0"), AT)
    assert_equal(Int(f.order_try("web", id("d1"), version("2.0"), False, AT + 1)), 1)
    f.order("web", id("d1"), version("3.0"), AT + 10)
    assert_equal(Int(f.next_try("web", id("d1"))), 2, "the replaced order's try is sent")
    assert_equal(Int(f.order_try("web", id("d1"), version("3.0"), False, AT + 11)), 2)
    f.order_uninstall("web", id("d1"), version("1.0"), "uninstall-4", AT + 20)
    assert_equal(Int(f.next_try("web", id("d1"))), 3)
    assert_equal(Int(f.order_try("web", id("d1"), version("1.0"), True, AT + 21)), 3)
    f.order_uninstall("web", id("d1"), version("1.0"), "uninstall-4", AT + 30)
    assert_equal(Int(f.order_try("web", id("d1"), version("1.0"), True, AT + 31)), 3, "asked again, the same order")
    assert_equal(Int(f.next_try("web", id("d1"))), 3, "and nothing more is sent")

    var aged = Fleet(0, QUIET_START)
    _heard(aged, "d1", AT)
    aged.order("web", id("d1"), version("2.0"), AT)
    _heard(aged, "d1", AT + ORDER_AGE - 1)
    aged.order("web", id("d1"), version("2.0"), AT + ORDER_AGE)
    assert_equal(Int(aged.order_try("web", id("d1"), version("2.0"), False, AT + ORDER_AGE + 1)), 2)
    assert_equal(Int(aged.next_try("web", id("d1"))), 2, "the aged order's try is sent")


# ---- the book of orders --------------------------------------------------------------------------------------------


def test_an_order_keeps_its_try_only_while_it_is_young_unheard_and_the_same() raises:
    """fleet.rs:374-397: the try of an order of the same kind and target given less than `ORDER_AGE` ago stays while
    nothing at or past it was heard; any other order carries one past the highest heard or sent and past the standing
    order's try. Catches a try kept past the age of the order, kept after the host reported it, kept for another target
    or for the other kind of order, and a new try that is not past the standing order's."""
    var key = pair_key("d1", "web")
    var other = pair_key("d2", "web")
    var book = OrderBook()
    book.orders.put(key, Order(version("2.0"), AT, Optional[String](), UInt64(3)))
    book.orders.put(other, Order(version("1.0"), AT, Optional[String]("uninstall-1"), UInt64(3)))
    assert_equal(Int(book.order_try(key, version("2.0"), False, AT)), 3)
    assert_equal(Int(book.order_try(key, version("2.0"), False, AT + ORDER_AGE - 1)), 3)
    assert_equal(Int(book.order_try(key, version("2.0"), False, AT + ORDER_AGE)), 4, "aged out")
    assert_equal(Int(book.order_try(key, version("3.0"), False, AT)), 4, "another target")
    assert_equal(Int(book.order_try(key, version("2.0"), True, AT)), 4, "the other kind")
    assert_equal(Int(book.order_try(other, version("1.0"), True, AT)), 3, "an uninstall asked again")
    assert_equal(Int(book.order_try(other, version("1.0"), False, AT)), 4, "an update instead of an uninstall")
    book.hear(key, UInt64(3))
    assert_equal(Int(book.order_try(key, version("2.0"), False, AT)), 4, "the host reported that try")
    book.hear(key, UInt64(9))
    assert_equal(Int(book.order_try(key, version("2.0"), False, AT)), 10, "past everything heard")
    book.no_longer_outstanding(other, UInt64(12))
    assert_equal(Int(book.next_try(other)), 13)
    book.no_longer_outstanding(other, UInt64(5))
    assert_equal(Int(book.next_try(other)), 13, "an older try lowers nothing")


# ---- the slot of an order ------------------------------------------------------------------------------------------


def test_a_silent_ordered_host_keeps_its_slot_past_order_age_and_a_beating_one_frees_it() raises:
    """fleet_orders_tests.rs:48: an ordered host that sends nothing after the order keeps its slot at `ORDER_AGE` and
    long after (it is not up, and busy with that update for any other service); one heard within `DOWN_AFTER` of `now`
    frees it at `ORDER_AGE`, and not a second before; one last heard exactly `DOWN_AFTER` before `now` is silent and
    keeps it. Catches an order freed by its age alone, which gives the slot of a host whose beats are lost to a second
    host, or a liveness bound off by one second either way."""
    var silent = _ordered()
    assert_true(_held(silent, AT + ORDER_AGE - 1))
    assert_true(_held(silent, AT + ORDER_AGE), "silent at its age")
    assert_true(_held(silent, AT + 900), "silent long after")

    var at = AT + ORDER_AGE
    var beating = _ordered()
    _heard(beating, "s1", AT + 60)
    assert_true(_held(beating, AT + 60 + DOWN_AFTER), "silent since 60 s")
    _heard(beating, "s1", at - DOWN_AFTER + 1)
    assert_true(_held(beating, at - 1), "beating, within its age")
    assert_false(_held(beating, at), "beating, at its age")

    var quiet_since = _ordered()
    _heard(quiet_since, "s1", at - DOWN_AFTER)
    assert_true(_held(quiet_since, at), "last heard DOWN_AFTER ago")


def test_any_word_of_the_host_counts_as_heard() raises:
    """fleet_orders_tests.rs:91: any word of the host counts as heard: its beat of another service, a beat of a service
    that does not count it (`record_outside_in`), or its node's heartbeat alone; an order to install a service the host
    does not list holds past `ORDER_AGE` while its node is silent and frees once the node beats. Catches a liveness read
    of the ordered service's own beat only, which keeps the slot of a host that beats every other service and never
    heard the order."""
    var at = AT + ORDER_AGE
    var other = _ordered()
    other.record_named_in("other", id("s1"), "storage", beat("1.0"), at)
    assert_false(_held(other, at), "a beat of another service")

    var outside = _ordered()
    outside.record_outside_in("other", id("s1"), "storage", beat("1.0"), at)
    assert_false(_held(outside, at), "a beat the other service does not count")

    var f = Fleet(0, QUIET_START)
    f.note_node(id("s1"), _node(AT))
    f.order("web", id("s1"), version("2.0"), AT)
    var unseen = f.ordered_unseen("web", at)
    assert_equal(len(unseen), 1, "its node is silent")
    assert_equal(unseen[0].as_str(), "s1")
    assert_equal(len(f.ordered_unseen("web", AT + 900)), 1)
    f.note_node(id("s1"), _node(at))
    assert_equal(len(f.ordered_unseen("web", at)), 0, "its node beats")
    assert_false(f.is_ordered("web", id("s1"), at))


def test_an_order_to_a_host_never_heard_holds_for_its_age() raises:
    """fleet_orders_tests.rs:125: an order to a host the fleet has never heard holds for `ORDER_AGE` and no longer.
    Catches an order with no word of its host held for ever."""
    var f = Fleet(0, QUIET_START)
    f.order("web", id("s1"), version("2.0"), AT)
    assert_true(f.is_ordered("web", id("s1"), AT + ORDER_AGE - 1))
    assert_false(f.is_ordered("web", id("s1"), AT + ORDER_AGE))


def test_a_silent_ordered_host_frees_its_slot_at_the_silent_bound() raises:
    """fleet_orders_tests.rs:317 (what it asks of the fleet): an ordered host silent since its order holds its slot one
    second short of `SILENT_UPDATE_AFTER` and makes the service's rollout live, and at the bound neither; its first beat
    after that is read as any other. Catches an ordered host cut off for hours holding every other service's rollout,
    and the bound off by a second."""
    var edge = AT + SILENT_UPDATE_AFTER
    var silent = _ordered()
    assert_true(_held(silent, edge - 1), "one second inside the bound")
    assert_true(silent.order_is_live("web", id("s1"), edge - 1))
    assert_false(_held(silent, edge), "at the bound")
    assert_false(silent.order_is_live("web", id("s1"), edge))
    var back = _ordered()
    _heard(back, "s1", edge + 5)
    assert_false(_held(back, edge + 5))


def test_the_silence_of_a_host_is_the_time_since_the_latest_word_of_any_kind() raises:
    """fleet_orders.rs:44-60: how long a host has been silent is measured from the latest of its node's heartbeat and
    its records of any service, counted or not; a host never heard of has no silence, and a time before the last word
    is no time. Catches a silence measured from the first or the earliest word."""
    var f = Fleet(0, QUIET_START)
    assert_equal(_int(f.silence(id("d1"), 100)), -1, "never heard of")
    f.note_node(id("d1"), _node(50))
    assert_equal(_int(f.silence(id("d1"), 100)), 50)
    f.record_named_in("web", id("d1"), "storage", beat("1.0"), 80)
    assert_equal(_int(f.silence(id("d1"), 100)), 20, "the record is later than the node")
    f.record_named_in("alpha", id("d1"), "storage", beat("1.0"), 60)
    assert_equal(_int(f.silence(id("d1"), 100)), 20, "an older word of another service")
    f.record_outside_in("zeta", id("d1"), "storage", beat("1.0"), 95)
    assert_equal(_int(f.silence(id("d1"), 100)), 5, "a record outside the count is a word too")
    assert_equal(_int(f.silence(id("d1"), 90)), 0, "no time before the last word")
    f.note_node(id("d1"), _node(99))
    assert_equal(_int(f.silence(id("d1"), 100)), 1, "the node is the latest")


# ---- the release of a host -----------------------------------------------------------------------------------------


def test_a_host_updating_or_waiting_for_its_promotion_is_not_released_whatever_its_silence() raises:
    """fleet.rs:493-503: a host any record of which says it is updating, or waits for its promotion, is not released,
    counted or not, and however long it has been silent. Catches a release of a host that is mid-update, which frees its
    slot under it."""
    var counted = Fleet(0, QUIET_START)
    counted.record_named_in("web", id("d1"), "storage", updating(beat("1.0"), "2.0"), AT)
    assert_false(counted.release_if_final(id("d1"), AT + 2 * SILENT_UPDATE_AFTER))
    assert_true(Bool(counted.get_in("web", id("d1"))))

    var outside = Fleet(0, QUIET_START)
    var pending = beat("1.0")
    pending.promotion_pending = True
    outside.record_outside_in("left", id("d1"), "storage", pending^, AT)
    assert_false(outside.release_if_final(id("d1"), AT + 500))
    assert_equal(len(outside.occupants_of("left")), 1)

    var done = Fleet(0, QUIET_START)
    done.record_named_in("web", id("d1"), "storage", beat("1.0"), AT)
    assert_true(done.release_if_final(id("d1"), AT + 500))
    assert_equal(len(done.hosts_of("web")), 0)


def test_a_host_ordered_within_the_order_age_is_not_released_and_an_older_order_goes_with_the_host() raises:
    """fleet.rs:493-523: a host with an order younger than `ORDER_AGE` is not released; at the age it is, and its
    records, its node and its orders of every service go, while another host's order stays. Catches a release that
    leaves an order behind (the slot of a retired host held), one that takes another host's order, and an age off by a
    second."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "d1", AT)
    f.record_named_in("other", id("d1"), "storage", beat("1.0"), AT)
    f.note_node(id("d1"), _node(AT))
    _heard(f, "d2", AT + 60)
    f.order("web", id("d1"), version("2.0"), AT)
    f.order("other", id("d1"), version("2.0"), AT)
    f.order("web", id("d2"), version("2.0"), AT + 60)
    var at = AT + ORDER_AGE
    assert_true(f.is_ordered("web", id("d1"), at), "silent, so it still holds")
    assert_true(f.is_ordered("other", id("d1"), at))
    assert_false(f.release_if_final(id("d1"), at - 1), "its order is younger than the age")
    assert_true(Bool(f.get_in("web", id("d1"))))
    assert_true(f.release_if_final(id("d1"), at))
    assert_false(f.is_ordered("web", id("d1"), at))
    assert_false(f.is_ordered("other", id("d1"), at))
    assert_false(Bool(f.get_in("web", id("d1"))))
    assert_false(Bool(f.get_in("other", id("d1"))))
    assert_false(Bool(f.node(id("d1"))))
    assert_true(f.is_ordered("web", id("d2"), at), "another host's order stands")
    assert_equal(len(f.hosts_of("web")), 1)


def test_releasing_a_settled_host_forgets_its_bake_and_what_it_was_found_at() raises:
    """fleet.rs:493-523: a host with nothing in flight and no order is forgotten with its bake count and the version it
    was found settled at. Catches a bake that outlives its host, which a host that joins again under the id would
    inherit."""
    var f = Fleet(0, QUIET_START)
    _heard(f, "d3", AT)
    _heard(f, "d3", AT + 5)
    assert_true(f.found_at("web", id("d3"), version("1.0")))
    assert_equal(f.bake_beats("web", id("d3"), version("1.0")), 2)
    assert_true(f.release_if_final(id("d3"), AT + 10))
    assert_false(f.found_at("web", id("d3"), version("1.0")))
    assert_equal(f.bake_beats("web", id("d3"), version("1.0")), 0)
    assert_false(Bool(f.get_in("web", id("d3"))))


# ---- a deferral of an installer the host does not list -------------------------------------------------------------


def test_a_deferral_for_an_installer_not_listed_opens_no_wait() raises:
    """defer.rs:147 and picks_tests.rs:148: a deferral for the reason `installer_not_listed` opens no wait (the host is
    ordered again at once, once its installers are heard), ends the wait a deferral of another reason opened, and ends
    the order it declines. Catches a wait held for a host that only needs the coordinator's next pick."""
    var backoff = DeferBackoff.default()
    var f = Fleet(0, QUIET_START)
    f.record_named_in("web", id("d1"), "storage", _declined("2.0", "drain_bound", 0), 1000)
    assert_equal(_int(f.deferred_until("web", id("d1"), version("2.0"), backoff)), 1300, "the first wait is 300 s")
    f.record_named_in("web", id("d1"), "storage", _declined("2.0", String(INSTALLER_NOT_LISTED), 0), 1100)
    assert_false(Bool(f.deferred_until("web", id("d1"), version("2.0"), backoff)), "the other wait is over")
    f.record_named_in("web", id("d2"), "storage", _declined("2.0", String(INSTALLER_NOT_LISTED), 600), 1000)
    assert_false(Bool(f.deferred_until("web", id("d2"), version("2.0"), backoff)), "a first deferral opens none")

    var g = Fleet(0, QUIET_START)
    _heard(g, "d3", AT)
    g.order("web", id("d3"), version("2.0"), AT)
    assert_true(g.is_ordered("web", id("d3"), AT + 1))
    g.record_named_in("web", id("d3"), "storage", _declined("2.0", String(INSTALLER_NOT_LISTED), 0), AT + 5)
    assert_false(g.is_ordered("web", id("d3"), AT + 5), "the declined order is over")
    assert_false(Bool(g.deferred_until("web", id("d3"), version("2.0"), backoff)))


# ---- the moves -----------------------------------------------------------------------------------------------------


def test_an_update_outside_the_counted_services_holds_the_host_only_while_it_moves() raises:
    """moving_tests.rs:855: a record outside the services' counts that says the host updates holds the host busy for
    another service only while it moves into a group, and never for the service it was recorded under. Catches a host
    that stopped being counted for a service holding every other service's order for as long as it says it updates, in
    a coordinator that moves no host."""
    var now = 1000
    var f = Fleet(0, QUIET_START)
    f.record_outside_in("left", id("h"), "daemon", updating(beat("1.0"), "2.0"), now)
    assert_false(f.is_busy_besides("other", id("h"), now))
    assert_false(f.is_busy_besides("other", id("h2"), now))
    f.moves.begin(id("h"), GroupName.parse("new"))
    assert_true(f.is_busy_besides("other", id("h"), now))
    assert_false(f.is_busy_besides("left", id("h"), now))
    assert_false(f.is_busy_besides("other", id("h2"), now))


def test_the_fleets_move_of_a_host_is_what_its_record_says() raises:
    """moving_tests.rs:597: a host the record says is moving into a group gets a move that is not admitted, a move into
    another group replaces it and its admission, and a record that says it is not moving, or in no group, ends it.
    Catches an admission to one group carried over to a move into another."""
    var f = Fleet(0, 0)
    var host = id("m1")
    var alpha = Optional[GroupName](GroupName.parse("alpha"))
    var beta = Optional[GroupName](GroupName.parse("beta"))
    f.moves.sync(host, alpha, True)
    assert_true(f.waits_to_move(host))
    f.moves.admit(host, SMap[Version]())
    assert_true(f.is_admitted(host))
    f.moves.sync(host, alpha, True)
    assert_true(f.is_admitted(host))
    f.moves.sync(host, beta, True)
    assert_true(f.waits_to_move(host))
    f.moves.sync(host, beta, False)
    assert_false(f.is_moving(host))
    f.moves.sync(host, beta, True)
    f.moves.sync(host, Optional[GroupName](), True)
    assert_false(f.is_moving(host))


def test_a_host_is_admitted_to_the_packages_of_the_group_it_moves_into() raises:
    """moving.rs:142: the version a host was admitted to is the one of its move into the group of the package, for a
    package the admission names; none for a package it does not name, for the package of another group, for a package
    of no group, before the admission, and for a host that moves nowhere. Catches an admission read for the package of
    another group, which orders the host the version of a group it is not entering."""
    var f = Fleet(0, QUIET_START)
    f.moves.begin(id("h"), GroupName.parse("alpha"))
    assert_false(Bool(f.admitted_at(_group_def("alpha", "web"), id("h"))), "not admitted yet")
    var packages = SMap[Version]()
    packages.put("web", version("2.0"))
    packages.put("db", version("3.0"))
    f.moves.admit(id("h"), packages^)
    assert_equal(_ver(f.admitted_at(_group_def("alpha", "web"), id("h"))), "2.0")
    assert_equal(_ver(f.admitted_at(_group_def("alpha", "db"), id("h"))), "3.0")
    assert_false(Bool(f.admitted_at(_group_def("alpha", "cache"), id("h"))), "a package it was not admitted to")
    assert_false(Bool(f.admitted_at(_group_def("beta", "web"), id("h"))), "the package of another group")
    assert_false(Bool(f.admitted_at(ServiceDef("web", List[String]()), id("h"))), "a package of no group")
    assert_false(Bool(f.admitted_at(_group_def("alpha", "web"), id("h2"))), "a host that moves nowhere")


def _intent(mut f: Fleet, service: String, host: String, generation: Int):
    """An uninstall intent of `generation` of `service` for the host `host`, kept with the others."""
    var marks = f.marks()
    var entries = ServiceAssignments()
    var kept = marks.assignments.get(service)
    if kept:
        entries = kept.take()
    entries.uninstall.put(host, UInt64(generation))
    marks.assignments.put(service, entries^)
    f.set_marks(marks^)


def test_a_host_has_an_uninstall_to_run_for_a_service_it_lists_that_nothing_holds() raises:
    """moving.rs:162: a host has an uninstall to run when it lists a service it has an intent for that is neither held
    nor excluded for it; the order id of an intent is `uninstall-<generation>`, and a host or a service with no intent
    has none. Catches an intent for a service the host does not list holding its move, and a held or an excluded one
    ordered."""
    var f = Fleet(0, QUIET_START)
    assert_false(f.uninstalls_listed(id("d1")), "no node")
    var node = Node("storage", Platform.LINUX_X86_64, AT)
    node.announced.put("web", Health.HEALTHY)
    node.announced.put("db", Health.HEALTHY)
    f.note_node(id("d1"), node^)
    assert_false(f.uninstalls_listed(id("d1")), "no intent")
    _intent(f, "cache", "d1", 1)
    assert_false(f.uninstalls_listed(id("d1")), "an intent for a service the host does not list")
    _intent(f, "web", "d1", 3)
    assert_true(f.uninstalls_listed(id("d1")))
    assert_equal(_str(f.uninstall_order("web", id("d1"))), "uninstall-3")
    assert_false(Bool(f.uninstall_order("web", id("d2"))), "an intent of another host")
    assert_false(Bool(f.uninstall_order("db", id("d1"))), "no intent for the service")

    var holding = f.marks()
    holding.holds.append(HoldMark("web", HoldScope.host("d1")))
    f.set_marks(holding^)
    assert_false(f.uninstalls_listed(id("d1")), "held")
    _intent(f, "db", "d1", 4)
    assert_true(f.uninstalls_listed(id("d1")), "the other service's intent stands")
    var excluding = f.marks()
    _ = excluding.excluded.add(pair_key("db", "d1"))
    f.set_marks(excluding^)
    assert_false(f.uninstalls_listed(id("d1")), "held and excluded")


# ---- a host's slot -------------------------------------------------------------------------------------------------


def test_a_failed_update_holds_the_slot_only_while_the_host_is_not_healthy() raises:
    """silent.rs:74-81: a host whose last update failed and that is neither healthy nor absent holds its slot, at any
    silence; a host whose last update succeeded, or that has none, holds none whatever its health. Catches a failure
    that holds the slot of a healthy host or of a host that rolled back to nothing, and an unhealthy host that holds one
    for an update that succeeded."""
    var failed = last(beat("1.0"), "2.0", Outcome.FAILED)
    var bad = Host("storage", unhealthy(failed.copy()), AT)
    assert_true(bad.failed_unhealthy())
    assert_true(bad.holds_slot())
    assert_true(bad.holds_slot_at(AT + 10 * SILENT_UPDATE_AFTER), "silence frees no failed host")
    assert_false(Host("storage", failed.copy(), AT).failed_unhealthy(), "healthy")
    var absent = failed.copy()
    absent.health = Health.ABSENT
    assert_false(Host("storage", absent^, AT).failed_unhealthy(), "rolled back to nothing")
    var succeeded = unhealthy(last(beat("1.0"), "2.0", Outcome.SUCCEEDED))
    var unwell = Host("storage", succeeded^, AT)
    assert_false(unwell.failed_unhealthy(), "the update succeeded")
    assert_false(unwell.holds_slot_at(AT))
    assert_false(Host("storage", unhealthy(beat("1.0")), AT).failed_unhealthy(), "no update behind it")


def test_a_node_runs_a_service_as_its_agent_when_it_announced_the_order_feature_and_names_itself_so() raises:
    """agent_service.rs:78: a node runs `service` as its agent when its agent announced `ORDER_FEATURE` and names itself
    `service`; an agent that announced no feature, a feature with no agent, and another name are not. Catches a
    daemon's own package ordered like any other, or an agent that announced nothing taken for one that can be told its
    own order."""
    var name = AgentName.parse("web")
    var agent = Optional[Agent](Agent(name.take(), version("1.0")))
    var plain = Node("daemon", Platform.LINUX_X86_64, AT)
    assert_false(runs_itself(plain, "web"), "no feature, no agent")
    plain.agent = agent.copy()
    assert_false(runs_itself(plain, "web"), "an agent that announced nothing")
    var featured = Node("daemon", Platform.LINUX_X86_64, AT)
    featured.features.append(String(ORDER_FEATURE))
    assert_false(runs_itself(featured, "web"), "the feature but no agent")
    featured.agent = agent.copy()
    assert_true(runs_itself(featured, "web"))
    assert_false(runs_itself(featured, "db"), "another service")


def test_regroup_moves_the_host_in_its_node_and_every_record_of_it() raises:
    """Proves: `regroup` puts the host in the new group in its node, in the record a service counts and in the record of
    a service that no longer counts it, and leaves every other host and the other kind of record as they were. A host
    with no node gets no node from it. Catches a regroup that misses the node or the outside records (the host then
    reads as the old group to one rule and as the new one to another), or that moves a host it was not given."""
    var f = Fleet(0, QUIET_START)
    f.note_node(id("a"), Node("storage", Platform.LINUX_X86_64, AT))
    f.record_named_in("web", id("a"), "storage", beat("1.0"), AT)
    f.record_outside_in("db", id("a"), "storage", beat("1.0"), AT)
    f.record_named_in("web", id("b"), "storage", beat("1.0"), AT)
    f.record_named_in("web", id("c"), "storage", beat("1.0"), AT)
    f.regroup(id("a"), "edge")
    f.regroup(id("c"), "edge")
    assert_equal(f.node(id("a")).value().role, "edge", "the node")
    assert_equal(f.get_in("web", id("a")).value().role, "edge", "the counted record")
    assert_false(Bool(f.get_in("db", id("a"))), "the outside record stays outside")
    assert_equal(f.occupant("db", id("a")).value().role, "edge", "the outside record")
    assert_equal(f.get_in("web", id("b")).value().role, "storage", "another host")
    assert_false(Bool(f.node(id("c"))), "no node is made")
    assert_equal(f.get_in("web", id("c")).value().role, "edge", "a host with records and no node")


def test_set_quiet_replaces_the_quiet_window_from_the_same_start() raises:
    """Proves: `started` is the start the fleet was made with, and `set_quiet` replaces how long the fleet is quiet
    after that start, counted from the same start with the end exclusive. Catches a quiet window that keeps the old
    length, is counted from the time it was set, or ends a second early or late."""
    var f = Fleet(500, 30)
    assert_equal(f.started(), 500)
    assert_true(f.is_quiet(529))
    assert_false(f.is_quiet(530))
    f.set_quiet(100)
    assert_equal(f.started(), 500, "the start is kept")
    assert_true(f.is_quiet(530))
    assert_true(f.is_quiet(599))
    assert_false(f.is_quiet(600))
    f.set_quiet(0)
    assert_false(f.is_quiet(500), "no quiet window")


def test_nodes_lists_every_host_with_its_node_in_id_order() raises:
    """Proves: `nodes` gives each host with a node once, with that node, in id order whatever order they were heard in,
    and a node heard again replaces the old one. A fleet with no node gives none. Catches a listing in the order heard,
    a host listed twice, or an entry paired with another host's node."""
    var f = Fleet(0, QUIET_START)
    assert_equal(len(f.nodes()), 0)
    f.note_node(id("b"), Node("storage", Platform.LINUX_X86_64, 7))
    f.note_node(id("a"), Node("daemon", Platform.DARWIN_ARM64, 5))
    f.note_node(id("b"), Node("frontend", Platform.LINUX_X86_64, 9))
    var all = f.nodes()
    assert_equal(len(all), 2)
    assert_equal(all[0].id.as_str(), "a")
    assert_equal(all[0].node.role, "daemon")
    assert_equal(all[0].node.seen, 5)
    assert_true(all[0].node.platform == Platform.DARWIN_ARM64)
    assert_equal(all[1].id.as_str(), "b")
    assert_equal(all[1].node.role, "frontend")
    assert_equal(all[1].node.seen, 9)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
