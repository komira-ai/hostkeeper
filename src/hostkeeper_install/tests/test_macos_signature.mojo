# =============================================================================
# test_macos_signature.mojo -- the reading of `pkgutil --check-signature`.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/signature_tests.rs (all its tests, under the same names). An error is
# one struct with a kind and the Rust `Display` text, whose every text is asserted whole.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.macos_signature import SignatureError, check, leaf_fingerprint, status
from hostkeeper_install.fakes_mac import fingerprint
from hostkeeper_install.macos_signers import Fingerprint, Signers

comptime LEAF = "3D 2A 00 11 22 33 44 55 66 77 88 99 AA BB CC DD\nEE FF 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E"
comptime INTERMEDIATE = "A1 A2 A3 A4 A5 A6 A7 A8 A9 B1 B2 B3 B4 B5 B6 B7\nC1 C2 C3 C4 C5 C6 C7 C8 C9 D1 D2 D3 D4 D5 D6 D7"
comptime ROOT = "F1 F2 F3 F4 F5 F6 F7 F8 F9 E1 E2 E3 E4 E5 E6 E7\nD8 D9 D0 C0 B0 A0 90 80 70 60 50 40 30 20 10 00"
comptime TRUSTED = "signed by a certificate trusted by macOS"


def _block(pairs: String) -> String:
    var out = String("       SHA256 Fingerprint:\n")
    for line in pairs.split("\n"):
        out += "           " + String(line) + "\n"
    return out^


def _output(status: String) -> String:
    return (
        "Package \"x-1.0.pkg\":\n   Status: "
        + status
        + "\n   Certificate Chain:\n    1. Leaf\n       Expires: 2030-01-01\n"
        + _block(LEAF)
        + "       ----------\n    2. Intermediate\n"
        + _block(INTERMEDIATE)
        + "       ----------\n    3. Root\n"
        + _block(ROOT)
    )


def _compact(pairs: String) -> String:
    var out = String()
    for b in pairs.as_bytes():
        if b != UInt8(ord(" ")) and b != UInt8(ord("\n")):
            if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
                out += chr(Int(b) + 32)
            else:
                out += chr(Int(b))
    return out^


def _signers_of(pairs: String) raises -> Signers:
    var list = List[Fingerprint]()
    list.append(fingerprint(_compact(pairs)))
    return Signers.new(list^)


def _refused(code: Optional[Int], text: String, signers: Signers) raises -> SignatureError:
    try:
        _ = check(code, text, signers)
    except e:
        return e.copy()
    raise Error("taken: the check passed")


# Proves the leaf's fingerprint over two lines matches its signer and is the one answered. Catches a fingerprint cut at the
# line.
def test_the_leafs_fingerprint_over_two_lines_matches_its_signer() raises:
    var leaf = check(Optional[Int](0), _output(TRUSTED), _signers_of(LEAF))
    assert_equal(leaf.as_str(), _compact(LEAF))


# Proves an intermediate's or the root's fingerprint as the only signer is not a signer. Catches the intermediate's or the
# root's fingerprint taken for the leaf's.
def test_an_intermediates_fingerprint_as_the_only_signer_is_not_a_signer() raises:
    var want = SignatureError.not_a_signer(_compact(LEAF))
    assert_true(_refused(Optional[Int](0), _output(TRUSTED), _signers_of(INTERMEDIATE)) == want)
    assert_true(_refused(Optional[Int](0), _output(TRUSTED), _signers_of(ROOT)) == want)


# Proves the leaf fingerprint is the first certificate's only. Catches a fingerprint joined over certificates.
def test_leaf_fingerprint_is_the_first_certificates_only() raises:
    assert_equal(leaf_fingerprint(_output(TRUSTED)).value().as_str(), _compact(LEAF))


# Proves an unsigned package is an exit error quoting the last line. Catches an exit error with no word of the tool.
def test_an_unsigned_package_is_an_exit_error_quoting_the_last_line() raises:
    var out = "Package \"x.pkg\":\n   Status: no signature\n"
    assert_true(
        _refused(Optional[Int](1), out, _signers_of(LEAF)) == SignatureError.exit(Optional[Int](1), "Status: no signature")
    )


# Proves a tool killed by a signal is an exit error with no text. Catches a signal read as a success.
def test_a_tool_killed_by_a_signal_is_an_exit_error_with_no_text() raises:
    var refusal = _refused(Optional[Int](), "", _signers_of(LEAF))
    assert_true(refusal == SignatureError.exit(Optional[Int](), ""))
    assert_equal(String(refusal), "pkgutil --check-signature exited None: ")


