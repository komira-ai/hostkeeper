# =============================================================================
# test_verbs_maintain_tokens.mojo -- the tokens of the eight refusals `maintain` answers with (`hostkeeper_daemon.refusal`).
# =============================================================================
#
# New in the Mojo port (it replaces the seam test that pinned the one refusal `maintain` used to give): the coordinator reads the
# token, so each is pinned word for word:
#   * test_the_refusals_of_maintain_have_the_tokens_the_coordinator_reads: `busy`, `stale_try`, `not_halted`, `invalid_order`,
#     `store_failed`, `record_newer`, `record_unreadable` and `release_unreadable`. Catches a refusal renamed, which the coordinator
#     would read as an unknown answer.
#   * test_a_refusal_of_maintain_is_not_another_one: the eight tokens are distinct. Catches two refusals sharing a token.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.refusal import Refusal


def _tokens() -> List[String]:
    var out = List[String]()
    out.append(Refusal.BUSY.token())
    out.append(Refusal.STALE_TRY.token())
    out.append(Refusal.NOT_HALTED.token())
    out.append(Refusal.INVALID_ORDER.token())
    out.append(Refusal.STORE_FAILED.token())
    out.append(Refusal.RECORD_NEWER.token())
    out.append(Refusal.RECORD_UNREADABLE.token())
    out.append(Refusal.RELEASE_UNREADABLE.token())
    return out^


# Proves each of the eight refusals has the token the coordinator reads.
def test_the_refusals_of_maintain_have_the_tokens_the_coordinator_reads() raises:
    var tokens = _tokens()
    var expected = List[String]()
    expected.append("busy")
    expected.append("stale_try")
    expected.append("not_halted")
    expected.append("invalid_order")
    expected.append("store_failed")
    expected.append("record_newer")
    expected.append("record_unreadable")
    expected.append("release_unreadable")
    assert_equal(tokens, expected)


# Proves no two of the eight share a token.
def test_a_refusal_of_maintain_is_not_another_one() raises:
    var tokens = _tokens()
    for i in range(len(tokens)):
        for j in range(i + 1, len(tokens)):
            assert_true(tokens[i] != tokens[j], tokens[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
