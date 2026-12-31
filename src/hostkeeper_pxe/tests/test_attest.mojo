# =============================================================================
# test_attest.mojo -- the check that an asset is attested by the trusted signer: the bundle read, the digest listed, the
# verifier asked, the deadline kept.
#
# crates/hostkeeper-pxe/src/attest.rs has no tests of its own (fetch_tests.rs reaches it through the fetch); these are the
# tests of the Mojo port, each over a bundle and a fake `gh` of `testing_bundle`, with the exact refusal texts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.attest import AttestError, Checker, attest
from hostkeeper_pxe.testing import bytes_of, scratch, sha256_hex
from hostkeeper_pxe.testing_bundle import COMMIT, MAIN, WORKFLOW, FakeGh, GhMode, Signer, Verifier, bundle, signers, verifier

comptime ASSET = "the asset's bytes"


struct _Case(Movable):
    var dir: String
    var archive: String
    var bundle_path: String
    var gh: FakeGh
    var clock: FakeClock

    def __init__(out self, name: String, mode: Int) raises:
        self.dir = scratch(name)
        self.archive = join(self.dir, "asset")
        self.bundle_path = join(self.dir, "asset.sigstore.json")
        write_bytes(self.archive, bytes_of(ASSET))
        self.clock = FakeClock()
        self.gh = FakeGh(GhMode(mode), self.clock)

    def checker(self, timeout_secs: UInt64) -> Checker[Verifier, FakeClock]:
        return Checker(verifier(self.gh.copy(), self.dir), self.clock.copy(), signers(), timeout_secs)


def _digest() -> String:
    return sha256_hex(bytes_of(ASSET))


def _refusal(scenario: _Case, bundle_bytes: List[UInt8], sha256: String, timeout_secs: UInt64) raises -> AttestError:
    write_bytes(scenario.bundle_path, bundle_bytes)
    try:
        _ = attest(scenario.checker(timeout_secs), scenario.archive, sha256, scenario.bundle_path, bundle_bytes)
    except e:
        return e^
    raise Error("attested")


def test_an_asset_listed_in_a_bundle_of_the_trusted_signer_is_attested() raises:
    """Proves an asset whose digest its bundle lists, made by the trusted signer, is attested with the bundle's commit and ref,
    after one run of `gh`. Catches an attestation that drops the commit or the ref the seal records."""
    var scenario = _Case("attested", GhMode.CHECKS)
    var bytes = bundle(Signer.trusted(), _digest())
    write_bytes(scenario.bundle_path, bytes)
    var attested = attest(scenario.checker(60), scenario.archive, _digest(), scenario.bundle_path, bytes)
    assert_equal(attested.commit.as_str(), COMMIT)
    assert_equal(attested.source_ref.as_str(), MAIN)
    assert_equal(scenario.gh.count(), 1)


def test_a_bundle_that_is_unreadable_or_lists_another_digest_is_refused_before_gh_runs() raises:
    """Proves a bundle that is not a bundle, one that lists other bytes and a digest that is not a SHA-256 are refused with the
    text of each, and `gh` is not run. Catches an unreadable bundle taken as an attestation."""
    var scenario = _Case("unreadable", GhMode.CHECKS)
    var unreadable = _refusal(scenario, bytes_of("{}"), _digest(), 60)
    assert_equal(unreadable.kind, AttestError.BUNDLE)
    assert_equal(String(unreadable), "not attested: its bundle is unreadable: the bundle has no DSSE payload")
    var other = sha256_hex(bytes_of("other bytes"))
    var listed = _refusal(scenario, bundle(Signer.trusted(), other), _digest(), 60)
    assert_equal(listed.kind, AttestError.NOT_LISTED)
    assert_equal(String(listed), "not attested: its bundle does not list its SHA-256 " + _digest())
    var malformed = _refusal(scenario, bundle(Signer.trusted(), _digest()), "not a digest", 60)
    assert_equal(malformed.kind, AttestError.NOT_LISTED)
    assert_equal(String(malformed), "not attested: its bundle does not list its SHA-256 not a digest")
    assert_equal(scenario.gh.count(), 0)
    assert_true(listed == listed.copy())
    assert_true(listed != unreadable)


def test_a_signer_gh_refuses_is_refused_with_its_line() raises:
    """Proves an asset attested by another organisation or by another workflow is refused with the line `gh` gave. Catches a
    verdict of `gh` reported as a pass or as a bare failure."""
    var scenario = _Case("signers", GhMode.CHECKS)
    var org = _refusal(scenario, bundle(Signer("other-org", WORKFLOW, MAIN), _digest()), _digest(), 60)
    assert_equal(org.kind, AttestError.VERIFY)
    assert_equal(String(org), "not attested by the trusted signer: gh: verification failed: --owner")
    var workflow = _refusal(
        scenario, bundle(Signer("example-org", ".github/workflows/other.yml", MAIN), _digest()), _digest(), 60
    )
    assert_equal(String(workflow), "not attested by the trusted signer: gh: verification failed: --cert-identity-regex")
    assert_equal(scenario.gh.count(), 2)


def test_a_verifier_that_is_down_or_slow_is_never_a_pass() raises:
    """Proves a `gh` that cannot be started is unavailable, one that answers after the deadline has timed out, and a deadline
    already passed is timed out before `gh` is run. Catches a verifier that is down taken as a yes."""
    var missing = _Case("missing", GhMode.MISSING)
    var down = _refusal(missing, bundle(Signer.trusted(), _digest()), _digest(), 60)
    assert_equal(String(down), "the verifier is unavailable")
    var slow = _Case("slow", GhMode.SLOW)
    var late = _refusal(slow, bundle(Signer.trusted(), _digest()), _digest(), 60)
    assert_equal(String(late), "the verifier ran out of time")
    assert_equal(slow.gh.count(), 1)
    var none = _Case("no-time", GhMode.CHECKS)
    var spent = _refusal(none, bundle(Signer.trusted(), _digest()), _digest(), 0)
    assert_equal(String(spent), "the verifier ran out of time")
    assert_equal(none.gh.count(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
