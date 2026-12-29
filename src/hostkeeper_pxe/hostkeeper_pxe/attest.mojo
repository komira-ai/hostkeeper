# =============================================================================
# attest.mojo -- one asset's attestation, checked as the daemon checks a package's (docs/design/hostkeeper-design.md,
# section 5.5, step 2). The port of crates/hostkeeper-pxe/src/attest.rs: its bundle is read for the commit and the ref it
# names (`hostkeeper_package.bundle.read`), must list the asset's SHA-256, and is then handed with the asset to the
# `Verifier`, which confirms against the signed certificate that the trusted signer made it. The whole check is bounded
# by `attestation_timeout_secs` on the injected clock, checked before the verifier is asked and again when it answers, so
# a verdict that came too late is never taken.
#
# A trait object (`&dyn Verifier`, `&dyn Clock`) is a type parameter of `Checker`, as in hostkeeper_package.
# =============================================================================

from hostkeeper_config.daemon import Sha256Hex, TrustedSigners
from hostkeeper_package.bundle import BundleInvalid, Facts, read as read_bundle
from hostkeeper_package.ports import Attest, Attested, Verifier, VerifyError, after, remaining_secs
from hostkeeper_steps.clock import Stamp, StepClock


struct Checker[V: Verifier, C: StepClock](Copyable, Movable):
    """What the check needs: the verifier, the clock, the trusted signer and the time it may take."""

    var verifier: Self.V
    var clock: Self.C
    var signers: TrustedSigners
    var timeout_secs: UInt64

    def __init__(out self, var verifier: Self.V, var clock: Self.C, var signers: TrustedSigners, timeout_secs: UInt64):
        self.verifier = verifier^
        self.clock = clock^
        self.signers = signers^
        self.timeout_secs = timeout_secs


struct AttestError(Copyable, Equatable, Movable, Writable):
    """Why an asset is not taken as attested."""

    comptime BUNDLE: Int = 0
    """The bundle is not a bundle, or names no single commit or no ref."""
    comptime NOT_LISTED: Int = 1
    """The bundle attests other bytes: it does not list the asset's SHA-256."""
    comptime VERIFY: Int = 2
    """The verifier's answer: rejected (another organisation, workflow or ref, a self-hosted runner), unavailable, or out of
    time."""
    var kind: Int
    var bundle: BundleInvalid
    var sha256: String
    var verify: VerifyError

    def __init__(out self, kind: Int, var bundle: BundleInvalid, sha256: String, var verify: VerifyError):
        self.kind = kind
        self.bundle = bundle^
        self.sha256 = sha256.copy()
        self.verify = verify^

    @staticmethod
    def from_bundle(var bundle: BundleInvalid) -> Self:
        return Self(Self.BUNDLE, bundle^, String(), VerifyError.unavailable())

    @staticmethod
    def not_listed(sha256: String) -> Self:
        return Self(Self.NOT_LISTED, BundleInvalid(String()), sha256, VerifyError.unavailable())

    @staticmethod
    def from_verify(var verify: VerifyError) -> Self:
        return Self(Self.VERIFY, BundleInvalid(String()), String(), verify^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.bundle == other.bundle
            and self.sha256 == other.sha256
            and self.verify == other.verify
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.BUNDLE:
            writer.write("not attested: its bundle is unreadable: ", self.bundle)
        elif self.kind == Self.NOT_LISTED:
            writer.write("not attested: its bundle does not list its SHA-256 ", self.sha256)
        else:
            writer.write(self.verify)


def _in_time[C: StepClock](deadline: Stamp, clock: C) raises AttestError:
    """`VerifyError.timed_out` once the deadline has passed."""
    if remaining_secs(deadline, clock) == 0:
        raise AttestError.from_verify(VerifyError.timed_out())


def attest[
    V: Verifier, C: StepClock
](
    checker: Checker[V, C],
    asset: String,
    sha256: String,
    bundle_file: String,
    bundle_bytes: List[UInt8],
) raises AttestError -> Attested:
    """Checks that `asset`, whose SHA-256 is `sha256`, is attested by `bundle_file` (its bytes `bundle_bytes`) for the trusted
    signer."""
    var start = Stamp.now(checker.clock)
    var deadline = after(start, checker.timeout_secs)
    var facts: Facts
    try:
        facts = read_bundle(bundle_bytes)
    except e:
        raise AttestError.from_bundle(e.copy())
    var digest = Sha256Hex.parse(sha256)
    if not digest or not facts.lists(digest.value().as_str()):
        raise AttestError.not_listed(sha256)
    _in_time(deadline, checker.clock)
    var request = Attest(
        asset,
        bundle_file,
        digest.take(),
        facts.commit.copy(),
        facts.source_ref.copy(),
        checker.signers.copy(),
        deadline.copy(),
    )
    var attested: Attested
    try:
        attested = checker.verifier.verify(request)
    except e:
        raise AttestError.from_verify(e.copy())
    _in_time(deadline, checker.clock)
    return attested^
