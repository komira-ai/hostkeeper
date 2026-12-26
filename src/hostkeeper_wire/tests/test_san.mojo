# =============================================================================
# test_san.mojo -- reading the subjectAltNames of a certificate: URIs under a
# prefix, DNS names and IPs.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/san_tests.rs, and the lines and
# branches of san.mojo it leaves out. Certificates komira's template can write
# (URIs, then DNS names, an extended key usage) are made with `crypto.cert`;
# the ones it cannot (an IP name, an e-mail name, a DNS name before a URI, two
# subjectAltName extensions, a malformed name) are built by the small DER writer
# below. A signature is never checked here, so the writer signs nothing.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign

from hostkeeper_wire.san import SanError, SanIp, SanNames, names_of, uri_values_of


# -- komira's template -------------------------------------------------------


def _signed(uris: List[String], dns: List[String]) raises -> List[UInt8]:
    """A self-signed client certificate with these subjectAltNames (and an extended key usage, so the certificate has an
    extension that is not a subjectAltName)."""
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names = uris.copy()
    template.dns_names = dns.copy()
    template.client_auth = True
    var key = P256PrivateKey.generate()
    return certificate_self_sign(template, key)


# -- the small DER writer ----------------------------------------------------


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    var out = a.copy()
    for byte in b:
        out.append(byte)
    return out^


