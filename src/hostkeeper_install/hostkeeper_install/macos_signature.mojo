# =============================================================================
# macos_signature.mojo -- the signature check of `stage` (packages-repositories.md section 4.7, step 2): `pkgutil
# --check-signature` of the verified file must exit 0 and report a signature whose chain the Mac trusts, and the leaf's SHA-256
# fingerprint must be one of the host's signers.
#
# `pkgutil` prints the chain leaf first:
#
#     Package "tierstore-1.6.0.pkg":
#        Status: signed by a certificate trusted by macOS
#        Certificate Chain:
#         1. Tierstore Installer
#            Expires: ...
#            SHA256 Fingerprint:
#                3D 2A ... (16 bytes)
#                ... (16 bytes)
#            ------------------------------------------------------------------------
#         2. Tierstore Root
#            ...
#
# The leaf's fingerprint is the lines after the first `SHA256 Fingerprint:`, up to the line that is not hex, joined with all
# white space dropped, in lower case.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/signature.rs.
#
# Deviations from the Rust: an error is one struct with a kind and the Rust `Display` text; the exit code is an
# `Optional[Int]` and its `Debug` text (`Some(1)`, `None`) is written by hand.
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_install.macos_signers import Fingerprint, Signers

comptime _STATUS_LABEL = "Status:"
comptime _FINGERPRINT_LABEL = "SHA256 Fingerprint:"


def TRUSTED_STATUS() -> List[String]:
    """The status prefixes of a signature the Mac trusts: a Developer ID Installer identity, one whose root a trust setting (a
    device-management profile) admits, and Apple's own."""
    var out = List[String]()
    out.append("signed by a developer certificate issued by Apple")
    out.append("signed by a certificate trusted by")
    out.append("signed Apple Software")
    return out^


struct SignatureError(Copyable, Equatable, Movable, Writable):
    """What the check found wrong."""

    comptime EXIT: Int = 0
    comptime NO_STATUS: Int = 1
    comptime UNTRUSTED: Int = 2
    comptime NO_FINGERPRINT: Int = 3
    comptime NOT_A_SIGNER: Int = 4
    var kind: Int
    """Which refusal this is."""
    var code: Optional[Int]
    """`EXIT`: the exit code, none for a signal."""
    var text: String
    """`EXIT`: the last line of the output; `UNTRUSTED`: the status; `NOT_A_SIGNER`: the leaf's fingerprint."""

    def __init__(out self, kind: Int, code: Optional[Int], text: String):
        self.kind = kind
        self.code = code.copy()
        self.text = text.copy()

    @staticmethod
    def exit(code: Optional[Int], text: String) -> Self:
        return Self(Self.EXIT, code, text)

    @staticmethod
    def no_status() -> Self:
        return Self(Self.NO_STATUS, None, String())

    @staticmethod
    def untrusted(status: String) -> Self:
        return Self(Self.UNTRUSTED, None, status)

    @staticmethod
    def no_fingerprint() -> Self:
        return Self(Self.NO_FINGERPRINT, None, String())

    @staticmethod
    def not_a_signer(leaf: String) -> Self:
        return Self(Self.NOT_A_SIGNER, None, leaf)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.code) != Bool(other.code):
            return False
        if self.code and self.code.value() != other.code.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EXIT:
            var shown = String("None")
            if self.code:
                shown = "Some(" + String(self.code.value()) + ")"
            writer.write("pkgutil --check-signature exited ", shown, ": ", self.text)
        elif self.kind == Self.NO_STATUS:
            writer.write("pkgutil prints no status line")
        elif self.kind == Self.UNTRUSTED:
            writer.write("the signature is not one the Mac trusts: ", self.text)
        elif self.kind == Self.NO_FINGERPRINT:
            writer.write("pkgutil prints no SHA-256 fingerprint of the leaf certificate")
        else:
            writer.write("the leaf certificate ", self.text, " is none of the host's signers")


def check(code: Optional[Int], stdout: String, signers: Signers) raises SignatureError -> Fingerprint:
    """The check of `pkgutil --check-signature`'s exit code and output against `signers`; the leaf's fingerprint when it
    passes."""
    if not code or code.value() != 0:
        raise SignatureError.exit(code, _last_text(stdout))
    var said = status(stdout)
    if not said:
        raise SignatureError.no_status()
    var trusted = False
    for ok in TRUSTED_STATUS():
        if said.value().startswith(ok):
            trusted = True
    if not trusted:
        raise SignatureError.untrusted(said.value())
    var found = leaf_fingerprint(stdout)
    if not found:
        raise SignatureError.no_fingerprint()
    if signers.names(found.value()):
        return found.value().copy()
    raise SignatureError.not_a_signer(found.value().as_str())


def status(stdout: String) -> Optional[String]:
    """The text after `Status:` on its line."""
    for line in lines(stdout):
        var t = trim(line)
        if t.startswith(_STATUS_LABEL):
            var from_at = _STATUS_LABEL.byte_length()
            return Optional[String](trim(String(t[byte=from_at:])))
    return None


def _words(line: String) -> List[String]:
    """The words of `line`, split at white space."""
    var out = List[String]()
    var word = String()
    for b in line.as_bytes():
        if b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12:
            if word.byte_length() > 0:
                out.append(word^)
                word = String()
        else:
            word += chr(Int(b))
    if word.byte_length() > 0:
        out.append(word^)
    return out^


def _is_hex_pair(word: String) -> Bool:
    var bytes = word.as_bytes()
    if len(bytes) != 2:
        return False
    for b in bytes:
        var digit = (b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (
            b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
        ) or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
        if not digit:
            return False
    return True


def leaf_fingerprint(stdout: String) -> Optional[Fingerprint]:
    """The fingerprint of the chain's first certificate."""
    var all = lines(stdout)
    var at = 0
    while at < len(all) and trim(all[at]) != _FINGERPRINT_LABEL:
        at += 1
    if at >= len(all):
        return None
    var hex = String()
    for i in range(at + 1, len(all)):
        var line = trim(all[i])
        if line.byte_length() == 0:
            break
        var words = _words(line)
        var all_pairs = True
        for word in words:
            if not _is_hex_pair(word):
                all_pairs = False
        if not all_pairs:
            break
        for word in words:
            hex += word
    return Fingerprint.parse(hex)


def _last_text(stdout: String) -> String:
    var all = lines(stdout)
    var at = len(all)
    while at > 0:
        at -= 1
        var line = trim(all[at])
        if line.byte_length() > 0:
            return line^
    return String()
