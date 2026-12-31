# =============================================================================
# test_decide_types.mojo -- the spellings and orders of the decision's plain types, the saturating arithmetic of the
# spans of time, the rollout's kept position and the grammar of a short name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import PackageDigest, Reply, Version

from hostkeeper_decide._text import is_name
from hostkeeper_decide.consts import sat_add, sat_mul, sat_pow, sat_sub
from hostkeeper_decide.decide_types import Decision, Gate, Skip, Why, reply_of
from hostkeeper_decide.plan import Advance, Plan, Share, StageDef
from hostkeeper_decide.rollouts import Pause, Rollout
from hostkeeper_decide.stage_types import HostState, Wait
from hostkeeper_decide.testing import digest, version


def _text(value: Decision) -> String:
    var out = String()
    value.write_to(out)
    return out^


def _digest(n: Int) raises -> PackageDigest:
    var parsed = PackageDigest.parse(digest(n))
    if not parsed:
        raise Error("not a digest")
    return parsed.take()


def _gates() -> List[Gate]:
    """Every variant of `Gate`, in the order of the Rust enum."""
    var out = List[Gate]()
    out.append(Gate.HALTED)
    out.append(Gate.HALTED_HERE)
    out.append(Gate.STALE_HALT_HERE)
    out.append(Gate.HELD)
    out.append(Gate.BAD)
    out.append(Gate.BELOW_MIN_VERSION)
    out.append(Gate.UPDATING)
    out.append(Gate.CORDONED_FOR_REPAIR)
    out.append(Gate.BUSY_ELSEWHERE)
    out.append(Gate.NO_SLOT)
    out.append(Gate.QUIET)
    out.append(Gate.CANARY_WAIT)
    out.append(Gate.BAKING)
    out.append(Gate.PAUSED)
    out.append(Gate.ADVANCE_WAIT)
    out.append(Gate.STAGE_FAILED)
    out.append(Gate.STAGE_WAIT)
    out.append(Gate.BELOW_MIN_UP)
    out.append(Gate.ROLLOUT_ELSEWHERE)
    out.append(Gate.INSTALL_ORDER)
    out.append(Gate.UNINSTALL_ORDER)
    out.append(Gate.MOVING)
    return out^


def test_every_gate_is_spelled_in_snake_case_as_the_status_says_it() raises:
    """Proves: each gate, in the order of the Rust enum, is written as serde's `snake_case` writes its variant
    (decide.rs:150-225), by `as_str` and by `write`, and the 22 are all there. Catches: a variant spelled wrong or
    moved, which the status would then report under another name."""
    var gates = _gates()
    var names = List[String]()
    names.append("halted")
    names.append("halted_here")
    names.append("stale_halt_here")
    names.append("held")
    names.append("bad")
    names.append("below_min_version")
    names.append("updating")
    names.append("cordoned_for_repair")
    names.append("busy_elsewhere")
    names.append("no_slot")
    names.append("quiet")
    names.append("canary_wait")
    names.append("baking")
    names.append("paused")
    names.append("advance_wait")
    names.append("stage_failed")
    names.append("stage_wait")
    names.append("below_min_up")
    names.append("rollout_elsewhere")
    names.append("install_order")
    names.append("uninstall_order")
    names.append("moving")
    assert_equal(len(gates), Gate.COUNT)
    assert_equal(len(names), Gate.COUNT)
    for i in range(len(gates)):
        assert_equal(String(gates[i].as_str()), names[i])
        assert_equal(String(gates[i]), names[i])


def test_gates_differ_by_variant() raises:
    """Proves: two gates are equal exactly when they are the same variant. Catches: a comparison that ignores the
    variant."""
    var gates = _gates()
    for i in range(len(gates)):
        for j in range(len(gates)):
            assert_equal(gates[i] == gates[j], i == j)
            assert_equal(gates[i] != gates[j], i != j)


