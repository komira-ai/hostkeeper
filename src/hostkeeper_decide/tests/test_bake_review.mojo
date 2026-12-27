# =============================================================================
# test_bake_review.mojo -- bake and canary, second pass: gaps in the heartbeats, silent or pending hosts, and what
# keeps the other hosts waiting while a canary goes.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/bake_review_tests.rs: every test of it is here. Its builders come from
# bake_canary_tests.rs in Rust; a test file cannot import a sibling test file, so the ones it uses are written again
# below, as in test_bake_canary.mojo.

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_wire import DeferredReport, Heartbeat, Reply, Token

from hostkeeper_decide.consts import QUIET_START, SILENT_UPDATE_AFTER
from hostkeeper_decide.decide_types import Decision, Gate, Skip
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


def _skip(why: Skip) -> Decision:
    return Decision.skip(why)


def _beats(mut f: Fleet, host: String, b: Heartbeat, at: Int) raises:
    f.record_in(String(LEGACY), id(host), role("daemon"), b.copy(), at)


def _fresh() -> Fleet:
    return Fleet(0, QUIET_START)


def _pending(running: String) raises -> Heartbeat:
    var b = beat(running)
    b.promotion_pending = True
    return b^


def _beat_both_and_ask(mut f: Fleet, s: Services, at: Int, expect: Decision) raises:
    """`a` at the desired version and `b` behind it both beat at `at`; `b` asks."""
    _beats(f, "a", beat("2.0"), at)
    _beats(f, "b", beat("1.0"), at)
    assert_equal(_why(s, f, "b", at), expect, String("at ") + String(at))


def test_a_host_silent_past_the_down_limit_restarts_its_bake() raises:
    """A host that was silent for the down limit or more has not proven what it ran meanwhile: when it comes back its
    count starts again, so a flapping host never finishes baking on beats separated by gaps. Two beats, a gap of 85 s,
    then it needs three more."""
    var s = _services("bake_beats = 3")
    var f = _fresh()
    _beats(f, "a", beat("2.0"), 100)
    _beats(f, "a", beat("2.0"), 115)
    _beat_both_and_ask(f, s, 200, _gate(Gate.BAKING))
    _beat_both_and_ask(f, s, 215, _gate(Gate.BAKING))
    _beat_both_and_ask(f, s, 230, _go())


def _gap_case(s: Services, gap: Int, expect: Decision) raises:
    var f = _fresh()
    _beats(f, "a", beat("2.0"), 100)
    var at = 100 + gap
    _beats(f, "a", beat("2.0"), at)
    _beats(f, "b", beat("1.0"), at)
    assert_equal(_why(s, f, "b", at), expect, String("gap ") + String(gap))


def test_a_gap_of_the_down_limit_restarts_the_bake_and_one_second_less_does_not() raises:
    """The gap that restarts a bake is the liveness limit itself: a beat 44 s after the last one keeps the count, one
    45 s after it starts the count again."""
    var s = _services("bake_beats = 2")
    _gap_case(s, 44, _go())
    _gap_case(s, 45, _gate(Gate.BAKING))


def test_an_unhealthy_host_at_the_desired_version_holds_baking() raises:
    """An unhealthy host at the desired version has not baked: it is no longer counted up, and the next host waits on
    it. It is the stage that waits, not a slot: with the default plan the second host says `stage_wait` while the host
    is not up and `baking` once it beats healthy; with one stage and one daemon at a time the unhealthy host holds no
    update slot, so the second host is not held by `max_updating`."""
    var s = _services("bake_beats = 3")
    var f = _fresh()
    _beats(f, "a", unhealthy(beat("2.0")), 100)
    _beats(f, "b", beat("1.0"), 100)
    assert_equal(_why(s, f, "b", 100), _gate(Gate.STAGE_WAIT))
    var one_stage = _services("bake_beats = 3\nstages = [100]")
    var one = _one_daemon_at_a_time()
    assert_equal(_why_under(one, one_stage, f, "b", 100), _go())

    _beats(f, "a", beat("2.0"), 115)
    _beats(f, "b", beat("1.0"), 115)
    assert_equal(_why(s, f, "b", 115), _gate(Gate.BAKING))


