# =============================================================================
# test_judge.mojo -- what `judge` lists about the attestations of one file.
# =============================================================================
#
# The port of the cases of crates/xtask/src/release/check/tests.rs that judge
# an answer of the verifier: a wrong signer workflow, a commit other than the
# pin, a ref other than the signer's, a subject that is not the file with
# every attestation counted, an empty list and a verifier's error. The Rust
# cases run the whole check over a directory of assets; `judge` is the part of
# it this package keeps, so each case here gives it the answer directly.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_update.contract import Commit, SIGNER_REF, SIGNER_WORKFLOW, Signer
from hostkeeper_coordinator_update.judge import judge
from hostkeeper_coordinator_update.ports import Attestation, PortError

comptime _LABEL = "hostkeeper-0.1.5-linux-x86_64.tar.gz (offline)"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _commit(last: String) -> Commit:
    return Commit(unchecked=_repeat("0", 39) + last)


def _digest() -> String:
    return _repeat("a", 64)


def _subjects(digest: String) -> List[String]:
    var out = List[String]()
    out.append(digest.copy())
    return out^


def _good() -> Attestation:
    return Attestation(String(SIGNER_WORKFLOW), String(SIGNER_REF), _commit("7").as_str(), _subjects(_digest()))


def _judged(verified: List[Attestation], failure: Optional[PortError]) -> List[String]:
    var problems = List[String]()
    judge(String(_LABEL), verified, failure, _digest(), Signer.hostkeeper(), _commit("7"), problems)
    return problems^


def _one(a: Attestation) -> List[Attestation]:
    var out = List[Attestation]()
    out.append(a.copy())
    return out^


def _join(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += String("|") + items[i]
    return out^


def _lines(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


# Proves: an attestation of the signer's workflow, ref and the pinned commit
# that names the file's SHA-256 raises no line.
# Catches: a check that lists a good attestation.
def test_a_good_attestation_lists_nothing() raises:
    assert_equal(len(_judged(_one(_good()), Optional[PortError]())), 0)


# Proves: an attestation of another signer workflow is listed with both
# workflows, and the other three checks still run (the line is the only one).
# Catches: a check that accepts an attestation of another signer workflow.
def test_an_attestation_of_another_signer_workflow_is_listed() raises:
    var a = _good()
    a.signer_workflow = String("other-owner/other-repo/.github/workflows/other.yml")
    var want = _lines(
        String(_LABEL)
        + ": signed by other-owner/other-repo/.github/workflows/other.yml, not"
        + " komira-ai/hostkeeper/.github/workflows/artifacts.yml"
    )
    assert_equal(_join(_judged(_one(a), Optional[PortError]())), _join(want))


# Proves: an attestation of a commit other than the pin is listed with both
# commits.
# Catches: a check that accepts an attestation of a commit other than the
# pinned one.
def test_an_attestation_of_a_commit_other_than_the_pin_is_listed() raises:
    var a = _good()
    a.source_commit = _commit("8").as_str()
    var want = _lines(
        String(_LABEL) + ": attests the commit " + _commit("8").as_str() + ", not the pin " + _commit("7").as_str()
    )
    assert_equal(_join(_judged(_one(a), Optional[PortError]())), _join(want))


# Proves: an attestation of a ref the signer does not allow is listed with the
# ref and the refs the signer allows.
# Catches: a check that does not compare the ref of the signing run.
def test_an_attestation_of_another_ref_is_listed() raises:
    var a = _good()
    a.source_ref = String("refs/heads/dev")
    var want = _lines(String(_LABEL) + ": attests the ref refs/heads/dev, not refs/heads/main")
    assert_equal(_join(_judged(_one(a), Optional[PortError]())), _join(want))


# Proves: an attestation whose subjects do not include the file's SHA-256 is
# listed with the digest, and every attestation of the answer is judged, not
# only the first.
# Catches: a check that looks only at the first attestation, or not at the
# subjects.
def test_a_subject_that_is_not_the_file_is_listed_and_every_attestation_counts() raises:
    var bad = _good()
    bad.subjects = _subjects(_repeat("c", 64))
    var both = List[Attestation]()
    both.append(_good())
    both.append(bad^)
    var want = _lines(String(_LABEL) + ": does not name the file's SHA-256 " + _digest())
    assert_equal(_join(_judged(both, Optional[PortError]())), _join(want))


# Proves: an attestation that is wrong in all four ways lists four lines, in
# the order workflow, ref, commit, subject.
# Catches: a check that stops at the first problem, or lists them in another
# order.
def test_every_problem_of_an_attestation_is_listed_in_order() raises:
    var a = Attestation(
        String("o/r/.github/workflows/w.yml"), String("refs/heads/dev"), _commit("8").as_str(), _subjects("x")
    )
    var got = _judged(_one(a), Optional[PortError]())
    assert_equal(len(got), 4)
    assert_equal(got[0], String(_LABEL) + ": signed by o/r/.github/workflows/w.yml, not " + SIGNER_WORKFLOW)
    assert_equal(got[1], String(_LABEL) + ": attests the ref refs/heads/dev, not refs/heads/main")
    assert_equal(
        got[2], String(_LABEL) + ": attests the commit " + _commit("8").as_str() + ", not the pin " + _commit("7").as_str()
    )
    assert_equal(got[3], String(_LABEL) + ": does not name the file's SHA-256 " + _digest())


# Proves: an empty list of attestations is listed as no attestation.
# Catches: a check that takes no attestation at all for a pass.
def test_an_empty_attestation_list_is_listed() raises:
    var want = _lines(String(_LABEL) + ": no attestation")
    assert_equal(_join(_judged(List[Attestation](), Optional[PortError]())), _join(want))


# Proves: a verifier's error is listed with its text, and the attestations
# that come with it are not looked at.
# Catches: a check that lets a verifier failure pass.
def test_a_verifier_error_is_listed() raises:
    var want = _lines(String(_LABEL) + ": verify: no attestation")
    var failure = Optional[PortError](PortError("verify", "no attestation"))
    assert_equal(_join(_judged(List[Attestation](), failure)), _join(want))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