def _skips() -> List[Skip]:
    """Every variant of `Skip`, in the order of the Rust enum."""
    var out = List[Skip]()
    out.append(Skip.NO_DESIRED)
    out.append(Skip.NOT_A_MEMBER)
    out.append(Skip.UP_TO_DATE)
    out.append(Skip.FAILED_HERE)
    out.append(Skip.DEFERRED)
    out.append(Skip.UNSUPPORTED)
    out.append(Skip.NO_DIGEST)
    out.append(Skip.NO_PACKAGE_FOR_PLATFORM)
    out.append(Skip.NO_TARGET)
    out.append(Skip.NO_BUILD_FOR_HOST)
    out.append(Skip.INSTALLER_DROPPED)
    return out^


def test_every_skip_is_spelled_in_snake_case_as_the_status_says_it() raises:
    """Proves: each skip, in the order of the Rust enum, is written as serde's `snake_case` writes its variant
    (decide.rs:226-275), by `as_str` and by `write`, and the 11 are all there. Catches: a variant spelled wrong or
    moved."""
    var skips = _skips()
    var names = List[String]()
    names.append("no_desired")
    names.append("not_a_member")
    names.append("up_to_date")
    names.append("failed_here")
    names.append("deferred")
    names.append("unsupported")
    names.append("no_digest")
    names.append("no_package_for_platform")
    names.append("no_target")
    names.append("no_build_for_host")
    names.append("installer_dropped")
    assert_equal(len(skips), Skip.COUNT)
    assert_equal(len(names), Skip.COUNT)
    for i in range(len(skips)):
        assert_equal(String(skips[i].as_str()), names[i])
        assert_equal(String(skips[i]), names[i])


def test_skips_differ_by_variant() raises:
    """Proves: two skips are equal exactly when they are the same variant. Catches: a comparison that ignores the
    variant."""
    var skips = _skips()
    for i in range(len(skips)):
        for j in range(len(skips)):
            assert_equal(skips[i] == skips[j], i == j)
            assert_equal(skips[i] != skips[j], i != j)


def test_a_why_is_the_spelling_of_its_gate_or_its_skip() raises:
    """Proves: `Why` writes a gate and a skip each in its own spelling (decide.rs `Why`, untagged over the two
    enums), and a gate is never equal to a skip, even where the two sit on the same first variant. Catches: a `Why`
    that compares only the payload, so that `halted` equals `no_desired`."""
    var closed = Why.gate(Gate.NO_SLOT)
    var skipped = Why.skip(Skip.UP_TO_DATE)
    assert_equal(String(closed), "no_slot")
    assert_equal(String(skipped), "up_to_date")
    assert_equal(String(closed.as_str()), "no_slot")
    assert_equal(String(skipped.as_str()), "up_to_date")
    assert_true(closed == Why.gate(Gate.NO_SLOT))
    assert_false(closed != Why.gate(Gate.NO_SLOT))
    assert_true(closed != Why.gate(Gate.QUIET))
    assert_true(skipped == Why.skip(Skip.UP_TO_DATE))
    assert_true(skipped != Why.skip(Skip.DEFERRED))
    assert_true(Why.gate(Gate.HALTED) != Why.skip(Skip.NO_DESIRED))
    assert_false(Why.gate(Gate.HALTED) == Why.skip(Skip.NO_DESIRED))
    assert_true(Why.skip(Skip.NO_DESIRED) != Why.gate(Gate.HALTED))


