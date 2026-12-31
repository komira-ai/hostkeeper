# =============================================================================
# xcode_signature.mojo -- Apple's signature on an Xcode archive, as `pkgutil --check-signature <archive>` reports it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/signature.rs. The status must be `signed Apple Software` (signed by
# Apple itself, not by a developer whose certificate Apple issued), and the certificate chain the report prints, leaf first, must end at
# Apple Root CA, matched by name and by its SHA-256 fingerprint. This is the same rule as the `hk xcode-push` check, kept here because
# the daemon does not depend on `hk`: an archive uploaded from a Linux box, where `pkgutil` does not exist, was not checked there, so
# the Mac that installs it checks it. The functions are pure: the stage runs `pkgutil` and gives its report.
#
# The report reads, in part:
#
#    Status: signed Apple Software
#    Certificate Chain:
#     1. Software Signing
#        ...
#     3. Apple Root CA
#        Expires: ...
#        SHA256 Fingerprint:
#            B0 B1 73 0E CB C7 FF 45 05 14 2C 49 F1 29 5E 6E DA 6B CA ED 7E 2C 68 C5
#            BE 91 B5 A1 10 01 F0 24
#
# Deviations from the Rust:
#   * `Report.status` is an `Optional[String]`, as the Rust's `Option<String>`; the lines are those of `hostkeeper_install._text.lines`
#     (split at line feeds, a carriage return before one dropped), each trimmed;
#   * the fingerprint's hex digits are upper-cased by byte, as `to_ascii_uppercase`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import lines, trim

comptime SIGNED_BY_APPLE = "signed Apple Software"
"""The status pkgutil gives an archive Apple itself signed."""
comptime APPLE_ROOT_CA = "Apple Root CA"
"""The name of Apple's root certificate authority, where Apple's own chain ends."""
comptime APPLE_ROOT_CA_SHA256 = "B0B1730ECBC7FF4505142C49F1295E6EDA6BCAED7E2C68C5BE91B5A11001F024"
"""The SHA-256 fingerprint of Apple Root CA, in upper-case hex: Apple publishes it with the certificate."""


struct Link(Copyable, Equatable, Movable, Writable):
    """One certificate of the chain: its name and its SHA-256 fingerprint, upper-case hex with no spaces (empty when the report gives
    none)."""

    var name: String
    var sha256: String

    def __init__(out self, name: String, sha256: String):
        self.name = name.copy()
        self.sha256 = sha256.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.sha256 == other.sha256

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write('Link { name: "', self.name, '", sha256: "', self.sha256, '" }')


struct Report(Copyable, Equatable, Movable, Writable):
    """What the report says: the status, and the chain, leaf first."""

    var status: Optional[String]
    var chain: List[Link]

    def __init__(out self):
        self.status = None
        self.chain = List[Link]()

    def __eq__(self, other: Self) -> Bool:
        return self.status == other.status and self.chain == other.chain

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Report { status: ")
        if self.status:
            writer.write('Some("', self.status.value(), '")')
        else:
            writer.write("None")
        writer.write(", chain: [")
        for i in range(len(self.chain)):
            if i > 0:
                writer.write(", ")
            writer.write(self.chain[i])
        writer.write("] }")


def _entry(line: String) -> Optional[String]:
    """The name of the chain's entry that `line` starts, `<n>. <name>`."""
    var at = line.find(". ").or_else(-1)
    if at <= 0:
        return None
    for b in String(line[byte=:at]).as_bytes():
        if b < 48 or b > 57:
            return None
    return Optional[String](trim(String(line[byte = at + 2 :])))


def _is_hex_row(line: String) -> Bool:
    """Whether `line` is a row of a fingerprint: hex digits and spaces."""
    if line.byte_length() == 0:
        return False
    for b in line.as_bytes():
        var digit = b >= 48 and b <= 57
        var lower = b >= 97 and b <= 102
        var upper = b >= 65 and b <= 70
        if not (digit or lower or upper or b == 32):
            return False
    return True


def _upper_hex(row: String) -> String:
    var out = String()
    for b in row.as_bytes():
        if b == 32:
            continue
        if b >= 97 and b <= 102:
            out += chr(Int(b) - 32)
        else:
            out += chr(Int(b))
    return out^


def parse(text: String) -> Report:
    """The status and the chain of a report of `pkgutil --check-signature`."""
    var report = Report()
    var in_fingerprint = False
    var all = lines(text)
    for i in range(len(all)):
        var line = trim(all[i])
        if in_fingerprint and _is_hex_row(line):
            if len(report.chain) > 0:
                report.chain[len(report.chain) - 1].sha256 += _upper_hex(line)
            continue
        in_fingerprint = line == "SHA256 Fingerprint:"
        if line.startswith("Status:"):
            report.status = Optional[String](trim(String(line[byte=7:])))
        else:
            var name = _entry(line)
            if name:
                report.chain.append(Link(name.value(), String()))
    return report^


def verdict(report: Report) raises String:
    """Whether `report` is Apple's own signature, ending at Apple Root CA; why not, when it is not."""
    if not report.status:
        raise String("it gives no status")
    if report.status.value() != SIGNED_BY_APPLE:
        raise String('its status is "') + report.status.value() + '", not "' + String(SIGNED_BY_APPLE) + '"'
    if len(report.chain) == 0:
        raise String("it gives no certificate chain")
    var root = report.chain[len(report.chain) - 1].copy()
    if root.name != APPLE_ROOT_CA or root.sha256 != APPLE_ROOT_CA_SHA256:
        raise (
            String('its chain ends at "')
            + root.name
            + '" with the SHA-256 fingerprint "'
            + root.sha256
            + '", not at '
            + String(APPLE_ROOT_CA)
            + " ("
            + String(APPLE_ROOT_CA_SHA256)
            + ")"
        )
