# =============================================================================
# test_conformance_selftest.mojo -- the suite fails against a backend wrong in the way a clause names.
# =============================================================================
#
# Ports `the_suite_fails_against_a_backend_that_breaks_each_clause`
# (crates/hostkeeper-coordinator/src/store/conformance_tests.rs): against the fake wrong in one way each (`Flawed`), the
# clause that names the fault fails, and every other clause passes.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_store.conformance import Failure, FakeFactory, clause_names, run_all
from hostkeeper_coordinator_store.conformance_flawed import Flaw, Flawed, FlawedFactory, all_flaws


def _failed(flaw: Flaw) -> List[String]:
    var out = List[String]()
    var failed = run_all(FlawedFactory(flaw))
    for one in failed:
        out.append(one.clause.copy())
    return out^


def _expect(flaw: Flaw, clause: String) raises:
    var failed = _failed(flaw)
    assert_equal(len(failed), 1, String(flaw))
    assert_equal(failed[0], clause, String(flaw))


# Proves: a commit of the desired state and more that fails after writing the desired state fails `all_or_nothing`, and no
# other clause.
# Catches: an `all_or_nothing` that passes a half-written commit, or a clause besides it that trips on it.
def test_a_backend_that_writes_half_a_failed_commit_fails_all_or_nothing() raises:
    _expect(Flaw.WRITES_HALF, "all_or_nothing")


# Proves: a load that gives the exclusions in the other order, one that gives no release, and one that gives no API token each
# fail `load_gives_back` alone.
# Catches: a `load_gives_back` that does not read order, releases or tokens.
def test_a_backend_that_loads_a_list_wrongly_fails_load_gives_back() raises:
    _expect(Flaw.DROPS_ORDER, "load_gives_back")
    _expect(Flaw.DROPS_RELEASES, "load_gives_back")
    _expect(Flaw.DROPS_TOKENS, "load_gives_back")


# Proves: a refused commit of the verdicts or the accounts that is written all the same fails `failed_keeps` alone.
# Catches: a `failed_keeps` that passes a part written by a commit refused.
def test_a_backend_that_keeps_a_failed_part_fails_failed_keeps() raises:
    _expect(Flaw.KEEPS_FAILED, "failed_keeps")


# Proves: a backend that says it holds no audit line fails `numbering_continues` alone.
# Catches: a restart that numbers anew without the suite noticing.
def test_a_backend_that_forgets_its_numbers_fails_numbering_continues() raises:
    _expect(Flaw.FORGETS_NUMBERS, "numbering_continues")


# Proves: a page asked for the newest lines that answers the oldest fails `audit_pages` alone.
# Catches: an `audit_pages` that does not ask for the newest page.
def test_a_backend_that_ignores_newest_fails_audit_pages() raises:
    _expect(Flaw.IGNORES_NEWEST, "audit_pages")


# Proves: a spend that records nothing fails `spent_until_past` alone.
# Catches: a replayed token id the suite does not notice.
def test_a_backend_that_forgets_spends_fails_spent_until_past() raises:
    _expect(Flaw.FORGETS_SPENDS, "spent_until_past")


# Proves: every flaw names the clause its own `clause()` says, the flaws are eight and each is written by its name, and what a
# failing clause found is carried by its Failure.
# Catches: a table of flaws that drifts from the clauses, or a report that loses what was found.
def test_each_flaw_names_its_clause_and_what_the_clause_found() raises:
    var flaws = all_flaws()
    assert_equal(len(flaws), 8)
    var names = clause_names()
    for flaw in flaws:
        var failed = run_all(FlawedFactory(flaw))
        assert_equal(len(failed), 1, String(flaw))
        assert_equal(failed[0].clause, flaw.clause())
        assert_true(failed[0].found.byte_length() > 0)
        var found = False
        for name in names:
            if name == flaw.clause():
                found = True
        assert_true(found)
    assert_equal(String(Flaw.WRITES_HALF), "WritesHalf")
    assert_equal(String(Flaw.KEEPS_FAILED), "KeepsFailed")
    assert_equal(String(Flaw.DROPS_TOKENS), "DropsTokens")
    assert_equal(String(Flaw.DROPS_ORDER), "DropsOrder")
    assert_equal(String(Flaw.DROPS_RELEASES), "DropsReleases")
    assert_equal(String(Flaw.FORGETS_NUMBERS), "ForgetsNumbers")
    assert_equal(String(Flaw.IGNORES_NEWEST), "IgnoresNewest")
    assert_equal(String(Flaw.FORGETS_SPENDS), "ForgetsSpends")
    assert_true(Flaw.WRITES_HALF != Flaw.KEEPS_FAILED)
    assert_equal(String(Failure(String("a"), String("b"))), "a: b")
    assert_true(Failure(String("a"), String("b")) == Failure(String("a"), String("b")))
    assert_true(Failure(String("a"), String("b")) != Failure(String("a"), String("c")))
    assert_equal(len(run_all(FakeFactory())), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
