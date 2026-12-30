# =============================================================================
# test_signer.mojo -- the signer pin: Team ID, Apple's own issuance, and the Developer ID Installer identity.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/signer.rs (all six tests, under the same names), with the text of each
# error the Rust `Display` writes, and the reading of `pkgutil`'s status and fingerprint that the macos-pkg installer of
# hostkeeper_install shares.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_bootstrap.signer import SignerError, check
from hostkeeper_install.macos_signature import leaf_fingerprint, status
from hostkeeper_bootstrap.testing import TEAM, good_pkgutil, leaf_hex, pkgutil_output, repeat

comptime APPLE = "signed by a developer certificate issued by Apple for distribution"


def _kind(code: Optional[Int], stdout: String) -> Int:
    try:
        _ = check(code, stdout, TEAM)
    except e:
        return e.kind
    return -1


def _text(code: Optional[Int], stdout: String) -> String:
    try:
        _ = check(code, stdout, TEAM)
    except e:
        return String(e)
    return String()


# Proves a pkg signed by the pinned Team ID's installer identity passes, and the leaf's fingerprint is what the signers file will hold.
# Catches a fingerprint read from the wrong line, or a pinned team refused.
def test_the_pinned_team_passes_and_yields_the_leaf_fingerprint() raises:
    var leaf = check(Optional[Int](0), good_pkgutil(), TEAM)
    assert_equal(leaf.as_str(), leaf_hex())


# Proves a pkg signed by another Team ID is refused, naming both. Catches a pin that takes any Team ID.
def test_another_team_id_is_refused() raises:
    var out = pkgutil_output(APPLE, "Developer ID Installer: Other Co (ABCDE12345)")
    assert_equal(_kind(Optional[Int](0), out), SignerError.WRONG_TEAM)
    assert_equal(_text(Optional[Int](0), out), "the pkg is signed by Team ID ABCDE12345, not U7RTX4XD3X")


# Proves the statuses the macos-pkg installer also takes (a certificate trusted through a profile, Apple's own) are not enough, and that a
# status that merely starts like Apple's is judged whole. Catches a farm root issuing a leaf that carries any Team ID in its name.
def test_a_signature_that_apple_did_not_issue_is_refused() raises:
    var statuses = List[String]()
    statuses.append("signed by a certificate trusted by macOS")
    statuses.append("signed Apple Software")
    statuses.append("untrusted")
    for status in statuses:
        var out = pkgutil_output(status, "Developer ID Installer: Komira AI, Inc. (" + TEAM + ")")
        assert_equal(_kind(Optional[Int](0), out), SignerError.NOT_APPLE)
        assert_equal(
            _text(Optional[Int](0), out),
            "the signature is not a Developer ID signature that Apple issued: " + status,
        )


# Proves an application identity of the right team is not an installer identity. Catches a pkg signed with a Developer ID Application
# certificate being installed.
def test_an_application_identity_is_refused() raises:
    var out = pkgutil_output(APPLE, "Developer ID Application: Komira AI, Inc. (" + TEAM + ")")
    assert_equal(_kind(Optional[Int](0), out), SignerError.NOT_INSTALLER)
    assert_equal(
        _text(Optional[Int](0), out),
        'the leaf certificate "Developer ID Application: Komira AI, Inc. (U7RTX4XD3X)" is not a Developer ID Installer identity',
    )


# Proves a leaf name that ends in no parentheses names no Team ID. Catches a Team ID read from the middle of a name.
def test_a_leaf_with_no_team_id_is_refused() raises:
    var closed = pkgutil_output(APPLE, "Developer ID Installer: Komira AI)")
    assert_equal(_kind(Optional[Int](0), closed), SignerError.NO_TEAM_ID)
    var out = pkgutil_output(APPLE, "Developer ID Installer: Komira AI, Inc.")
    assert_equal(_kind(Optional[Int](0), out), SignerError.NO_TEAM_ID)
    assert_equal(
        _text(Optional[Int](0), out),
        'the leaf certificate "Developer ID Installer: Komira AI, Inc." names no Team ID',
    )


# Proves a failed pkgutil, a missing status, a missing chain and a missing fingerprint are each refused with their own reason. Catches
# an output that is not read being taken as a pass.
def test_unreadable_pkgutil_output_is_refused() raises:
    assert_equal(_text(Optional[Int](1), good_pkgutil()), "pkgutil --check-signature exited Some(1)")
    assert_equal(_text(Optional[Int](), good_pkgutil()), "pkgutil --check-signature exited None")
    assert_equal(_kind(Optional[Int](0), 'Package "x":\n'), SignerError.NO_STATUS)
    assert_equal(_text(Optional[Int](0), 'Package "x":\n'), "pkgutil prints no status line")
    var no_chain = "   Status: " + APPLE + "\n"
    assert_equal(_kind(Optional[Int](0), no_chain), SignerError.NO_LEAF)
    assert_equal(_text(Optional[Int](0), no_chain), "pkgutil prints no certificate chain")
    var empty_chain = "   Status: " + APPLE + "\n   Certificate Chain:\n"
    assert_equal(_kind(Optional[Int](0), empty_chain), SignerError.NO_LEAF)
    var spaced = "   Status: " + APPLE + "\n   Certificate Chain:\n\n    1. Developer ID Installer: Komira AI, Inc. (" + TEAM + ")\n"
    assert_equal(_kind(Optional[Int](0), spaced), SignerError.NO_FINGERPRINT)
    var unnumbered = "   Status: " + APPLE + "\n   Certificate Chain:\n    leaf\n"
    assert_equal(_kind(Optional[Int](0), unnumbered), SignerError.NO_LEAF)
    var lettered = "   Status: " + APPLE + "\n   Certificate Chain:\n    a. Developer ID Installer: Komira AI, Inc. (" + TEAM + ")\n"
    assert_equal(_kind(Optional[Int](0), lettered), SignerError.NO_LEAF)
    var no_print = (
        "   Status: " + APPLE + "\n   Certificate Chain:\n    1. Developer ID Installer: Komira AI, Inc. (" + TEAM + ")\n"
    )
    assert_equal(_kind(Optional[Int](0), no_print), SignerError.NO_FINGERPRINT)
    assert_equal(_text(Optional[Int](0), no_print), "pkgutil prints no SHA-256 fingerprint of the leaf certificate")


# Proves the status is the text after the first `Status:` line, trimmed, and the fingerprint is the hex pairs after the first
# `SHA256 Fingerprint:` line up to the first line that is not hex pairs, in lower case. Catches a fingerprint that runs on into the
# next certificate, one of the wrong length, or a status read from a longer line.
def test_the_status_and_the_fingerprint_are_read_as_pkgutil_prints_them() raises:
    assert_equal(status(good_pkgutil()).value(), APPLE)
    assert_true(not Bool(status("no such line\n")))
    var short = "SHA256 Fingerprint:\n    3D 2A\n    ------\n"
    assert_true(not Bool(leaf_fingerprint(short)))
    var odd = "SHA256 Fingerprint:\n    3D 2A " + repeat("00 ", 29) + "aa b\n"
    assert_true(not Bool(leaf_fingerprint(odd)))
    assert_equal(leaf_fingerprint(good_pkgutil()).value().as_str(), leaf_hex())
    assert_true(not Bool(leaf_fingerprint("nothing here\n")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