# Proves an untrusted chain that exits zero is refused. Catches a package signed by an untrusted chain accepted because the
# tool exited 0.
def test_an_untrusted_chain_that_exits_zero_is_refused() raises:
    var out = _output("signed by untrusted certificate")
    var refusal = _refused(Optional[Int](0), out, _signers_of(LEAF))
    assert_true(refusal == SignatureError.untrusted("signed by untrusted certificate"))
    assert_equal(
        String(refusal), "the signature is not one the Mac trusts: signed by untrusted certificate"
    )


# Proves an output with no status line is refused. Catches an output with no verdict read as a pass.
def test_an_output_with_no_status_line_is_refused() raises:
    assert_true(_refused(Optional[Int](0), "Package \"x.pkg\":\n", _signers_of(LEAF)) == SignatureError.no_status())


# Proves a trusted status without a fingerprint is refused. Catches a package accepted with no leaf to compare.
def test_a_trusted_status_without_a_fingerprint_is_refused() raises:
    var out = "   Status: " + TRUSTED + "\n   Certificate Chain:\n"
    var refusal = _refused(Optional[Int](0), out, _signers_of(LEAF))
    assert_true(refusal == SignatureError.no_fingerprint())
    assert_equal(String(refusal), "pkgutil prints no SHA-256 fingerprint of the leaf certificate")


# Proves a fingerprint that is not 32 bytes is no fingerprint. Catches a short fingerprint accepted.
def test_a_fingerprint_that_is_not_32_bytes_is_no_fingerprint() raises:
    var out = "   Status: " + TRUSTED + "\n SHA256 Fingerprint:\n   3D 2A\n"
    assert_true(_refused(Optional[Int](0), out, _signers_of(LEAF)) == SignatureError.no_fingerprint())
    var ends = "   Status: " + TRUSTED + "\n SHA256 Fingerprint:\n"
    assert_false(Bool(leaf_fingerprint(ends)))


# Proves the fingerprint stops at the first line that is not hex pairs. Catches pairs after a rule line joined on.
def test_the_fingerprint_stops_at_the_first_line_that_is_not_hex_pairs() raises:
    var pairs = String()
    var compact = _compact(LEAF)
    var bytes = compact.as_bytes()
    for i in range(0, len(bytes), 2):
        if i > 0:
            pairs += " "
        pairs += chr(Int(bytes[i])) + chr(Int(bytes[i + 1]))
    var out = "   Status: " + TRUSTED + "\n SHA256 Fingerprint:\n   " + pairs + "\n   -----\n   AA BB\n"
    assert_equal(leaf_fingerprint(out).value().as_str(), compact)


# Proves each trusted status prefix is accepted. Catches a trusted status refused.
def test_each_trusted_status_prefix_is_accepted() raises:
    var statuses: List[String] = [
        "signed by a developer certificate issued by Apple for distribution",
        "signed by a certificate trusted by macOS",
        "signed by a certificate trusted by the user",
        "signed Apple Software",
    ]
    for s in statuses:
        _ = check(Optional[Int](0), _output(s), _signers_of(LEAF))


# Proves the status is the text after the first status label, trimmed. Catches a later label taking over or an absent one
# found.
def test_status_is_the_text_after_the_first_status_label() raises:
    assert_equal(status("a\n   Status:   hello \nStatus: later").value(), "hello")
    assert_false(Bool(status("nothing here")))


# Proves the fingerprint stops at a blank line. Catches pairs after a blank line joined onto the leaf's fingerprint.
def test_the_fingerprint_stops_at_a_blank_line() raises:
    var out = "   Status: " + TRUSTED + "\n SHA256 Fingerprint:\n" + LEAF + "\n\n   AA BB\n"
    assert_equal(leaf_fingerprint(out).value().as_str(), _compact(LEAF))


# Proves the text of the exit and signer errors. Catches a changed report text.
def test_the_exit_and_signer_errors_read_as_sentences() raises:
    assert_equal(String(SignatureError.exit(Optional[Int](1), "no")), "pkgutil --check-signature exited Some(1): no")
    assert_equal(String(SignatureError.no_status()), "pkgutil prints no status line")
    assert_equal(String(SignatureError.not_a_signer("ab")), "the leaf certificate ab is none of the host's signers")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