def test_a_silent_pending_host_holds_its_slot() raises:
    """A host whose promotion is pending holds its slot also when it goes silent, as an updating host does: the
    coordinator has no bound of its own on a promotion, and a silent host mid-promotion keeps the slot while it has
    been silent for less than `SILENT_UPDATE_AFTER`. At that bound its last word holds nothing and the slot is
    free."""
    var s = _services("")
    var f = _fresh()
    _beats(f, "a", _pending("2.0"), 100)
    _beats(f, "b", beat("1.0"), 1000)
    var one = _one_daemon_at_a_time()
    assert_equal(_why_under(one, s, f, "b", 1000), _gate(Gate.NO_SLOT))
    assert_equal(
        _why(s, f, "b", 1000),
        _go(),
        "the default for the daemon role is two at a time",
    )
    _beats(f, "b", beat("1.0"), 100 + SILENT_UPDATE_AFTER - 1)
    assert_equal(_why_under(one, s, f, "b", 100 + SILENT_UPDATE_AFTER - 1), _gate(Gate.NO_SLOT), "a second before")
    _beats(f, "b", beat("1.0"), 100 + SILENT_UPDATE_AFTER)
    assert_equal(_why_under(one, s, f, "b", 100 + SILENT_UPDATE_AFTER), _go(), "at the bound")


def _ask(s: Services, f: Fleet, want: String) raises -> Decision:
    return decide_why(s, _all(desired(want, 0, 0)), String(LEGACY), f, id("a"), 100)


def test_a_pending_host_is_ordered_a_new_desired_version() raises:
    """A pending promotion is for the version the host runs: a new desired version is ordered to the host at its next
    beat, and the version it has is told nothing."""
    var s = _services("")
    var f = _fresh()
    _beats(f, "a", _pending("2.0"), 100)
    assert_equal(_ask(s, f, "2.0"), _skip(Skip.UP_TO_DATE))
    assert_equal(_ask(s, f, "3.0"), Decision.update(version("3.0")))


def _refused(extra: String) raises -> String:
    try:
        _ = Services.parse(_definition(extra))
    except e:
        return String(e)
    raise Error("accepted: " + extra)


def test_a_canary_count_over_the_cap_is_refused() raises:
    """A canary count over the cap is refused, with the field named."""
    var err = _refused("canary = { count = 10001 }")
    assert_true("canary count is not 1 to 10000" in err, err)


def test_a_service_that_cannot_start_yet_holds_all_its_hosts_on_rollout_elsewhere() raises:
    """A service that cannot start its rollout yet holds every host of it: another service has an update live (a host
    of it updating), and every host of the canary service says `rollout_elsewhere`, whichever would be first to ask.
    When the other update ends, the first host to ask goes and the rest wait for the canary."""
    var text = _definition("canary = { count = 1 }") + String("[[service]]\nname = \"other\"\nroles = [\"daemon\"]\n")
    var s = Services.parse(text)
    var f = _fresh()
    var hosts = List[String]()
    hosts.append("a")
    hosts.append("b")
    hosts.append("c")
    for i in range(len(hosts)):
        _beats(f, hosts[i], beat("1.0"), 100)
    f.record_in("other", id("x"), role("daemon"), updating(beat("1.0"), "2.0"), 100)
    for i in range(len(hosts)):
        assert_equal(_why(s, f, hosts[i], 100), _gate(Gate.ROLLOUT_ELSEWHERE), hosts[i])
    f.record_in("other", id("x"), role("daemon"), beat("1.0"), 115)
    for i in range(len(hosts)):
        _beats(f, hosts[i], beat("1.0"), 115)
    assert_equal(_why(s, f, "a", 115), _go())
    f.order(String(LEGACY), id("a"), version("2.0"), 115)
    assert_equal(_why(s, f, "b", 115), _gate(Gate.STAGE_WAIT))
    assert_equal(_why(s, f, "c", 115), _gate(Gate.STAGE_WAIT))


def test_a_deferring_host_does_not_take_the_canary_place() raises:
    """A host that declined the update takes no place in the canary stage while its wait lasts: the next host to ask is
    the canary, the deferring host says `deferred`, and when the wait is over it is the first candidate again."""
    var s = _services("canary = { count = 1 }")
    var declined = beat("1.0")
    declined.deferred = Optional[DeferredReport](
        DeferredReport(version("2.0"), Token.parse("drain_bound").value().copy(), 300)
    )
    var f = _fresh()
    _beats(f, "a", declined, 100)
    _beats(f, "b", beat("1.0"), 100)
    _beats(f, "c", beat("1.0"), 100)
    assert_equal(_why(s, f, "a", 100), _skip(Skip.DEFERRED))
    assert_equal(_why(s, f, "b", 100), _go())
    f.order(String(LEGACY), id("b"), version("2.0"), 100)
    assert_equal(_why(s, f, "c", 100), _gate(Gate.STAGE_WAIT))
    var again = _fresh()
    again.record_in(String(LEGACY), id("a"), role("daemon"), declined.copy(), 100)
    _beats(again, "a", beat("1.0"), 5000)
    _beats(again, "b", beat("1.0"), 5000)
    _beats(again, "c", beat("1.0"), 5000)
    assert_equal(_why(s, again, "a", 5000), _go())
    again.order(String(LEGACY), id("a"), version("2.0"), 5000)
    assert_equal(_why(s, again, "b", 5000), _gate(Gate.STAGE_WAIT))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
