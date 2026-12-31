# =============================================================================
# test_last_refusal.mojo -- the daemon's last refusal of a `maintain` order, kept in memory for the report's `refused`:
# `LastRefusal.answered`, `LastRefusal.last`, `RefusalText`, and the cuts (`cut`, `bounded`) it and the run state make.
# =============================================================================
#
# The port of the `LastRefusal` rows of crates/hostkeeper-daemon/tests/maintain_report.rs (the refusal kept, replaced and ended by
# an answer) without the heartbeat loop of the link crate (step H18); the bounds of
# a_refusal_is_kept_within_the_reports_bounds are in test_maintain_report.mojo, these tests cut the other fields and the edges.
#
# Tests:
#   * test_an_answered_refusal_is_kept_cut_to_the_bounds -- ids of 64 bytes, a token of 64 and a detail of 256 are kept whole; a token
#     of 70 bytes is kept as its first 64, a token of two-byte characters is cut at a character (64 bytes), a run id of 65 bytes
#     and an order id of 66 as their first 64; `cut` itself keeps `max` bytes at a boundary, and a text within it as it is. Catches a
#     bound off by one, a bound counted in characters, and a cut inside a character (which would make the report invalid UTF-8).
#   * test_a_later_refusal_replaces_the_earlier -- the second refusal is the one `last` gives, with its own ids and try. Catches a
#     report that shows the first refusal of a run of refusals.
#   * test_any_other_answer_ends_the_one_kept -- an answer that is not a refusal (none given) leaves none kept, and one that ends the
#     kept refusal does not end the next. Catches a refusal reported long after the coordinator's order was taken.
#   * test_a_copy_shares_the_refusal -- a refusal noted through one copy of the handle is read through the other, and a new
#     `LastRefusal` holds none. Catches a copy with a refusal of its own, which the report would never see.
#   * test_the_refusal_text_compares_by_value_and_says_both_words -- `RefusalText` equality, inequality and its written form.
#     Catches a text compared by its first word only.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.run_state import LastRefusal, RefusalText, bounded, cut


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _refusal(token: String, detail: String) -> Optional[RefusalText]:
    return Optional[RefusalText](RefusalText(token, detail))


def test_an_answered_refusal_is_kept_cut_to_the_bounds() raises:
    var refusals = LastRefusal()
    assert_false(Bool(refusals.last()))

    refusals.answered(_rep("r", 64), _rep("o", 64), 9, _refusal(_rep("t", 64), _rep("d", 256)))
    var whole = refusals.last().value().copy()
    assert_equal(whole.run_id, _rep("r", 64))
    assert_equal(whole.order_id, _rep("o", 64))
    assert_equal(whole.order_try, UInt64(9))
    assert_equal(whole.refusal, _rep("t", 64))
    assert_equal(whole.detail, _rep("d", 256))

    refusals.answered(_rep("r", 65), _rep("o", 66), 1, _refusal(_rep("t", 70), _rep("d", 300)))
    var long = refusals.last().value().copy()
    assert_equal(long.run_id, _rep("r", 64))
    assert_equal(long.order_id, _rep("o", 64))
    assert_equal(long.refusal, _rep("t", 64))
    assert_equal(long.detail, _rep("d", 256))

    refusals.answered("run-1", "order-1", 1, _refusal(_rep("é", 40), "x"))
    assert_equal(refusals.last().value().refusal, _rep("é", 32))
    assert_equal(refusals.last().value().refusal.byte_length(), 64)

    # A character that would end past the bound is left out whole.
    refusals.answered("run-1", "order-1", 1, _refusal(_rep("a", 63) + "é", "x"))
    assert_equal(refusals.last().value().refusal, _rep("a", 63))

    assert_equal(cut("abcdef", 4), "abcd")
    assert_equal(cut("abc", 4), "abc")
    assert_equal(cut("abc", 3), "abc")
    assert_equal(cut("", 4), "")
    assert_equal(cut("aé", 2), "a")
    assert_equal(cut("aé", 3), "aé")
    assert_equal(cut("€", 2), "")
    assert_equal(cut("abc", 0), "")
    assert_equal(bounded(_rep("a", 300)), _rep("a", 256))
    assert_equal(bounded(_rep("a", 255) + "é"), _rep("a", 255))
    assert_equal(bounded("short"), "short")


def test_a_later_refusal_replaces_the_earlier() raises:
    var refusals = LastRefusal()
    refusals.answered("run-1", "order-1", 1, _refusal("busy", "the maintenance turn of order order-0 runs on this host"))
    refusals.answered("run-2", "order-2", 4, _refusal("stale_try", "order order-2 try 4 is older than try 5"))
    var kept = refusals.last().value().copy()
    assert_equal(kept.run_id, "run-2")
    assert_equal(kept.order_id, "order-2")
    assert_equal(kept.order_try, UInt64(4))
    assert_equal(kept.refusal, "stale_try")
    assert_equal(kept.detail, "order order-2 try 4 is older than try 5")


def test_any_other_answer_ends_the_one_kept() raises:
    var refusals = LastRefusal()
    refusals.answered("run-1", "order-1", 1, _refusal("busy", "a turn runs"))
    assert_true(Bool(refusals.last()))
    refusals.answered("run-1", "order-1", 2, Optional[RefusalText]())
    assert_false(Bool(refusals.last()))
    refusals.answered("run-1", "order-1", 2, Optional[RefusalText]())
    assert_false(Bool(refusals.last()))
    refusals.answered("run-1", "order-3", 1, _refusal("busy", "again"))
    assert_equal(refusals.last().value().order_id, "order-3")


def test_a_copy_shares_the_refusal() raises:
    var refusals = LastRefusal()
    var copy = refusals.copy()
    refusals.answered("run-1", "order-1", 1, _refusal("busy", "a turn runs"))
    assert_equal(copy.last().value().detail, "a turn runs")
    copy.answered("run-1", "order-1", 2, Optional[RefusalText]())
    assert_false(Bool(refusals.last()))
    assert_false(Bool(LastRefusal().last()))


def test_the_refusal_text_compares_by_value_and_says_both_words() raises:
    var text = RefusalText("busy", "a turn runs")
    assert_true(text == RefusalText("busy", "a turn runs"))
    assert_true(text != RefusalText("busy", "another"))
    assert_true(text != RefusalText("stale_try", "a turn runs"))
    assert_equal(text.refusal, "busy")
    assert_equal(text.detail, "a turn runs")
    assert_true(String(text).find("busy").or_else(-1) >= 0)
    assert_true(String(text).find("a turn runs").or_else(-1) >= 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