def test_a_failed_assertion_names_the_decision_it_found() raises:
    """Proves: `Decision` writes its kind and what it carries: an update its version, an install its version, digest
    and the index digest when there is one, an uninstall its order id and running version, a gate and a skip their
    spellings. The Rust `Decision` has the derived `Debug` for this; the Mojo text is its own and differs from that
    frame only. Catches: a line that drops the digest or the running version, which a failed assertion would show
    without the field that differs."""
    var updated = Decision.update(version("2.0"))
    assert_equal(_text(updated), "update 2.0")
    var installed = Decision.install(version("2.0"), _digest(1), Optional[PackageDigest]())
    assert_equal(_text(installed), String("install 2.0 ", digest(1)))
    var indexed = Decision.install(version("2.0"), _digest(1), Optional[PackageDigest](_digest(2)))
    assert_equal(_text(indexed), String("install 2.0 ", digest(1), " index ", digest(2)))
    var removed = Decision.uninstall(String("order-7"), version("1.5"))
    assert_equal(_text(removed), "uninstall order-7 running 1.5")
    assert_equal(_text(Decision.gate(Gate.BAKING)), "gate baking")
    assert_equal(_text(Decision.skip(Skip.NO_TARGET)), "skip no_target")


def test_a_decision_is_an_order_only_when_it_updates_installs_or_uninstalls() raises:
    """Proves: `is_order` and `why` split the five kinds as decide.rs's `is_order` and `why` do: the first three are
    orders with no why, a gate and a skip are no order and give their why. Catches: a gate counted as an order, which
    would be ordered to a host."""
    var updated = Decision.update(version("2.0"))
    var installed = Decision.install(version("2.0"), _digest(1), Optional[PackageDigest]())
    var removed = Decision.uninstall(String("o"), version("1.0"))
    assert_true(updated.is_order())
    assert_true(installed.is_order())
    assert_true(removed.is_order())
    assert_false(Bool(updated.why()))
    assert_false(Bool(installed.why()))
    assert_false(Bool(removed.why()))
    var gated = Decision.gate(Gate.QUIET)
    var skipped = Decision.skip(Skip.DEFERRED)
    assert_false(gated.is_order())
    assert_false(skipped.is_order())
    assert_true(gated.why().value() == Why.gate(Gate.QUIET))
    assert_true(skipped.why().value() == Why.skip(Skip.DEFERRED))


def test_decisions_are_equal_only_when_they_say_the_same_thing() raises:
    """Proves: two decisions are equal when kind and the fields the kind carries are; a different version, digest,
    index digest, order id, running version, gate or skip makes them differ. Catches: a comparison that skips a
    field, so a test of an order would pass on the wrong digest."""
    var base = Decision.install(version("2.0"), _digest(1), Optional[PackageDigest]())
    assert_true(base == Decision.install(version("2.0"), _digest(1), Optional[PackageDigest]()))
    assert_true(base != Decision.install(version("2.1"), _digest(1), Optional[PackageDigest]()))
    assert_true(base != Decision.install(version("2.0"), _digest(2), Optional[PackageDigest]()))
    assert_true(base != Decision.install(version("2.0"), _digest(1), Optional[PackageDigest](_digest(1))))
    assert_true(Decision.update(version("2.0")) != Decision.update(version("2.1")))
    assert_true(Decision.update(version("2.0")) != base)
    var removed = Decision.uninstall(String("a"), version("1.0"))
    assert_true(removed == Decision.uninstall(String("a"), version("1.0")))
    assert_true(removed != Decision.uninstall(String("b"), version("1.0")))
    assert_true(removed != Decision.uninstall(String("a"), version("1.1")))
    assert_true(Decision.gate(Gate.HELD) == Decision.gate(Gate.HELD))
    assert_true(Decision.gate(Gate.HELD) != Decision.gate(Gate.BAD))
    assert_true(Decision.skip(Skip.DEFERRED) == Decision.skip(Skip.DEFERRED))
    assert_true(Decision.skip(Skip.DEFERRED) != Decision.skip(Skip.NO_DIGEST))
    assert_true(Decision.gate(Gate.HALTED) != Decision.skip(Skip.NO_DESIRED))


