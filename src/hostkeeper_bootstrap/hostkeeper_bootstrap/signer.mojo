# =============================================================================
# signer.mojo -- the signer check of the pkg.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/signer.rs (docs/design/mac-bootstrap.md, section 4, decision Q8): the output of
# `pkgutil --check-signature` must say the pkg is signed by a Developer ID certificate that Apple issued, and the leaf certificate must be a
# Developer ID Installer identity of the Team ID the settings name.
#
# `pkgutil` prints the chain leaf first, its name ending in the Team ID in parentheses:
#
#     Package "hostkeeper-1.0.0-macos-arm64.pkg":
#        Status: signed by a developer certificate issued by Apple for distribution
#        Certificate Chain:
#         1. Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)
#            SHA256 Fingerprint:
#                3D 2A ... (16 bytes)
#
# Only the status "signed by a developer certificate issued by Apple" is accepted. The statuses the host's macos-pkg installer also accepts (a
# certificate "trusted by" a root a profile installed, Apple's own software) are not: a root of the farm's own could issue a certificate whose
# name carries any Team ID, and the Team ID is read from that name.
#
# The status and the fingerprint are read by `hostkeeper_install.macos_signature`, as the Rust reads them from `hostkeeper_install::macos_pkg`.
#
# Deviations from the Rust: `SignerError` is one struct with a `kind` where the Rust has eight variants.
#
# Not ported: nothing.
# =============================================================================

from hostkeeper_install.macos_signature import leaf_fingerprint, status
from hostkeeper_install.macos_signers import Fingerprint

comptime APPLE_STATUS = "signed by a developer certificate issued by Apple"
"""The status prefix of a signature by a Developer ID certificate that Apple issued."""
comptime INSTALLER_IDENTITY = "Developer ID Installer:"
"""The start of the leaf's name: the installer identity, not an application identity."""


struct SignerError(Copyable, Equatable, Movable, Writable):
    """What the check found wrong."""

    comptime EXIT: Int = 0
    comptime NO_STATUS: Int = 1
    comptime NOT_APPLE: Int = 2
    comptime NO_LEAF: Int = 3
    comptime NOT_INSTALLER: Int = 4
    comptime NO_TEAM_ID: Int = 5
    comptime WRONG_TEAM: Int = 6
    comptime NO_FINGERPRINT: Int = 7
    var kind: Int
    var code: Optional[Int]
    """The exit code `pkgutil` ended with (`EXIT`)."""
    var text: String
    """The status (`NOT_APPLE`), the leaf's name (`NOT_INSTALLER`, `NO_TEAM_ID`) or the Team ID found (`WRONG_TEAM`)."""
    var wanted: String

    def __init__(out self, kind: Int, text: String = String(), wanted: String = String()):
        self.kind = kind
        self.code = Optional[Int]()
        self.text = text.copy()
        self.wanted = wanted.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.code == other.code and self.text == other.text and self.wanted == other.wanted

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EXIT:
            writer.write("pkgutil --check-signature exited ", _debug(self.code))
        elif self.kind == Self.NO_STATUS:
            writer.write("pkgutil prints no status line")
        elif self.kind == Self.NOT_APPLE:
            writer.write("the signature is not a Developer ID signature that Apple issued: ", self.text)
        elif self.kind == Self.NO_LEAF:
            writer.write("pkgutil prints no certificate chain")
        elif self.kind == Self.NOT_INSTALLER:
            writer.write('the leaf certificate "', self.text, '" is not a Developer ID Installer identity')
        elif self.kind == Self.NO_TEAM_ID:
            writer.write('the leaf certificate "', self.text, '" names no Team ID')
        elif self.kind == Self.WRONG_TEAM:
            writer.write("the pkg is signed by Team ID ", self.text, ", not ", self.wanted)
        else:
            writer.write("pkgutil prints no SHA-256 fingerprint of the leaf certificate")


def _debug(code: Optional[Int]) -> String:
    """`{:?}` of an `Option<i32>`."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def _trim(text: String) -> String:
    return String(text.strip())


def _is_digits(text: String) -> Bool:
    for b in text.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return False
    return True


def _leaf_name(stdout: String) -> Optional[String]:
    """The name of the chain's first certificate."""
    var in_chain = False
    for raw in stdout.splitlines():
        var line = _trim(String(raw))
        if not in_chain:
            in_chain = line == "Certificate Chain:"
            continue
        if line.byte_length() == 0:
            continue
        var at = line.find(". ").or_else(-1)
        if at < 0:
            return Optional[String]()
        var number = String(line[byte=:at])
        if not _is_digits(number):
            return Optional[String]()
        return Optional[String](_trim(String(line[byte = at + 2 :])))
    return Optional[String]()


def _team_of(name: String) -> Optional[String]:
    """The Team ID at the end of a certificate name: the text of its last parentheses."""
    if not name.endswith(")"):
        return Optional[String]()
    var inner = String(name[byte = : name.byte_length() - 1])
    var at = inner.rfind("(").or_else(-1)
    if at < 0:
        return Optional[String]()
    return Optional[String](String(inner[byte = at + 1 :]))


def check(code: Optional[Int], stdout: String, team_id: String) raises SignerError -> Fingerprint:
    """Judges `pkgutil --check-signature`'s exit code and output against `team_id`; the leaf's fingerprint when the signer is the one pinned."""
    if not code or code.value() != 0:
        var error = SignerError(SignerError.EXIT)
        error.code = code
        raise error^
    var found_status = status(stdout)
    if not found_status:
        raise SignerError(SignerError.NO_STATUS)
    if not found_status.value().startswith(APPLE_STATUS):
        raise SignerError(SignerError.NOT_APPLE, found_status.value())
    var name = _leaf_name(stdout)
    if not name:
        raise SignerError(SignerError.NO_LEAF)
    if not name.value().startswith(INSTALLER_IDENTITY):
        raise SignerError(SignerError.NOT_INSTALLER, name.value())
    var team = _team_of(name.value())
    if not team:
        raise SignerError(SignerError.NO_TEAM_ID, name.value())
    if team.value() != team_id:
        raise SignerError(SignerError.WRONG_TEAM, team.value(), team_id)
    var leaf = leaf_fingerprint(stdout)
    if not leaf:
        raise SignerError(SignerError.NO_FINGERPRINT)
    return leaf.value().copy()
