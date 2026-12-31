# =============================================================================
# test_bake_canary.mojo -- `bake_beats` and `canary`: baking, a pending promotion, and the canary stage.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/bake_canary_tests.rs. Every time is explicit; the fleets are built beat
# by beat. bake.rs and canary.rs hold no test module of their own.
#
# Rust tests not ported here, each because it needs `converge_service` or the coordinator's test rig, which this
# package does not hold:
#   - a_pending_or_baking_host_keeps_the_service_in_progress: reads the service's state from `converge_service`.
#   - a_failed_canary_blocks_the_service_and_orders_nobody_else: its last assertion reads the service's state from
#     `converge_service` (the gates before it are the decision's, and the test is not split).
#   - a_restart_mid_bake_starts_the_count_again: runs the coordinator of the test rig across a restart.

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Reply

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import (
    LEGACY,
    beat,
    decide_in,
    decide_why,
    desired,
    id,
    role,
    unhealthy,
    updating,
    version,
)


def _definition(extra: String) -> String:
    """`kbf` replaced by a service of daemons with the definition lines `extra` (`bake_beats`, `canary`) in its table."""
    return String("[[service]]\nname = \"kbf\"\n") + extra + String("\nroles = [\"daemon\"]\n")


def _services(extra: String) raises -> Services:
    return Services.parse(_definition(extra))