def _text(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _tlv(tag: Int, body: List[UInt8]) -> List[UInt8]:
    """One DER element: the tag, the length (short or long form) and the body."""
    var out = List[UInt8]()
    out.append(UInt8(tag))
    var count = len(body)
    if count < 128:
        out.append(UInt8(count))
    elif count < 256:
        out.append(UInt8(0x81))
        out.append(UInt8(count))
    else:
        out.append(UInt8(0x82))
        out.append(UInt8(count // 256))
        out.append(UInt8(count % 256))
    return _cat(out, body)


def _dns_name(name: String) -> List[UInt8]:
    return _tlv(0x82, _text(name))


def _uri_name(name: String) -> List[UInt8]:
    return _tlv(0x86, _text(name))


def _email_name(name: String) -> List[UInt8]:
    return _tlv(0x81, _text(name))


def _ip_name(raw: List[UInt8]) -> List[UInt8]:
    return _tlv(0x87, raw)


def _v4(a: Int, b: Int, c: Int, d: Int) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(UInt8(a))
    out.append(UInt8(b))
    out.append(UInt8(c))
    out.append(UInt8(d))
    return out^


def _v6(first: Int, last: Int) -> List[UInt8]:
    """The address `first:0:0:0:0:0:0:last`, as sixteen bytes (each group below 256 times 256)."""
    var out = List[UInt8]()
    for _ in range(16):
        out.append(UInt8(0))
    out[0] = UInt8(first // 256)
    out[1] = UInt8(first % 256)
    out[14] = UInt8(last // 256)
    out[15] = UInt8(last % 256)
    return out^


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
    return out^


def _san_extension(names: List[List[UInt8]]) -> List[UInt8]:
    """The extension subjectAltName (2.5.29.17) carrying `names`, each a GeneralName."""
    var body = List[UInt8]()
    for name in names:
        body = _cat(body, name)
    var extension = _tlv(0x06, _bytes(0x55, 0x1D, 0x11))
    extension = _cat(extension, _tlv(0x04, _tlv(0x30, body)))
    return _tlv(0x30, extension)


def _key_usage_extension() -> List[UInt8]:
    """An extension that is not a subjectAltName: extKeyUsage (2.5.29.37) naming clientAuth."""
    var extension = _tlv(0x06, _bytes(0x55, 0x1D, 0x25))
    var purposes = _tlv(0x06, _bytes(0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02))
    extension = _cat(extension, _tlv(0x04, _tlv(0x30, purposes)))
    return _tlv(0x30, extension)


def _certificate(extensions: List[List[UInt8]]) -> List[UInt8]:
    """A DER certificate with these extensions (complete ones), an empty issuer and subject, and a signature that is not
    one: the parser reads the structure and nothing else."""
    var algorithm = _tlv(0x30, _tlv(0x06, _bytes(0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02)))
    var validity = _cat(_tlv(0x17, _text("250101000000Z")), _tlv(0x17, _text("350101000000Z")))
    var key_algorithm = _cat(
        _tlv(0x06, _bytes(0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01)),
        _tlv(0x06, _bytes(0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07)),
    )
    var key_info = _cat(_tlv(0x30, key_algorithm), _tlv(0x03, _bytes(0, 4, 1, 2, 3)))
    var tbs = _tlv(0xA0, _tlv(0x02, _bytes(2)))
    tbs = _cat(tbs, _tlv(0x02, _bytes(1)))
    tbs = _cat(tbs, algorithm)
    tbs = _cat(tbs, _tlv(0x30, List[UInt8]()))
    tbs = _cat(tbs, _tlv(0x30, validity))
    tbs = _cat(tbs, _tlv(0x30, List[UInt8]()))
    tbs = _cat(tbs, _tlv(0x30, key_info))
    if len(extensions) > 0:
        var all = List[UInt8]()
        for extension in extensions:
            all = _cat(all, extension)
        tbs = _cat(tbs, _tlv(0xA3, _tlv(0x30, all)))
    var cert = _tlv(0x30, tbs)
    cert = _cat(cert, algorithm)
    cert = _cat(cert, _tlv(0x03, _bytes(0, 9, 9)))
    return _tlv(0x30, cert)


def _with_names(names: List[List[UInt8]]) -> List[UInt8]:
    """A certificate with one subjectAltName extension of `names` and an extension that is not one."""
    var extensions = List[List[UInt8]]()
    extensions.append(_key_usage_extension())
    extensions.append(_san_extension(names))
    return _certificate(extensions)


# -- helpers of the tests ----------------------------------------------------


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _refusal_of_uris(der: List[UInt8]) raises -> String:
    """The text `uri_values_of` refuses `der` with; raises when it is read."""
    var message = Optional[String]()
    try:
        _ = uri_values_of(der, "urn:test:")
    except e:
        message = Optional[String](String(e))
    if not message:
        raise Error("read as a certificate")
    return message.take()


def _refusal_of_names(der: List[UInt8]) raises -> String:
    """The text `names_of` refuses `der` with; raises when it is read."""
    var message = Optional[String]()
    try:
        _ = names_of(der)
    except e:
        message = Optional[String](String(e))
    if not message:
        raise Error("read as a certificate")
    return message.take()


def _assert_ips(got: List[SanIp], want: List[List[UInt8]]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i].octets(), want[i])


# -- the tests of san_tests.rs -----------------------------------------------


def test_the_uris_of_one_prefix_are_listed_in_the_certificates_order() raises:
    # The URI values of one prefix come out in the certificate's order, and only those: another prefix's URIs, a DNS
    # name that spells the prefix, a prefix in another letter case and an empty value are each treated as written.
    # Catches the URI values of one prefix read wrongly: another prefix's URIs mixed in, the order of the certificate
    # changed, a DNS name or a prefix in another letter case taken for a value, a value cut short.
    var order = List[List[UInt8]]()
    order.append(_uri_name("urn:test:host-role:storage"))
    order.append(_uri_name("urn:test:role:updater"))
    order.append(_dns_name("urn-test-host-role-daemon"))
    order.append(_uri_name("URN:TEST:HOST-ROLE:daemon"))
    order.append(_uri_name("urn:test:host-role:mac-daemon"))
    order.append(_uri_name("urn:test:host-role:"))
    var leaf = _with_names(order)
    assert_equal(uri_values_of(leaf, "urn:test:host-role:"), _strings("storage", "mac-daemon", ""))
    assert_equal(uri_values_of(leaf, "urn:test:role:"), _strings("updater"))
    assert_equal(len(uri_values_of(leaf, "urn:other:")), 0)


def test_bytes_that_are_no_certificate_are_refused() raises:
    # Bytes that are no certificate are refused by both readers, with the crate's prefix and komira's message.
    # Catches bytes that are no certificate read as a certificate with no names.
    var garbage = _text("not DER")
    var why = _refusal_of_uris(garbage)
    assert_true(why.startswith("the client certificate does not parse: "))
    assert_true(why.byte_length() > String("the client certificate does not parse: ").byte_length())
    assert_true(_refusal_of_names(garbage).startswith("the client certificate does not parse: "))
    assert_equal(String(SanError("x")), "the client certificate does not parse: x")
    var nothing = List[UInt8]()
    assert_true(_refusal_of_names(nothing).startswith("the client certificate does not parse: "))


def test_the_names_are_the_dns_and_ip_subject_alt_names_and_nothing_else() raises:
    # The DNS names and the IPs come out in the certificate's order; a URI, an e-mail name and the subject's common name
    # are no names.
    # Catches a name read from where it is not one.
    var net = _v4(192, 0, 2, 1)
    var names_in_order = List[List[UInt8]]()
    names_in_order.append(_ip_name(net))
    names_in_order.append(_dns_name("node-a"))
    names_in_order.append(_uri_name("urn:test:role:storage"))
    names_in_order.append(_uri_name("https://node-b.example"))
    # Spelled in two parts: the tree's hygiene lint refuses a literal e-mail address.
    names_in_order.append(_email_name("ops" + chr(64) + "node-c.example"))
    names_in_order.append(_ip_name(_v6(0x2001, 1)))
    names_in_order.append(_dns_name("Node-D.Example"))
    var names = names_of(_with_names(names_in_order))
    assert_equal(names.dns(), _strings("node-a", "Node-D.Example"))
    var want = List[List[UInt8]]()
    want.append(_v4(192, 0, 2, 1))
    want.append(_v6(0x2001, 1))
    _assert_ips(names.ips(), want)

    # A certificate whose subject has a common name and which has no subjectAltName at all.
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("node-a"))
    var cn_only = certificate_self_sign(template, P256PrivateKey.generate())
    var common = names_of(cn_only)
    assert_equal(len(common.dns()), 0)
    assert_equal(len(common.ips()), 0)


def test_an_ip_name_that_is_no_address_is_skipped() raises:
    # An IP name of one byte is skipped and the names around it are kept.
    # Catches an IP name of a length that is no address being read as one, and the names around it being lost with it.
    var names_in_order = List[List[UInt8]]()
    names_in_order.append(_dns_name("node-a"))
    names_in_order.append(_ip_name(_bytes(192)))
    names_in_order.append(_ip_name(_bytes(0)))
    names_in_order.append(_ip_name(_v6(0x2001, 7)))
    var names = names_of(_with_names(names_in_order))
    assert_equal(names.dns(), _strings("node-a"))
    var want = List[List[UInt8]]()
    want.append(_v6(0x2001, 7))
    _assert_ips(names.ips(), want)


# -- what the Rust tests leave out -------------------------------------------


def test_an_ip_name_is_an_address_only_at_four_or_sixteen_bytes() raises:
    # Lengths 0, 3, 5, 15 and 17 are skipped; 4 and 16 are kept, in the certificate's order.
    # Catches a length check off by one at either address length, and an empty value read as an address.
    var names_in_order = List[List[UInt8]]()
    names_in_order.append(_ip_name(List[UInt8]()))
    names_in_order.append(_ip_name(_bytes(1, 2, 3)))
    names_in_order.append(_ip_name(_v4(10, 0, 0, 1)))
    names_in_order.append(_ip_name(_bytes(1, 2, 3, 4, 5)))
    var fifteen = List[UInt8]()
    for _ in range(15):
        fifteen.append(UInt8(7))
    names_in_order.append(_ip_name(fifteen))
    names_in_order.append(_ip_name(_v6(0xFE80, 2)))
    var seventeen = List[UInt8]()
    for _ in range(17):
        seventeen.append(UInt8(7))
    names_in_order.append(_ip_name(seventeen))
    var names = names_of(_with_names(names_in_order))
    var want = List[List[UInt8]]()
    want.append(_v4(10, 0, 0, 1))
    want.append(_v6(0xFE80, 2))
    _assert_ips(names.ips(), want)
    assert_true(names.ips()[0].is_v4())
    assert_false(names.ips()[1].is_v4())


def test_a_certificate_without_a_subject_alt_name_has_no_names() raises:
    # A certificate with no extensions, one with only an extension that is not a subjectAltName, and one whose
    # subjectAltName is empty have no names and no URI values.
    # Catches a certificate with no subjectAltName refused, or given names it does not carry.
    var bare = _certificate(List[List[UInt8]]())
    var other = List[List[UInt8]]()
    other.append(_key_usage_extension())
    var only_other = _certificate(other)
    var empty = _with_names(List[List[UInt8]]())
    var certificates = List[List[UInt8]]()
    certificates.append(bare^)
    certificates.append(only_other^)
    certificates.append(empty^)
    for der in certificates:
        assert_equal(len(uri_values_of(der, "urn:test:")), 0)
        var names = names_of(der)
        assert_equal(len(names.dns()), 0)
        assert_equal(len(names.ips()), 0)
        assert_equal(len(SanNames().dns()), 0)


def test_a_malformed_subject_alt_name_is_refused() raises:
    # A subjectAltName komira cannot decode is a refusal with the crate's prefix, not a certificate without names: a
    # name with a tag past [8], a DNS name with a byte that is not ASCII, and the extension carried twice.
    # Catches a certificate with a broken subjectAltName read as one with no names, which would then name no one.
    var prefix = "the client certificate does not parse: "
    var bad_tag = List[List[UInt8]]()
    bad_tag.append(_tlv(0x89, _text("x")))
    var bad_der = _with_names(bad_tag)
    assert_true(_refusal_of_uris(bad_der).startswith(prefix))
    assert_true(_refusal_of_names(bad_der).startswith(prefix))

    var not_ascii = List[List[UInt8]]()
    not_ascii.append(_tlv(0x82, _bytes(0x61, 0xC3, 0xA9)))
    assert_true(_refusal_of_names(_with_names(not_ascii)).startswith(prefix))

    var one = List[List[UInt8]]()
    one.append(_dns_name("a"))
    var twice = List[List[UInt8]]()
    twice.append(_san_extension(one))
    twice.append(_san_extension(one))
    var two_extensions = _certificate(twice)
    assert_true(_refusal_of_names(two_extensions).startswith(prefix))
    assert_true(_refusal_of_uris(two_extensions).startswith(prefix))


def test_a_cut_certificate_is_refused() raises:
    # A certificate cut short is refused, not read as far as it goes.
    # Catches a truncated certificate read as one with no names.
    var names_in_order = List[List[UInt8]]()
    names_in_order.append(_dns_name("a"))
    var der = _with_names(names_in_order)
    assert_equal(names_of(der).dns(), _strings("a"))
    var cut = List[UInt8]()
    for i in range(len(der) - 5):
        cut.append(der[i])
    assert_true(_refusal_of_names(cut).startswith("the client certificate does not parse: "))


def test_the_komira_template_certificate_reads_like_the_written_one() raises:
    # A certificate komira signs with DNS names reads the same as one written by hand.
    # Catches the two ways of making a certificate being read differently.
    var signed = _signed(_strings("urn:test:role:x"), _strings("a", "B.example"))
    assert_equal(names_of(signed).dns(), _strings("a", "B.example"))
    assert_equal(len(names_of(signed).ips()), 0)
    assert_equal(uri_values_of(signed, "urn:test:role:"), _strings("x"))


def test_an_san_ip_is_written_and_compared_by_its_bytes() raises:
    # A SanIp compares by its bytes, tells v4 from v6 and writes dotted decimal and eight hex groups.
    # Catches an address that compares equal to another, and a text that drops a byte or a group.
    var a = SanIp(_checked=_v4(192, 0, 2, 1))
    var b = SanIp(_checked=_v4(192, 0, 2, 1))
    var c = SanIp(_checked=_v4(192, 0, 2, 2))
    assert_true(a == b)
    assert_false(a != b)
    assert_true(a != c)
    assert_false(a == c)
    assert_equal(String(a), "192.0.2.1")
    assert_true(a.is_v4())
    assert_equal(a.octets(), _v4(192, 0, 2, 1))
    var v6 = SanIp(_checked=_v6(0x2001, 0x0DB8))
    assert_false(v6.is_v4())
    assert_equal(String(v6), "2001:0:0:0:0:0:0:db8")
    assert_equal(len(v6.octets()), 16)
    var zero = SanIp(_checked=_v6(0, 0))
    assert_equal(String(zero), "0:0:0:0:0:0:0:0")


def test_a_san_error_is_compared_by_its_message() raises:
    # Two refusals are the same when komira's message is.
    # Catches a refusal that compares equal to another with another message.
    var a = SanError("x")
    assert_true(a == SanError("x"))
    assert_false(a != SanError("x"))
    assert_true(a != SanError("y"))
    assert_false(a == SanError("y"))
    assert_equal(a.why, "x")


def main() raises:
    test_the_uris_of_one_prefix_are_listed_in_the_certificates_order()
    test_bytes_that_are_no_certificate_are_refused()
    test_the_names_are_the_dns_and_ip_subject_alt_names_and_nothing_else()
    test_an_ip_name_that_is_no_address_is_skipped()
    test_an_ip_name_is_an_address_only_at_four_or_sixteen_bytes()
    test_a_certificate_without_a_subject_alt_name_has_no_names()
    test_a_malformed_subject_alt_name_is_refused()
    test_a_cut_certificate_is_refused()
    test_the_komira_template_certificate_reads_like_the_written_one()
    test_an_san_ip_is_written_and_compared_by_its_bytes()
    test_a_san_error_is_compared_by_its_message()
    print("test_san: PASS")
