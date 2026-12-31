# =============================================================================
# test_small_values.mojo -- the small value types and helpers of the package: what an outcome writes, when two identities are
# equal, the octal text of a mode, a bare name's directory, the error of a reader of no BMC, and a PKCS#8 key that is not
# shaped as the host key is.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from hostkeeper_steps.fakes import scratch
from runtime_paths import test_tmpdir

from hostkeeper_enroll._der import pkcs8_scalar, tlv
from hostkeeper_enroll._files import parent_of
from hostkeeper_enroll.bmc import NoIpmi
from hostkeeper_enroll.claims import ClaimsError
from hostkeeper_enroll.enroller_types import Identity, Outcome
from hostkeeper_enroll.fakes import KeyWriteFails, PlistEntry, managed_plist, mode_of
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.trust import TrustError
from hostkeeper_enroll.wire import HostId
from hostkeeper_steps._sys import IoError


def _identity(generation: UInt64) -> Identity:
    return Identity(
        HostId.new(String("web-1")).value().copy(),
        generation,
        UInt64(10),
        UInt64(20),
        String("cert"),
        String("ca"),
        String("key"),
    )


# Proves two identities are equal exactly when every one of their seven fields is, and an outcome writes the kind of step and, for
# a stored generation, its number. Catches an identity compared on some of its fields and an outcome text that names no generation.
def test_identities_compare_on_every_field_and_outcomes_write_their_generation() raises:
    var base = _identity(UInt64(1))
    assert_true(base == _identity(UInt64(1)))
    assert_false(base == _identity(UInt64(2)))
    assert_false(base != _identity(UInt64(1)))
    var other_id = _identity(UInt64(1))
    other_id.host_id = HostId.new(String("web-2")).value().copy()
    assert_false(base == other_id)
    var other_from = _identity(UInt64(1))
    other_from.not_before = UInt64(11)
    assert_false(base == other_from)
    var other_to = _identity(UInt64(1))
    other_to.not_after = UInt64(21)
    assert_false(base == other_to)
    var other_cert = _identity(UInt64(1))
    other_cert.cert = String("other")
    assert_false(base == other_cert)
    var other_ca = _identity(UInt64(1))
    other_ca.ca = String("other")
    assert_false(base == other_ca)
    var other_key = _identity(UInt64(1))
    other_key.key = String("other")
    assert_false(base == other_key)

    assert_equal(String(Outcome.idle()), "Idle")
    assert_equal(String(Outcome.pending()), "Pending")
    assert_equal(String(Outcome.enrolled(_identity(UInt64(3)))), "Enrolled(generation 3)")
    assert_equal(String(Outcome.renewed(_identity(UInt64(4)))), "Renewed(generation 4)")
    assert_true(Outcome.idle() != Outcome.pending())


# Proves a mode that lets others write is named in octal, zero as `0`, and a directory is the part of a path before its last slash:
# `.` for a bare name and `/` for a name at the root. Catches a mode written in decimal and a bare name given an empty directory.
def test_a_writable_mode_is_named_in_octal_and_a_bare_name_has_the_current_directory() raises:
    assert_equal(String(TrustError.writable(0)), "mode 0 lets the group or others write it")
    assert_equal(String(TrustError.writable(0o666)), "mode 666 lets the group or others write it")
    assert_equal(parent_of(String("name")), ".")
    assert_equal(parent_of(String("/name")), "/")
    assert_equal(parent_of(String("/a/b")), "/a")


# Proves an unreadable ioreg is written with the cause, and that the type of a claims source with no BMC reader refuses any
# question. Catches an error that hides why the platform could not be read.
def test_an_unreadable_ioreg_names_its_cause_and_no_bmc_reader_answers() raises:
    assert_equal(ClaimsError.unreadable(IoError.os(2)).debug(), "Unreadable(" + String(IoError.os(2)) + ")")
    var raised = False
    try:
        _ = NoIpmi().lan_parameter(UInt8(1), UInt8(5))
    except:
        raised = True
    assert_true(raised)


# Proves a PKCS#8 key that has another shape than the host key is refused, naming what was missing: an integer where the version
# should be, and a scalar that is not 32 bytes. Catches a key of another curve size read as the host key.
def test_a_pkcs8_key_of_another_shape_is_refused() raises:
    var not_version = tlv(UInt8(0x30), Span(tlv(UInt8(0x04), Span(List[UInt8]()))))
    var refused = String()
    try:
        _ = pkcs8_scalar(Span(not_version))
    except e:
        refused = String(e)
    assert_equal(refused, "the PKCS#8 key has no version where it should")

    var scalar = List[UInt8](length=31, fill=7)
    var version = List[UInt8]()
    version.append(UInt8(0x02))
    version.append(UInt8(0x01))
    version.append(UInt8(0x01))
    var ec = version.copy()
    ec.extend(Span(tlv(UInt8(0x04), Span(scalar))))
    var inner = tlv(UInt8(0x30), Span(ec))
    var pkcs8 = List[UInt8]()
    pkcs8.append(UInt8(0x02))
    pkcs8.append(UInt8(0x01))
    pkcs8.append(UInt8(0x00))
    pkcs8.extend(Span(tlv(UInt8(0x30), Span(List[UInt8]()))))
    pkcs8.extend(Span(tlv(UInt8(0x04), Span(inner))))
    var short = String()
    try:
        _ = pkcs8_scalar(Span(tlv(UInt8(0x30), Span(pkcs8))))
    except e:
        short = String(e)
    assert_equal(short, "the PKCS#8 key's scalar has 31 bytes, not 32")


# Proves the managed preferences the fakes write escape the three characters XML reserves, so a value holding them reads back as
# written. Catches a plist a parser would refuse or read as markup.
def test_the_fake_preferences_escape_the_characters_xml_reserves() raises:
    var entries = List[PlistEntry]()
    entries.append(PlistEntry.string("k", "a&b<c>d"))
    var document = managed_plist(entries)
    var text = String(unsafe_from_utf8=Span(document))
    assert_true("a&amp;b&lt;c&gt;d" in text)


# Proves the store that fails to write its pending key hands every other call to the pki directory it wraps: it opens, reports no
# renewal asked, clears nothing, and a path that is not there has no mode. Catches a wrapper that changes more than the one write.
def test_the_key_failing_store_forwards_everything_but_the_key_write() raises:
    var dir = scratch(test_tmpdir(), "small_values_store")
    var store = KeyWriteFails(PkiDir.new(dir))
    _ = store.open()
    assert_false(store.renewal_asked())
    store.clear_renewal()
    assert_false(Bool(store.current()))
    with assert_raises():
        _ = mode_of(dir + "/missing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