def _all(want: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put(String(LEGACY), want.copy())
    return out^


def _one_daemon_at_a_time() raises -> Desired:
    """The desired state `2.0` that lets one host of the daemon role update at a time."""
    var want = desired("2.0", 0, 0)
    want.max_updating.set(String("daemon"), 1)
    return want^


def _why_under(want: Desired, s: Services, f: Fleet, host: String, now: Int) raises -> Decision:
    """The decision for `host` under the desired state `want`, held to the reply the host is sent."""
    var decision = decide_why(s, _all(want), String(LEGACY), f, id(host), now)
    var reply = decide_in(s, _all(want), String(LEGACY), f, id(host), now)
    if decision.kind == Decision.UPDATE:
        assert_true(reply == Reply.update(decision.version.value().copy()))
    else:
        assert_true(reply == Reply.nothing())
    return decision^


def _why(s: Services, f: Fleet, host: String, now: Int) raises -> Decision:
    return _why_under(desired("2.0", 0, 0), s, f, host, now)


def _go() raises -> Decision:
    return Decision.update(version("2.0"))


def _gate(why: Gate) -> Decision:
    return Decision.gate(why)


def _beats(mut f: Fleet, host: String, b: Heartbeat, at: Int) raises:
    f.record_in(String(LEGACY), id(host), role("daemon"), b.copy(), at)


def _fresh() -> Fleet:
    return Fleet(0, QUIET_START)


def _started(mut f: Fleet, at: Int) raises:
    _beats(f, "a", beat("1.0"), at)
    _beats(f, "b", beat("1.0"), at)
    _beats(f, "c", beat("1.0"), at)


def _started_others(mut f: Fleet, at: Int) raises:
    _beats(f, "b", beat("1.0"), at)
    _beats(f, "c", beat("1.0"), at)


def _pending(running: String) raises -> Heartbeat:
    var b = beat(running)
    b.promotion_pending = True
    return b^


def test_bake_zero_changes_nothing() raises:
    """With `bake_beats` absent, and with it zero, a host at the desired version holds no slot: the next host is
    ordered at once, as before, and the definition is the same one."""
    assert_true(_services("bake_beats = 0") == _services(""), "zero is the default")
    var extras = List[String]()
    extras.append("")
    extras.append("bake_beats = 0")
    for i in range(len(extras)):
        var s = _services(extras[i])
        var f = _fresh()
        _beats(f, "a", beat("2.0"), 100)
        _beats(f, "b", beat("1.0"), 100)
        assert_equal(_why(s, f, "b", 100), _go())


def test_an_updated_host_holds_its_slot_until_it_has_beaten_healthy_bake_beats_times() raises:
    """With `bake_beats = 3` and one slot, the host that updated holds the slot through its first two healthy beats at
    the new version and frees it at the third."""
    var s = _services("bake_beats = 3")
    var f = _fresh()
    _beats(f, "b", beat("1.0"), 100)
    var times: List[Int] = [100, 115, 130]
    for n in range(len(times)):
        var at = times[n]
        _beats(f, "a", beat("2.0"), at)
        _beats(f, "b", beat("1.0"), at)
        var expect = _gate(Gate.BAKING) if n < 2 else _go()
        assert_equal(_why(s, f, "b", at), expect, String("after beat ") + String(n + 1))


def test_an_unhealthy_or_updating_beat_resets_the_bake() raises:
    """An unhealthy beat, an updating beat or a pending promotion each start the count again: two healthy beats before
    and two after are not three in a row."""
    var breaks = List[Heartbeat]()
    breaks.append(unhealthy(beat("2.0")))
    breaks.append(updating(beat("2.0"), "2.0"))
    breaks.append(_pending("2.0"))
    for i in range(len(breaks)):
        var s = _services("bake_beats = 3")
        var f = _fresh()
        var at = 100
        var sequence = List[Heartbeat]()
        sequence.append(beat("2.0"))
        sequence.append(beat("2.0"))
        sequence.append(breaks[i].copy())
        sequence.append(beat("2.0"))
        sequence.append(beat("2.0"))
        for j in range(len(sequence)):
            _beats(f, "a", sequence[j], at)
            at += 15
        _beats(f, "b", beat("1.0"), at)
        assert_equal(_why(s, f, "b", at), _gate(Gate.BAKING), "two beats since")
        _beats(f, "a", beat("2.0"), at)
        assert_equal(_why(s, f, "b", at), _go(), "three beats since")


def test_a_baking_host_that_went_silent_frees_its_slot() raises:
    """A baking host that is silent for the down limit does not hold its slot: the fleet is not stalled by a host that
    cannot finish baking."""
    var s = _services("bake_beats = 3")
    var f = _fresh()
    _beats(f, "a", beat("2.0"), 100)
    _beats(f, "b", beat("1.0"), 100)
    assert_equal(_why(s, f, "b", 100), _gate(Gate.BAKING))
    _beats(f, "b", beat("1.0"), 145)
    assert_equal(_why(s, f, "b", 145), _go())


def test_a_slot_held_by_an_update_is_no_slot_not_baking() raises:
    """A slot held by a host that is updating is a slot held, not a bake: with one stage and `max_updating` of 1 for
    the role the reason is `no_slot`. With the default plan the second host is not in the stage yet, and says so."""
    var one_stage = _services("bake_beats = 3\nstages = [100]")
    var f = _fresh()
    _beats(f, "a", updating(beat("1.0"), "2.0"), 100)
    _beats(f, "b", beat("1.0"), 100)
    var one = _one_daemon_at_a_time()
    assert_equal(_why_under(one, one_stage, f, "b", 100), _gate(Gate.NO_SLOT))
    var plan = _services("bake_beats = 3")
    assert_equal(_why(plan, f, "b", 100), _gate(Gate.STAGE_WAIT))


def test_max_updating_caps_a_role_within_a_stage() raises:
    """`max_updating` of the desired state caps the hosts of a role that update at once inside a stage: the default for
    the daemon role lets two go and holds the third; a number of 1 holds the second; a number of 0 holds the role."""
    var s = _services("stages = [100]")
    var f = _fresh()
    _started(f, 100)
    var by_default = desired("2.0", 0, 0)
    assert_equal(_why_under(by_default, s, f, "a", 100), _go())
    f.order(String(LEGACY), id("a"), version("2.0"), 100)
    assert_equal(_why_under(by_default, s, f, "b", 100), _go())
    f.order(String(LEGACY), id("b"), version("2.0"), 100)
    assert_equal(_why_under(by_default, s, f, "c", 100), _gate(Gate.NO_SLOT))
    var one = _one_daemon_at_a_time()
    var zero = desired("2.0", 0, 0)
    zero.max_updating.set(String("daemon"), 0)
    var fresh = _fresh()
    _started(fresh, 100)
    assert_equal(_why_under(zero, s, fresh, "a", 100), _gate(Gate.NO_SLOT))
    var single = _fresh()
    _started(single, 100)
    single.order(String(LEGACY), id("a"), version("2.0"), 100)
    assert_equal(_why_under(one, s, single, "b", 100), _gate(Gate.NO_SLOT))


def test_promotion_pending_holds_the_slot_and_is_not_up_until_it_clears() raises:
    """A pending promotion holds the slot, and the host is not up: the next host waits while it is pending and goes
    when it clears."""
    var pending = _pending("2.0")
    var slot = _services("stages = [100]")
    var one = _one_daemon_at_a_time()
    var f = _fresh()
    _beats(f, "a", pending, 100)
    _beats(f, "b", beat("1.0"), 100)
    assert_equal(_why_under(one, slot, f, "b", 100), _gate(Gate.NO_SLOT))
    var a = f.get_in(String(LEGACY), id("a"))
    assert_true(Bool(a), "a")
    assert_false(f.is_up(String(LEGACY), id("a"), a.value().copy(), 100), "a is not up")
    _beats(f, "a", beat("2.0"), 115)
    _beats(f, "b", beat("1.0"), 115)
    assert_equal(_why_under(one, slot, f, "b", 115), _go())


def test_with_a_canary_of_one_nobody_else_is_ordered_until_it_has_baked() raises:
    """With a canary of one, the first host to ask alone is ordered. The others are not followed until it has baked:
    not while ordered, updating, or baking; when its second healthy beat comes the plan enters its second stage and
    the next host goes."""
    var s = _services("bake_beats = 2\ncanary = { count = 1 }")
    var f = _fresh()
    _started(f, 100)
    assert_equal(_why(s, f, "a", 100), _go())
    f.order(String(LEGACY), id("a"), version("2.0"), 100)
    assert_equal(_why(s, f, "a", 100), _go(), "its own order does not hold it")
    assert_equal(_why(s, f, "b", 100), _gate(Gate.STAGE_WAIT), "ordered")
    assert_equal(_why(s, f, "c", 100), _gate(Gate.STAGE_WAIT), "ordered")
    _beats(f, "a", updating(beat("1.0"), "2.0"), 115)
    _started_others(f, 115)
    assert_equal(_why(s, f, "b", 115), _gate(Gate.STAGE_WAIT), "updating")
    _beats(f, "a", beat("2.0"), 130)
    _started_others(f, 130)
    assert_equal(_why(s, f, "b", 130), _gate(Gate.BAKING), "one beat")
    _beats(f, "a", beat("2.0"), 145)
    _started_others(f, 145)
    assert_equal(_why(s, f, "b", 145), _go(), "baked")
    f.order(String(LEGACY), id("b"), version("2.0"), 145)
    assert_equal(
        _why(s, f, "c", 145),
        _gate(Gate.STAGE_WAIT),
        "the second stage holds two hosts, and the canary is one",
    )


def test_a_canary_with_a_pending_promotion_keeps_the_gate_closed() raises:
    """A canary at the desired version whose promotion is pending has not baked: the next stage is not entered,
    whatever the bake count says, and it is when the promotion clears."""
    var s = _services("canary = { count = 1 }")
    var f = _fresh()
    _started(f, 100)
    _beats(f, "a", _pending("2.0"), 115)
    _started_others(f, 115)
    assert_equal(_why(s, f, "b", 115), _gate(Gate.STAGE_WAIT))
    _beats(f, "a", beat("2.0"), 130)
    _started_others(f, 130)
    assert_equal(_why(s, f, "b", 130), _go())


def test_a_canary_of_two_orders_two_hosts() raises:
    """A canary of two lets two hosts go; the third waits until both have baked."""
    var s = _services("canary = { count = 2 }")
    var f = _fresh()
    _started(f, 100)
    assert_equal(_why(s, f, "a", 100), _go())
    f.order(String(LEGACY), id("a"), version("2.0"), 100)
    assert_equal(_why(s, f, "b", 100), _go())
    f.order(String(LEGACY), id("b"), version("2.0"), 100)
    assert_equal(_why(s, f, "c", 100), _gate(Gate.STAGE_WAIT))
    _beats(f, "a", beat("2.0"), 115)
    _started_others(f, 115)
    assert_equal(_why(s, f, "c", 115), _gate(Gate.STAGE_WAIT), "one baked")
    _beats(f, "b", beat("2.0"), 115)
    assert_equal(_why(s, f, "c", 115), _go(), "two baked")


def test_a_host_that_is_down_and_never_started_takes_no_place_in_the_canary_stage() raises:
    """A host that went silent before it was ever ordered takes no place in the canary stage: the host that asks takes
    it, and the next waits."""
    var s = _services("canary = { count = 1 }")
    var f = _fresh()
    _started(f, 100)
    _beats(f, "b", beat("1.0"), 200)
    _beats(f, "c", beat("1.0"), 200)
    assert_equal(_why(s, f, "b", 200), _go())
    f.order(String(LEGACY), id("b"), version("2.0"), 200)
    assert_equal(_why(s, f, "c", 200), _gate(Gate.STAGE_WAIT))


def test_one_that_started_and_went_down_frees_its_place_but_keeps_its_slot() raises:
    """A host that started and then went silent leaves the plan, so its place in the canary stage is free for the next
    host; the update it was running still holds its slot, so with one daemon updating at a time the next host waits on
    it."""
    var s = _services("canary = { count = 1 }")
    var f = _fresh()
    _beats(f, "a", updating(beat("1.0"), "2.0"), 100)
    _beats(f, "b", beat("1.0"), 200)
    _beats(f, "c", beat("1.0"), 200)
    assert_equal(_why(s, f, "b", 200), _go(), "the place is free")
    var one = _one_daemon_at_a_time()
    assert_equal(_why_under(one, s, f, "b", 200), _gate(Gate.NO_SLOT))
    assert_equal(_why_under(one, s, f, "c", 200), _gate(Gate.NO_SLOT))


def test_the_first_host_to_ask_takes_the_canary_place_whatever_the_role() raises:
    """A canary place goes to the first host to ask whatever the roles: the host with the larger id is ordered when it
    asks first, in any role, and a host of another role waits for the canary to bake like every other."""
    var text = String(
        "[[service]]\nname = \"kbf\"\ncanary = { count = 1 }\nroles = [\"frontend\", \"storage\"]\n"
    )
    var s = Services.parse(text)
    var f = _fresh()
    f.record_in(String(LEGACY), id("a1"), role("frontend"), beat("1.0"), 100)
    f.record_in(String(LEGACY), id("s1"), role("storage"), beat("1.0"), 100)
    assert_equal(_why(s, f, "s1", 100), _go())
    f.order(String(LEGACY), id("s1"), version("2.0"), 100)
    assert_equal(_why(s, f, "a1", 100), _gate(Gate.STAGE_WAIT))


def _refused(extra: String) raises -> String:
    try:
        _ = Services.parse(_definition(extra))
    except e:
        return String(e)
    raise Error("accepted: " + extra)


def test_the_definition_reads_bake_and_canary_and_refuses_the_rest() raises:
    """The fields are read from a definition and refused where they are not usable: over the cap, a canary of none, and
    the roles and labels form of the canary (a later change)."""
    var s = _services("bake_beats = 100\ncanary = { count = 2 }")
    var kbf = s.get(String(LEGACY)).value().copy()
    assert_equal(kbf.bake_beats, 100)
    assert_true(Bool(kbf.canary))
    assert_equal(kbf.canary.value().count, 2)
    assert_true("bake_beats" in _refused("bake_beats = 101"))
    assert_true("100" in _refused("bake_beats = 101"))
    assert_true("canary" in _refused("canary = { count = 0 }"))
    assert_true("unknown field `roles`" in _refused("canary = { roles = [\"daemon\"] }"))
    assert_true("unknown field `labels`" in _refused("canary = { labels = { a = \"b\" } }"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