def test_only_an_update_goes_out_as_a_json_reply() raises:
    """Proves: the JSON reply of a decision is an update to the version for an update and nothing for an install, an
    uninstall, a gate and a skip (decide.rs `reply_of`: those go only as typed orders). Catches: an install sent as a
    reply an old agent reads as an update."""
    var reply = reply_of(Decision.update(version("2.0")))
    assert_true(reply.is_update())
    assert_equal(String(reply.version().value()), "2.0")
    var nothing = Reply.nothing()
    assert_true(reply_of(Decision.install(version("2.0"), _digest(1), Optional[PackageDigest]())) == nothing)
    assert_true(reply_of(Decision.uninstall(String("o"), version("1.0"))) == nothing)
    assert_true(reply_of(Decision.gate(Gate.QUIET)) == nothing)
    assert_true(reply_of(Decision.skip(Skip.UP_TO_DATE)) == nothing)


def test_every_host_state_is_spelled_in_snake_case_and_ordered_done_first() raises:
    """Proves: the five states are spelled as serde's `snake_case` spells them (stages.rs:268-282) and ordered as the
    derived `Ord` orders them, done first and waiting last, through every comparison operator. Catches: a swapped
    pair, which sorts the members of a plan wrongly."""
    var states = List[HostState]()
    states.append(HostState.DONE)
    states.append(HostState.BAKING)
    states.append(HostState.UPDATING)
    states.append(HostState.FAILED)
    states.append(HostState.WAITING)
    var names = List[String]()
    names.append("done")
    names.append("baking")
    names.append("updating")
    names.append("failed")
    names.append("waiting")
    for i in range(len(states)):
        assert_equal(String(states[i].as_str()), names[i])
        assert_equal(String(states[i]), names[i])
        for j in range(len(states)):
            assert_equal(states[i] == states[j], i == j)
            assert_equal(states[i] != states[j], i != j)
            assert_equal(states[i] < states[j], i < j)
            assert_equal(states[i] <= states[j], i <= j)
            assert_equal(states[i] > states[j], i > j)
            assert_equal(states[i] >= states[j], i >= j)


def test_every_wait_is_spelled_in_snake_case_as_the_status_says_it() raises:
    """Proves: the ten waits, in the order of the Rust enum, are spelled as serde's `snake_case` spells them
    (stages.rs:296-326), by `as_str` and by `write`, and differ by variant. Catches: a variant spelled wrong, which the
    status would report under another name."""
    var waits = List[Wait]()
    waits.append(Wait.HALTED)
    waits.append(Wait.PAUSED)
    waits.append(Wait.QUIET)
    waits.append(Wait.ROLLOUT_ELSEWHERE)
    waits.append(Wait.MANUAL_ADVANCE)
    waits.append(Wait.FAILED_HOST)
    waits.append(Wait.BELOW_MIN_UP)
    waits.append(Wait.UPDATING)
    waits.append(Wait.DEFERRING)
    waits.append(Wait.BAKING)
    var names = List[String]()
    names.append("halted")
    names.append("paused")
    names.append("quiet")
    names.append("rollout_elsewhere")
    names.append("manual_advance")
    names.append("failed_host")
    names.append("below_min_up")
    names.append("updating")
    names.append("deferring")
    names.append("baking")
    for i in range(len(waits)):
        assert_equal(String(waits[i].as_str()), names[i])
        assert_equal(String(waits[i]), names[i])
        for j in range(len(waits)):
            assert_equal(waits[i] == waits[j], i == j)
            assert_equal(waits[i] != waits[j], i != j)


def test_a_kept_position_gives_its_count_for_its_own_version_and_the_first_stage_for_another() raises:
    """Proves: `Rollout.entered_for` is the kept count when the position is for the desired version, and else what
    a plan with none kept has entered: the first stage when it advances by itself, none when it waits for an operator
    (rollouts.rs:83-89). Catches: a count kept for an older version applied to a newer one, which would enter stages
    nobody advanced."""
    var automatic = Plan()
    var kept = Rollout()
    kept.version = Optional[Version](version("2.0"))
    kept.entered = 3
    assert_equal(kept.entered_for(automatic, version("2.0")), 3)
    assert_equal(kept.entered_for(automatic, version("3.0")), 1)
    assert_equal(Rollout().entered_for(automatic, version("2.0")), 1)
    var manual_defs = List[StageDef]()
    manual_defs.append(StageDef(Share.percent(100), Advance.MANUAL))
    var manual = Plan.of_defs(manual_defs^)
    assert_equal(kept.entered_for(manual, version("2.0")), 3)
    assert_equal(kept.entered_for(manual, version("3.0")), 0)


