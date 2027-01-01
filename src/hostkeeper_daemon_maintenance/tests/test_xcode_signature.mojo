# =============================================================================
# test_xcode_signature.mojo -- the verdict on `pkgutil --check-signature`'s report: Apple's own signature, ending at Apple Root CA.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/signature_tests.rs (three tests, whole texts by equality).
#
# Tests:
#   test_the_report_is_read_as_a_status_and_a_chain -- the status and the chain, leaf first, each with its name and its fingerprint
#       in upper-case hex with no spaces, rows joined; hex rows that are not under a fingerprint's line are not fingerprint rows.
#       Catches a fingerprint cut at its first row or a chain that takes a stray hex line.
#   test_a_numbered_line_that_is_not_an_entry_is_not_one -- `1.x`, `a. x` and `. x` add no certificate. Catches a chain with an
#       entry no report made.
#   test_apples_report_passes -- Apple's chain with its fingerprint passes. Catches a rule that refuses Apple's own archive.
#   test_a_failed_comparison_prints_the_report_it_compared -- a link and a report (with and without a status, with a chain of two) print
#       as the Rust Debug text does. Catches a failure message that names no status, drops a link or joins the chain wrongly.
#   test_a_report_that_is_not_apples_fails_with_its_reason -- a developer's status, no status, no chain, another root and another
#       fingerprint, each by its whole text. Catches an archive signed by anyone but Apple.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.xcode_signature import (
    APPLE_ROOT_CA,
    APPLE_ROOT_CA_SHA256,
    Link,
    Report,
    parse,
    verdict,
)

def _apple_report() -> String:
    return String(
        'Package "Xcode_27.2.xip":\n',
        "   Status: signed Apple Software\n",
        "   Certificate Chain:\n",
        "    1. Software Signing\n",
        "       Expires: 2030-10-24 17:39:41 +0000\n",
        "       SHA256 Fingerprint:\n",
        "           d8 4d\n",
        "       ------------------------------------------------------------------------\n",
        "    2. Apple Root CA\n",
        "       Expires: 2035-02-09 21:40:36 +0000\n",
        "       SHA256 Fingerprint:\n",
        "           B0 B1 73 0E CB C7 FF 45 05 14 2C 49 F1 29 5E 6E\n",
        "           DA 6B CA ED 7E 2C 68 C5 BE 91 B5 A1 10 01 F0 24\n",
    )


def _report(status: Optional[String], *links: Link) -> Report:
    var out = Report()
    out.status = status
    for link in links:
        out.chain.append(link.copy())
    return out^


def _why(text: String) -> String:
    try:
        verdict(parse(text))
    except why:
        return why
    return String("passed")


# Proves the report is read as its status and its chain, leaf first, fingerprints joined in upper case; hex rows that are not under a
# fingerprint's line are no fingerprint rows. Catches a fingerprint cut at its first row or a chain that takes a stray hex line.
def test_the_report_is_read_as_a_status_and_a_chain() raises:
    assert_equal(
        parse(_apple_report()),
        _report(
            Optional[String]("signed Apple Software"),
            Link("Software Signing", "D84D"),
            Link(APPLE_ROOT_CA, APPLE_ROOT_CA_SHA256),
        ),
    )
    assert_equal(parse("1. Lone\nAB CD\n"), _report(None, Link("Lone", "")))
    assert_equal(parse("SHA256 Fingerprint:\nAB CD\n"), Report())
    assert_equal(parse("1. Ended\nSHA256 Fingerprint:\n\nAB CD\n"), _report(None, Link("Ended", "")))


# Proves a numbered line that is no entry (`1.x`, `a. x`, `. x`) adds no certificate. Catches a chain with an entry no report made.
def test_a_numbered_line_that_is_not_an_entry_is_not_one() raises:
    for line in ["1.x", "a. x", ". x"]:
        assert_equal(parse(String(line)), Report())


# Proves Apple's own report passes. Catches a rule that refuses Apple's own archive.
def test_apples_report_passes() raises:
    assert_equal(_why(_apple_report()), "passed")


# Proves a developer's status, no status, no chain, another root and another fingerprint each fail with their whole text. Catches an
# archive signed by anyone but Apple.
def test_a_report_that_is_not_apples_fails_with_its_reason() raises:
    var developer = _apple_report().replace(
        "signed Apple Software", "signed by a developer certificate issued by Apple for distribution"
    )
    assert_equal(
        _why(developer),
        'its status is "signed by a developer certificate issued by Apple for distribution", not "signed Apple Software"',
    )
    assert_equal(_why('Package "x":\n'), "it gives no status")
    assert_equal(_why("Status: signed Apple Software\n"), "it gives no certificate chain")
    assert_equal(
        _why(_apple_report().replace("2. Apple Root CA", "2. Mallory Root CA")),
        'its chain ends at "Mallory Root CA" with the SHA-256 fingerprint "'
        + String(APPLE_ROOT_CA_SHA256)
        + '", not at Apple Root CA ('
        + String(APPLE_ROOT_CA_SHA256)
        + ")",
    )
    assert_equal(
        _why(_apple_report().replace("DA 6B CA ED", "DA 6B CA EE")),
        'its chain ends at "Apple Root CA" with the SHA-256 fingerprint'
        ' "B0B1730ECBC7FF4505142C49F1295E6EDA6BCAEE7E2C68C5BE91B5A11001F024", not at Apple Root CA'
        " (B0B1730ECBC7FF4505142C49F1295E6EDA6BCAED7E2C68C5BE91B5A11001F024)",
    )


# Proves a link and a report print their name, fingerprint, status (or none) and chain, comma separated, so a failed equality shows
# the whole report. Catches a printout without the status, without a link, or with the chain's separator missing.
def test_a_failed_comparison_prints_the_report_it_compared() raises:
    assert_equal(String(Link("Apple Root CA", "B0B1")), 'Link { name: "Apple Root CA", sha256: "B0B1" }')
    assert_equal(String(Report()), "Report { status: None, chain: [] }")
    assert_equal(
        String(_report(Optional[String]("signed Apple Software"), Link("a", "1"), Link("b", "2"))),
        'Report { status: Some("signed Apple Software"), chain: [Link { name: "a", sha256: "1" },'
        ' Link { name: "b", sha256: "2" }] }',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
