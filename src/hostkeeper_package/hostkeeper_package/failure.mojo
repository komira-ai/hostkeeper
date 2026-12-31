# =============================================================================
# failure.mojo -- how a fetch is refused: an outcome, a class and a reason token.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/failure.rs. A token that no code of this package reports any more (the release
# index and the attestation proof are gone from the fetch) stays: tokens are only ever added, so a record of an earlier
# release still names one. `REASONS`, a constant list in Rust, is the function `reasons()` here.
# =============================================================================

from hostkeeper_hook import Class, Outcome

comptime INDEX_INVALID = "index_invalid"
"""Not reported any more. The release index is not the index of the version asked for: not JSON, another schema, service or
version, a field too many or too few, a file or digest that is not one, a platform listed twice or out of order, or no
package. Also an index over 64 KiB."""
comptime INDEX_DIGEST_MISMATCH = "index_digest_mismatch"
"""Not reported any more. The release index received does not hash to the SHA-256 the order names for it. Checked before the
index is parsed."""
comptime NO_PACKAGE_FOR_PLATFORM = "no_package_for_platform"
"""Not reported any more. The release index lists no package for this host's platform."""
comptime PACKAGE_DIGEST_MISMATCH = "package_digest_mismatch"
"""The package's size or SHA-256 is not what the entry says, or its size is over `max_package_bytes`."""
comptime FETCH_FAILED = "fetch_failed"
"""The archive could not be downloaded: no connection, a status other than 2xx, a body cut short, the deadline, or a staging
file that could not be written for a reason other than a full disk."""
comptime ATTESTATION_UNAVAILABLE = "attestation_unavailable"
"""Not reported any more. The attestation bundle could not be downloaded, or the verifier could not run or ran out of time."""
comptime NO_SPACE = "no_space"
"""The disk was full while a staging file was written."""
comptime NOT_ATTESTED = "not_attested"
"""Not reported any more. The bundle is not an attestation of this archive by the trusted signer, or the verifier refused
it."""
comptime NO_STORE = "no_store"
"""No store of the host can be asked for the bytes of an order's entry: no mirror is defined and none of the entry's locations
names a store the host defines."""
comptime STORE_DIGEST_MISMATCH = "store_digest_mismatch"
"""Only mirrors answered, and every one of them gave bytes other than the entry's."""


def reasons() -> List[String]:
    """Every reason token this package has reported. The package README lists the same set; a token is only ever added."""
    var out = List[String]()
    out.append(String(INDEX_INVALID))
    out.append(String(INDEX_DIGEST_MISMATCH))
    out.append(String(NO_PACKAGE_FOR_PLATFORM))
    out.append(String(PACKAGE_DIGEST_MISMATCH))
    out.append(String(FETCH_FAILED))
    out.append(String(ATTESTATION_UNAVAILABLE))
    out.append(String(NO_SPACE))
    out.append(String(NOT_ATTESTED))
    out.append(String(NO_STORE))
    out.append(String(STORE_DIGEST_MISMATCH))
    return out^


struct PackageFailure(Copyable, Equatable, Movable, Writable):
    """Why a package was not fetched.

    `Outcome.DEFERRED` with `Class.ENVIRONMENT` means nothing changed on the host and the order may be tried again;
    `Outcome.FAILURE` with `Class.RELEASE` means this package is bad."""

    var outcome: Outcome
    """How the fetch ended: a failure or a deferral."""
    var class_: Class
    """Whom the refusal is blamed on."""
    var reason: String
    """One of `reasons()`."""

    def __init__(out self, outcome: Outcome, class_: Class, reason: String):
        self.outcome = outcome
        self.class_ = class_
        self.reason = reason.copy()

    @staticmethod
    def release(reason: String) -> Self:
        """`Outcome.FAILURE`, `Class.RELEASE`: the package is bad."""
        return Self(Outcome.FAILURE, Class.RELEASE, reason)

    @staticmethod
    def environment(reason: String) -> Self:
        """`Outcome.FAILURE`, `Class.ENVIRONMENT`: this host cannot fetch the package."""
        return Self(Outcome.FAILURE, Class.ENVIRONMENT, reason)

    @staticmethod
    def deferred(reason: String) -> Self:
        """`Outcome.DEFERRED`, `Class.ENVIRONMENT`: try again later."""
        return Self(Outcome.DEFERRED, Class.ENVIRONMENT, reason)

    def __eq__(self, other: Self) -> Bool:
        return self.outcome == other.outcome and self.class_ == other.class_ and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Display` writes it: `Deferred, class environment, reason fetch_failed`."""
        var code = self.outcome.code()
        if code == 0:
            writer.write("Success")
        elif code == 1:
            writer.write("Failure")
        elif code == 75:
            writer.write("Deferred")
        else:
            writer.write("Halt")
        writer.write(", class ", self.class_, ", reason ", self.reason)