def test_a_position_is_empty_only_when_it_holds_nothing() raises:
    """Proves: a position is empty when it has no version, no stages entered, no hosts done and no pause, and a pause
    alone makes it differ (rollouts.rs:91-95, `Rollout::default()`). Catches: a pause dropped from the comparison, so
    a paused plan is forgotten."""
    assert_true(Rollout().is_empty())
    var paused = Rollout()
    paused.paused = Optional[Pause](Pause(String("op"), String("freeze")))
    assert_false(paused.is_empty())
    var other = Rollout()
    other.paused = Optional[Pause](Pause(String("op"), String("other")))
    assert_true(paused != other)
    assert_true(paused == paused.copy())
    var entered = Rollout()
    entered.entered = 1
    assert_false(entered.is_empty())


def test_saturating_arithmetic_stops_at_the_top_and_the_bottom() raises:
    """Proves: the span arithmetic is the saturating arithmetic of `Duration` and `u64` that defer.rs's `wait` uses
    (defer.rs:78-81): a difference stops at 0, a sum and a product at the largest `Int`, and a power does as
    `saturating_pow` does: 0 to the 0 is 1, 0 and 1 to a power are themselves, and 2 to the 100th stops at the top.
    The top is `Int.max` where Rust's is `u64::MAX`, as consts.mojo says. Catches: an overflow that wraps a long wait
    into a short one."""
    assert_equal(sat_sub(5, 3), 2)
    assert_equal(sat_sub(3, 5), 0)
    assert_equal(sat_add(5, 3), 8)
    assert_equal(sat_add(Int.max, 1), Int.max)
    assert_equal(sat_mul(0, 7), 0)
    assert_equal(sat_mul(7, 0), 0)
    assert_equal(sat_mul(6, 7), 42)
    assert_equal(sat_mul(Int.max, 2), Int.max)
    assert_equal(sat_pow(0, 0), 1)
    assert_equal(sat_pow(5, 0), 1)
    assert_equal(sat_pow(0, 3), 0)
    assert_equal(sat_pow(1, 5), 1)
    assert_equal(sat_pow(2, 10), 1024)
    assert_equal(sat_pow(2, 62), 4611686018427387904)
    assert_equal(sat_pow(2, 63), Int.max)
    assert_equal(sat_pow(2, 100), Int.max)
    assert_equal(sat_pow(16, 1000), Int.max)


def test_a_short_name_is_one_to_the_most_bytes_of_lower_case_digits_and_dashes() raises:
    """Proves: `is_name` takes 1 to `max` bytes of `[a-z0-9-]` and nothing else (hostkeeper-release grammar.rs:20-26):
    the empty text, one byte over the most, an upper-case letter, an underscore, a space and a non-ASCII letter are
    refused, and the longest is taken. Catches: a name let through that the rollout file's own grammar refuses."""
    assert_true(is_name(String("a"), 32))
    assert_true(is_name(String("kbf-2-x9"), 32))
    assert_true(is_name(String("-"), 32))
    assert_true(is_name(String("a") * 32, 32))
    assert_false(is_name(String(""), 32))
    assert_false(is_name(String("a") * 33, 32))
    assert_false(is_name(String("a") * 5, 4))
    assert_false(is_name(String("Abc"), 32))
    assert_false(is_name(String("a_b"), 32))
    assert_false(is_name(String("a b"), 32))
    assert_false(is_name(String("caf") + chr(233), 32))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
