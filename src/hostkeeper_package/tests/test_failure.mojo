# =============================================================================
# test_failure.mojo -- how a fetch is refused: an outcome, a class and a reason token; and the set of tokens, which is only
# ever added to.
# =============================================================================
#
# The port of `outcome_tokens_are_the_documented_set` and `a_refusal_reads_as_its_outcome_class_and_reason` of
# crates/hostkeeper-package/src/crate_tests.rs, with the same names. `REASONS` is the function `reasons()` here (Mojo has no
# constant list of text).
#
# File read, staged from //crates/hostkeeper-package:README.md under docs/README.md: the Rust crate's README, whose
# `Failures` table lists the tokens a record of an earlier release may name. The Mojo package reports the same set.
#
# New in the Mojo port: each token's text, which no release may change (B8: a record of an earlier release names it), the
# outcome and the class of each constructor, and the equality of a refusal.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, is_reason_token
from hostkeeper_package.failure import (
    ATTESTATION_UNAVAILABLE,
    FETCH_FAILED,
    INDEX_DIGEST_MISMATCH,
    INDEX_INVALID,
    NO_PACKAGE_FOR_PLATFORM,
    NO_SPACE,
    NO_STORE,
    NOT_ATTESTED,
    PACKAGE_DIGEST_MISMATCH,
    STORE_DIGEST_MISMATCH,
    PackageFailure,
    reasons,
)
from hostkeeper_package._sys import read_text


def _shipped() -> List[String]:
    """The reason tokens that have shipped. A token is never removed or renamed (formats change additively only), so this list
    only grows, and each entry must stay in `reasons()`."""
    var out = List[String]()
    out.append("index_invalid")
    out.append("index_digest_mismatch")
    out.append("no_package_for_platform")
    out.append("package_digest_mismatch")
    out.append("fetch_failed")
    out.append("attestation_unavailable")
    out.append("no_space")
    out.append("not_attested")
    return out^


def _sorted(items: List[String]) -> List[String]:
    var out = items.copy()
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j - 1] > out[j]:
            var held = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = held^
            j -= 1
    return out^


def _contains(items: List[String], item: String) -> Bool:
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False


def _documented_tokens(readme: String) -> List[String]:
    """The tokens of the `Failures` table of a README: the first cell of each row, in backticks, sorted."""
    var out = List[String]()
    var in_section = False
    for line in readme.split("\n"):
        var text = String(line)
        if text.startswith("## "):
            in_section = text.startswith("## Failures")
            continue
        if not in_section or not text.startswith("| `"):
            continue
        var rest = String(text[byte=3:])
        var end = rest.find("`").or_else(-1)
        if end < 0:
            continue
        out.append(String(rest[byte=0:end]))
    return _sorted(out)


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves the README's `Failures` table and `reasons()` hold the same set, no token is listed twice, every shipped token is
# in it, and each is a token the hook contract accepts; the table reader takes the first cell of each row of its section
# and no other row. Catches a reason token added without documenting it, documented without being reported, or a shipped
# token removed or renamed.
def test_outcome_tokens_are_the_documented_set() raises:
    var listed = reasons()
    var sorted_reasons = _sorted(listed)
    assert_equal(len(sorted_reasons), 10)
    for i in range(1, len(sorted_reasons)):
        assert_true(sorted_reasons[i - 1] != sorted_reasons[i], "a token is listed twice")
    _same(_documented_tokens(read_text("docs/README.md")), sorted_reasons)
    var shipped = _shipped()
    for i in range(len(shipped)):
        assert_true(_contains(listed, shipped[i]), "the shipped token " + shipped[i] + " is gone")
    for i in range(len(listed)):
        assert_true(is_reason_token(listed[i]), listed[i])

    var extra = String("# x\n\n## Failures\n\n| token |\n|---|\n| `index_invalid` |\n| `new_token` |\n\n## Next\n\n| `fetch` |\n")
    var expected = List[String]()
    expected.append("index_invalid")
    expected.append("new_token")
    _same(_documented_tokens(extra), expected)
    assert_equal(len(_documented_tokens("no such section")), 0)


# Proves the text of each token is the one every release has written to a record: the constants are those words.
# Catches a token renamed in the code and not in the README and the tests.
def test_each_token_is_its_documented_word() raises:
    assert_equal(INDEX_INVALID, "index_invalid")
    assert_equal(INDEX_DIGEST_MISMATCH, "index_digest_mismatch")
    assert_equal(NO_PACKAGE_FOR_PLATFORM, "no_package_for_platform")
    assert_equal(PACKAGE_DIGEST_MISMATCH, "package_digest_mismatch")
    assert_equal(FETCH_FAILED, "fetch_failed")
    assert_equal(ATTESTATION_UNAVAILABLE, "attestation_unavailable")
    assert_equal(NO_SPACE, "no_space")
    assert_equal(NOT_ATTESTED, "not_attested")
    assert_equal(NO_STORE, "no_store")
    assert_equal(STORE_DIGEST_MISMATCH, "store_digest_mismatch")
    var listed = reasons()
    assert_equal(len(listed), 10)
    assert_equal(listed[0], INDEX_INVALID)
    assert_equal(listed[9], STORE_DIGEST_MISMATCH)


# Proves a refusal reads as its outcome, class and reason. Catches a refusal whose text loses its outcome, class or reason.
def test_a_refusal_reads_as_its_outcome_class_and_reason() raises:
    assert_equal(String(PackageFailure.deferred(FETCH_FAILED)), "Deferred, class environment, reason fetch_failed")
    assert_equal(
        String(PackageFailure.release(PACKAGE_DIGEST_MISMATCH)),
        "Failure, class release, reason package_digest_mismatch",
    )
    assert_equal(String(PackageFailure.environment(NO_SPACE)), "Failure, class environment, reason no_space")


# Proves each constructor sets the outcome and the class it names and the reason it is given, and two refusals are equal
# only in all three. Catches a constructor that mixes up deferral and failure, or release and environment.
def test_each_constructor_sets_its_outcome_and_class() raises:
    var release = PackageFailure.release(PACKAGE_DIGEST_MISMATCH)
    assert_true(release.outcome == Outcome.FAILURE)
    assert_true(release.class_ == Class.RELEASE)
    assert_equal(release.reason, PACKAGE_DIGEST_MISMATCH)
    var environment = PackageFailure.environment(NO_STORE)
    assert_true(environment.outcome == Outcome.FAILURE)
    assert_true(environment.class_ == Class.ENVIRONMENT)
    var deferred = PackageFailure.deferred(NO_SPACE)
    assert_true(deferred.outcome == Outcome.DEFERRED)
    assert_true(deferred.class_ == Class.ENVIRONMENT)

    assert_true(deferred == PackageFailure.deferred(NO_SPACE))
    assert_true(deferred != PackageFailure.deferred(FETCH_FAILED))
    assert_true(deferred != PackageFailure.environment(NO_SPACE))
    assert_true(environment != PackageFailure.release(NO_STORE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
