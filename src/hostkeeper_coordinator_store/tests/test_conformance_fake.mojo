# =============================================================================
# test_conformance_fake.mojo -- every clause of the Backend's contract, on the fake.
# =============================================================================
#
# Ports the fake's line of `the_conformance_suite_passes_on_the_files_the_fake_and_postgres`
# (crates/hostkeeper-coordinator/src/store/conformance_tests.rs): `run(&|_| Box::new(OnFake(Fake::new())))` is empty. The
# files' line is not ported (the files backend, Decision D5); the Postgres store's line is test_pg_conformance.mojo's. Each
# clause is also run alone, so that a failure names the clause.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_store.conformance import (
    FakeFactory,
    OnFake,
    all_or_nothing,
    audit_pages,
    clause_names,
    failed_keeps,
    load_gives_back,
    numbering_continues,
    run_all,
    run_clause,
    spent_until_past,
)
from hostkeeper_coordinator_store.conformance_data import Found


def _said(found: Optional[Found]) -> String:
    if found:
        return found.value().text.copy()
    return String("holds")


# Proves: a commit of several parts that the fake refuses leaves every part as it was, and no audit number is held twice.
# Catches: a fake that writes the desired state of a commit it then refuses.
def test_the_fake_commits_all_or_nothing() raises:
    assert_equal(_said(all_or_nothing(OnFake())), "holds")


# Proves: a load gives back what was committed, in its order: the desired state with its release, the host groups, the
# repositories and the marks, the operations state, the verdicts, the accounts and the layout.
# Catches: a fake that loses a release, a token, or the order of a list.
def test_the_fake_loads_what_was_committed() raises:
    assert_equal(_said(load_gives_back(OnFake())), "holds")


# Proves: a refused commit of the verdicts, or of the accounts, leaves them as they were.
# Catches: a fake that keeps the part of a commit it refused.
def test_the_fake_keeps_a_part_a_failed_commit_named() raises:
    assert_equal(_said(failed_keeps(OnFake())), "holds")


# Proves: a fake started again holds every audit line and its newest number, and a commit after it numbers on.
# Catches: a fake whose restart forgets its audit.
def test_the_fake_numbers_on_after_a_restart() raises:
    assert_equal(_said(numbering_continues(OnFake())), "holds")


# Proves: every one of the ten filters of the suite, with each since, limit and newest, pages as the lines held filtered by
# hand, and a host group's lines are the ones that name it.
# Catches: a fake that pages the newest lines as the oldest, or filters by a condition wrongly.
def test_the_fake_pages_the_audit_as_the_lines_filtered_by_hand() raises:
    assert_equal(_said(audit_pages(OnFake())), "holds")


# Proves: a spent id is refused until it is past, taken again once past, and refused again after a restart.
# Catches: a fake that forgets a spent id, or never lets one go.
def test_the_fake_refuses_a_spent_id_until_it_is_past() raises:
    assert_equal(_said(spent_until_past(OnFake())), "holds")


# Proves: the suite runs every clause on a subject of its own and reports none for the fake; a clause is named by its
# string, and a name that is no clause is reported as that.
# Catches: a suite that skips a clause, or one that runs an unknown name as passed.
def test_the_suite_passes_on_the_fake_and_names_its_clauses() raises:
    assert_equal(len(run_all(FakeFactory())), 0)
    var names = clause_names()
    assert_equal(len(names), 6)
    for name in names:
        assert_equal(_said(run_clause(FakeFactory(), name)), "holds")
    assert_equal(_said(run_clause(FakeFactory(), "no_such_clause")), "there is no clause no_such_clause")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
