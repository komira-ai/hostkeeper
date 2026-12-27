# =============================================================================
# test_der.mojo -- just enough DER to read one extension of an X.509 certificate.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/der_tests.rs; every test is ported, with the same names. A byte string is a
# `List[UInt8]` in this package's API (a borrowed argument is no copy in Mojo, so it costs what a Rust `&[u8]` costs).
# `tlv` of the module under test is the reader; the writer of the tests' certificates is `hostkeeper_package.fakes.tlv`,
# imported here as `build`.
#
# New in the Mojo port: the tag and the content of a one-byte and of a 255-byte long form, and the tests of the arc
# above 127 (masked to seven bits), which Rust has in one assertion.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.der import SOURCE_REPOSITORY_REF, fulcio, tlv, utf8_extension
from hostkeeper_package.fakes import (
    BUILD_SIGNER_URI,
    RUNNER_ENVIRONMENT,
    SOURCE_REPOSITORY_DIGEST,
    SOURCE_REPOSITORY_OWNER_URI,
    BundleSpec,
    assert_bytes,
    bytes_of,
    certificate,
    extension as build_extension,
    tlv as build,
)

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


def _b(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _repeat(value: Int, count: Int) -> List[UInt8]:
    """`count` bytes of `value`."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(UInt8(value))
    return out^


def _spec() -> BundleSpec:
    return BundleSpec(
        "example-org",
        "tool",
        ".github/workflows/artifacts.yml",
        "refs/heads/main",
        COMMIT,
        COMMIT,
        "github-hosted",
        "tool.tar",
        COMMIT,
    )


def _certificate_of(list: List[UInt8]) -> List[UInt8]:
    """A certificate whose extensions list holds exactly `list` (already encoded entries)."""
    var tbs = build(0xA3, build(0x30, list))
    return build(0x30, build(0x30, tbs))


def _good_entry(value: String) -> List[UInt8]:
    """One valid extension entry for the source ref arc."""
    return build_extension(SOURCE_REPOSITORY_REF, value)


def _ref_oid() -> List[UInt8]:
    return fulcio(SOURCE_REPOSITORY_REF)


def _entry_with(parts: List[List[UInt8]]) -> List[UInt8]:
    """An extension entry for the source ref arc made of `parts` after its identifier."""
    var body = build(0x06, _ref_oid())
    for i in range(len(parts)):
        body.extend(parts[i].copy())
    return build(0x30, body)


def _is_none(found: Optional[String]) -> Bool:
    return not Bool(found)


# Proves a short length is one byte and the rest of the input is handed back. Catches a reader that drops the trailing
# bytes or misreads the length.
def test_a_short_length_is_read_and_the_rest_is_returned() raises:
    var found = tlv(_b(0x04, 0x02, 1, 2, 3, 4)).value().copy()
    assert_equal(found.tag, UInt8(0x04))
    assert_bytes(found.content, _b(1, 2))
    assert_bytes(found.rest, _b(3, 4))
    var empty = tlv(_b(0x05, 0x00)).value().copy()
    assert_equal(empty.tag, UInt8(0x05))
    assert_equal(len(empty.content), 0)
    assert_equal(len(empty.rest), 0)


# Proves the long form with one, two and four length bytes gives the same element as the short form. Catches a reader
# that mis-assembles a multi-byte length.
def test_long_lengths_of_one_two_and_four_bytes_are_read() raises:
    var one = _b(0x04, 0x81, 0x80)
    one.extend(_repeat(7, 0x80))
    one.append(9)
    var first = tlv(one).value().copy()
    assert_equal(first.tag, UInt8(0x04))
    assert_equal(len(first.content), 0x80)
    assert_bytes(first.rest, _b(9))

    var two = _b(0x30, 0x82, 0x01, 0x02)
    two.extend(_repeat(8, 0x102))
    var second = tlv(two).value().copy()
    assert_equal(second.tag, UInt8(0x30))
    assert_equal(len(second.content), 0x102)
    assert_equal(len(second.rest), 0)

    var third = tlv(_b(0x04, 0x84, 0, 0, 0, 2, 9, 8, 7)).value().copy()
    assert_bytes(third.content, _b(9, 8))
    assert_bytes(third.rest, _b(7))


# Proves a length of zero digits (indefinite) or more than four bytes is refused. Catches a reader that follows an
# indefinite length or overflows on a huge one.
def test_a_length_of_more_than_four_bytes_or_indefinite_is_refused() raises:
    assert_false(Bool(tlv(_b(0x30, 0x80, 0x04, 0x00, 0x00, 0x00))))
    assert_false(Bool(tlv(_b(0x04, 0x85, 0, 0, 0, 0, 1, 1))))
    assert_false(Bool(tlv(_b(0x04, 0xFF, 1, 2))))


# Proves the high tag number form is refused. Catches a reader that takes the next byte of a multi-byte tag for the
# length.
def test_a_high_tag_number_is_refused() raises:
    assert_false(Bool(tlv(_b(0x1F, 0x01, 0x00))))
    assert_false(Bool(tlv(_b(0xBF, 0x01, 0x00))))


# Proves input that ends early (nothing, a tag alone, cut length digits, cut content) is refused. Catches a reader that
# fails or invents bytes past the end of its input.
def test_truncated_input_is_refused() raises:
    assert_false(Bool(tlv(List[UInt8]())))
    assert_false(Bool(tlv(_b(0x04))))
    assert_false(Bool(tlv(_b(0x04, 0x82, 0x01))))
    assert_false(Bool(tlv(_b(0x04, 0x81))))
    assert_false(Bool(tlv(_b(0x04, 0x05, 1, 2))))
    assert_false(Bool(tlv(_b(0x04, 0x81, 0x05, 1))))


# Proves the Fulcio identifier of arc 14 is the bytes of 1.3.6.1.4.1.57264.1.14, and an arc over 127 is masked to seven
# bits. Catches a wrong base identifier or arc encoding.
def test_the_fulcio_identifier_of_arc_14_is_its_der_content() raises:
    assert_bytes(fulcio(14), _b(0x2B, 0x06, 0x01, 0x04, 0x01, 0x83, 0xBF, 0x30, 0x01, 0x0E))
    var masked = fulcio(0xFF)
    assert_equal(masked[len(masked) - 1], UInt8(0x7F))
    assert_equal(len(masked), 10)


# Proves the source ref and the other arcs are each read from their own extension. Catches a reader that returns the
# first extension, or confuses arcs.
def test_the_source_ref_is_read_from_its_fulcio_extension() raises:
    var cert = certificate(_spec())
    assert_equal(utf8_extension(cert, fulcio(SOURCE_REPOSITORY_REF)).value(), "refs/heads/main")
    assert_equal(utf8_extension(cert, fulcio(SOURCE_REPOSITORY_DIGEST)).value(), COMMIT)
    assert_equal(
        utf8_extension(cert, fulcio(BUILD_SIGNER_URI)).value(),
        "https://github.com/example-org/tool/.github/workflows/artifacts.yml@refs/heads/main",
    )
    assert_equal(utf8_extension(cert, fulcio(RUNNER_ENVIRONMENT)).value(), "github-hosted")
    assert_equal(utf8_extension(cert, fulcio(SOURCE_REPOSITORY_OWNER_URI)).value(), "https://github.com/example-org")


# Proves an arc the certificate does not carry reads as absent. Catches a reader that answers with some other
# extension's value.
def test_an_absent_arc_reads_as_none() raises:
    assert_true(_is_none(utf8_extension(certificate(_spec()), fulcio(99))))


# Proves a critical flag before the value does not hide the value. Catches a reader that expects the value right after
# the identifier.
def test_a_critical_flag_before_the_value_is_skipped() raises:
    var parts = List[List[UInt8]]()
    parts.append(build(0x01, _b(0xFF)))
    parts.append(build(0x04, build(0x0C, bytes_of("refs/tags/v2"))))
    var cert = _certificate_of(_entry_with(parts))
    assert_equal(utf8_extension(cert, _ref_oid()).value(), "refs/tags/v2")


# Proves a value that is not a UTF8String, or not valid UTF-8, reads as absent. Catches a reader that returns raw bytes
# of another type or fails on bad UTF-8.
def test_a_value_that_is_not_utf8_text_reads_as_none() raises:
    var octets = List[List[UInt8]]()
    octets.append(build(0x04, build(0x04, bytes_of("refs/tags/v2"))))
    assert_true(_is_none(utf8_extension(_certificate_of(_entry_with(octets)), _ref_oid())))

    var invalid = List[List[UInt8]]()
    invalid.append(build(0x04, build(0x0C, _b(0xFF, 0xFE))))
    assert_true(_is_none(utf8_extension(_certificate_of(_entry_with(invalid)), _ref_oid())))


# Proves anything that is not a certificate with a tbsCertificate and a `[3]` list of SEQUENCEs reads as absent. Catches a
# reader that accepts the wrong tag at any level of the nesting.
def test_a_malformed_certificate_reads_as_none() raises:
    var good = _good_entry("refs/tags/v2")
    var tbs = build(0xA3, build(0x30, good))

    assert_true(_is_none(utf8_extension(build(0x31, build(0x30, tbs)), _ref_oid())))
    assert_true(_is_none(utf8_extension(build(0x30, build(0x31, tbs)), _ref_oid())))
    assert_true(_is_none(utf8_extension(build(0x30, build(0x30, build(0x02, _b(1)))), _ref_oid())))
    assert_true(_is_none(utf8_extension(build(0x30, build(0x30, build(0xA3, build(0x31, good)))), _ref_oid())))
    assert_true(_is_none(utf8_extension(List[UInt8](), _ref_oid())))


# Proves entries that are not SEQUENCEs, or have no identifier first, or no value, are passed over and a later valid
# entry is still found. Catches a reader that stops at the first odd entry.
def test_odd_entries_are_skipped_and_a_later_match_is_found() raises:
    var list = build(0x31, _good_entry("refs/tags/v1"))
    list.extend(build(0x30, build(0x04, bytes_of("not an identifier"))))
    list.extend(_entry_with(List[List[UInt8]]()))
    var flag_only = List[List[UInt8]]()
    flag_only.append(build(0x01, _b(0xFF)))
    list.extend(_entry_with(flag_only))
    list.extend(build_extension(9, "other"))
    list.extend(_good_entry("refs/tags/v3"))
    assert_equal(utf8_extension(_certificate_of(list), _ref_oid()).value(), "refs/tags/v3")


# Proves a malformed entry alone gives nothing, and garbage after the list does not hide an earlier match. Catches a
# reader that needs the whole list to be well formed.
def test_trailing_garbage_after_a_match_does_not_hide_it() raises:
    var odd = _entry_with(List[List[UInt8]]())
    assert_true(_is_none(utf8_extension(_certificate_of(odd), _ref_oid())))

    var list = _good_entry("refs/tags/v4")
    list.extend(_b(0x30, 0x09, 0x01))
    assert_equal(utf8_extension(_certificate_of(list), _ref_oid()).value(), "refs/tags/v4")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
