# =============================================================================
# test_identity.mojo -- who a certificate says its holder is: the updater's
# role, host role and host id, under a pair of URI prefixes.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/identity_tests.rs, and the lines and
# branches of identity.mojo it leaves out. Certificates komira's template can
# write (URIs, then DNS names) are made with `crypto.cert`; the ones it cannot
# (a DNS name before a URI, an IP name) are built by the small DER writer below
# (a signature is never checked here).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign

from hostkeeper_wire.identity import (
    DEFAULT_HOST_ROLE_URI_PREFIX,
    DEFAULT_ROLE_URI_PREFIX,
    UPDATER_ROLE,
    Identity,
    IdentityError,
    PrefixError,
    SanPrefixes,
    identity_of,
)
from hostkeeper_wire.names import HostId, RoleName


# -- komira's template -------------------------------------------------------


def _signed(uris: List[String], dns: List[String]) raises -> List[UInt8]:
    """A self-signed client certificate with these subjectAltNames (the URIs first, then the DNS names) and an extended
    key usage."""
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


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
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


def _ip_name(raw: List[UInt8]) -> List[UInt8]:
    return _tlv(0x87, raw)


def _certificate(names: List[List[UInt8]]) -> List[UInt8]:
    """A DER certificate with one subjectAltName extension carrying `names` (GeneralNames, in this order), an empty issuer
    and subject, and a signature that is not one: the parser reads the structure and nothing else."""
    var body = List[UInt8]()
    for name in names:
        body = _cat(body, name)
    var extension = _tlv(0x06, _bytes(0x55, 0x1D, 0x11))
    extension = _cat(extension, _tlv(0x04, _tlv(0x30, body)))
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
    tbs = _cat(tbs, _tlv(0xA3, _tlv(0x30, _tlv(0x30, extension))))
    var cert = _cat(_tlv(0x30, tbs), algorithm)
    cert = _cat(cert, _tlv(0x03, _bytes(0, 9, 9)))
    return _tlv(0x30, cert)


# -- helpers of the tests ----------------------------------------------------


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _kbf() raises -> SanPrefixes:
    """The prefixes of the certificates below: the ones kbf's CA made."""
    return SanPrefixes.new("urn:kbf:role:", "urn:kbf:host-role:")


def _identity(der: List[UInt8]) raises -> Identity:
    return identity_of(der, _kbf())


def _refusal(der: List[UInt8], prefixes: SanPrefixes) raises -> IdentityError:
    """The refusal `identity_of` gives `der`; raises when it is read as an identity."""
    var refusal = Optional[IdentityError]()
    try:
        _ = identity_of(der, prefixes)
    except e:
        refusal = Optional[IdentityError](e.copy())
    if not refusal:
        raise Error("read as an updater")
    return refusal.take()


def _refused(der: List[UInt8]) raises -> IdentityError:
    return _refusal(der, _kbf())


def _id(text: String) raises -> HostId:
    return HostId.parse(text)


def _role(text: String) raises -> RoleName:
    return RoleName.parse(text)


def _prefix_refusal(role: String, host_role: String) raises -> PrefixError:
    """The refusal the constructor `new` of `SanPrefixes` gives; raises when the pair is accepted."""
    var refusal = Optional[PrefixError]()
    try:
        _ = SanPrefixes.new(role, host_role)
    except e:
        refusal = Optional[PrefixError](e)
    if not refusal:
        raise Error("accepted: " + role + " " + host_role)
    return refusal.take()


def _kbf_cert() raises -> List[UInt8]:
    return _signed(_strings("urn:kbf:role:updater", "urn:kbf:host-role:storage"), _strings("s1"))


def _hostkeeper_cert() raises -> List[UInt8]:
    return _signed(_strings("urn:hostkeeper:role:updater", "urn:hostkeeper:host-role:storage"), _strings("s1"))


# -- the tests of identity_tests.rs ------------------------------------------


def test_an_updater_certificate_names_its_host_and_its_host_role() raises:
    # Every host role (any well-formed name, not a fixed list) is read from its own URI and the host id from the one DNS
    # name, whatever the order of the subjectAltNames.
    # Catches an updater certificate read as another host or role than it names.
    var roles = _strings("frontend", "storage", "daemon", "mac-daemon", "cache", "gpu-builder")
    for name in roles:
        var sans = _strings("urn:kbf:host-role:" + name, "urn:kbf:role:updater")
        var got = _identity(_signed(sans, _strings("host-7")))
        assert_true(got == Identity(_id("host-7"), _role(name)))
    var reversed = List[List[UInt8]]()
    reversed.append(_dns_name("s-1"))
    reversed.append(_uri_name("urn:kbf:host-role:storage"))
    reversed.append(_uri_name("urn:kbf:role:updater"))
    var read = _identity(_certificate(reversed))
    assert_equal(read.role.as_str(), "storage")
    assert_equal(read.host_id.as_str(), "s-1")


def test_a_certificate_of_another_role_is_no_updater() raises:
    # The farm's own roles, the coordinator's, a role in another letter case, an empty role, two roles, a role that is
    # only a DNS name and another scheme are no updater, and the refusal names the roles the certificate presents.
    # Catches a certificate of another role being taken for an updater's.
    var others = _strings("storage", "frontend", "daemon", "coordinator", "Updater", "admin", "")
    for other in others:
        var uris = _strings("urn:kbf:host-role:storage", "urn:kbf:role:" + other)
        var got = _refused(_signed(uris, _strings("host-7")))
        assert_true(got == IdentityError.not_an_updater(_strings(other)))
    var two = _strings("urn:kbf:host-role:storage", "urn:kbf:role:updater", "urn:kbf:role:storage")
    assert_true(_refused(_signed(two, _strings("host-7"))) == IdentityError.not_an_updater(_strings("updater", "storage")))
    var dns_only = _signed(_strings("urn:kbf:host-role:storage"), _strings("updater", "host-7"))
    assert_true(_refused(dns_only) == IdentityError.not_an_updater(List[String]()))
    var wrong_scheme = _signed(_strings("urn:other:role:updater"), _strings("host-7"))
    assert_true(_refused(wrong_scheme) == IdentityError.not_an_updater(List[String]()))


def test_an_updater_must_name_exactly_one_well_formed_host_role() raises:
    # A host role that is missing, repeated, malformed or in another letter case is refused with the host roles named.
    # Catches an updater certificate with such a host role being given a role to be limited and ordered by.
    var cases = List[List[String]]()
    cases.append(List[String]())
    cases.append(_strings("storage", "daemon"))
    cases.append(_strings("storage", "storage"))
    cases.append(_strings("Storage"))
    cases.append(_strings("mac_daemon"))
    cases.append(_strings(""))
    for names in cases:
        var uris = _strings("urn:kbf:role:updater")
        for name in names:
            uris.append("urn:kbf:host-role:" + name)
        var got = _refused(_signed(uris, _strings("host-7")))
        assert_true(got == IdentityError.host_role_name(names))


def test_an_updater_must_name_exactly_one_host_id() raises:
    # No DNS name, two, one that is not a host id (upper case, underscore, a leading hyphen, a dot) and an IP name only
    # are refused with the DNS names named.
    # Catches a certificate with no host id, two, or one that is not a host id being given an identity.
    var uris = _strings("urn:kbf:role:updater", "urn:kbf:host-role:daemon")
    var cases = List[List[String]]()
    cases.append(List[String]())
    cases.append(_strings("a", "b"))
    cases.append(_strings("HOST"))
    cases.append(_strings("host_1"))
    cases.append(_strings("-host"))
    cases.append(_strings("a.b"))
    for names in cases:
        assert_true(_refused(_signed(uris, names)) == IdentityError.host_id(names))
    # An IP address is not a host id, and it does not count as a DNS name.
    var with_ip = List[List[UInt8]]()
    with_ip.append(_uri_name("urn:kbf:role:updater"))
    with_ip.append(_uri_name("urn:kbf:host-role:daemon"))
    with_ip.append(_ip_name(_bytes(203, 0, 113, 5)))
    assert_true(_refused(_certificate(with_ip)) == IdentityError.host_id(List[String]()))


def test_bytes_that_are_no_certificate_name_no_one() raises:
    # Bytes that are no certificate are `NOT_A_CERTIFICATE`, and every refusal says what was wrong.
    # Catches bytes that are no certificate being read as one, and error texts that do not say what was wrong.
    var why = _refused(_text("not DER"))
    assert_equal(why.kind, IdentityError.NOT_A_CERTIFICATE)
    assert_true(String(why).startswith("the client certificate does not parse"))
    assert_equal(
        String(IdentityError.not_an_updater(_strings("storage"))),
        "the client certificate's role is not `updater` (it names [\"storage\"])",
    )
    assert_true("host role" in String(IdentityError.host_role_name(List[String]())))
    assert_true("host id" in String(IdentityError.host_id(List[String]())))


def test_the_prefixes_decide_which_certificates_are_read() raises:
    # A certificate under the kbf prefixes is an identity under those prefixes and no updater under the defaults, and a
    # certificate under the default prefixes is the reverse.
    # Catches the prefixes ignored, or one pair hard-wired.
    var want = Identity(_id("s1"), _role("storage"))
    var kbf = _kbf()
    var default = SanPrefixes.default()
    assert_true(identity_of(_kbf_cert(), kbf) == want)
    assert_true(_refusal(_kbf_cert(), default) == IdentityError.not_an_updater(List[String]()))
    assert_true(identity_of(_hostkeeper_cert(), default) == want)
    assert_true(_refusal(_hostkeeper_cert(), kbf) == IdentityError.not_an_updater(List[String]()))


def test_each_prefix_reads_only_its_own_uris() raises:
    # The two namespaces are told apart even when a certificate carries both pairs.
    # Catches a host role read under the role prefix, or the other way round.
    var both = _signed(
        _strings(
            "urn:kbf:role:updater",
            "urn:kbf:host-role:storage",
            "urn:hostkeeper:role:other",
            "urn:hostkeeper:host-role:daemon",
        ),
        _strings("s1"),
    )
    var got = identity_of(both, _kbf())
    assert_equal(got.role.as_str(), "storage")
    assert_true(_refusal(both, SanPrefixes.default()) == IdentityError.not_an_updater(_strings("other")))


def test_the_default_prefixes_are_the_hostkeeper_namespace() raises:
    # The defaults are the namespace the CA documents, the accessors do not swap the two, and the pair is accepted by
    # `new`.
    # Catches the default prefixes spelled other than the documented namespace, and accessors that swap the two.
    var default = SanPrefixes.default()
    assert_equal(default.role(), "urn:hostkeeper:role:")
    assert_equal(default.host_role(), "urn:hostkeeper:host-role:")
    assert_equal(default.role(), String(DEFAULT_ROLE_URI_PREFIX))
    assert_equal(default.host_role(), String(DEFAULT_HOST_ROLE_URI_PREFIX))
    assert_equal(String(UPDATER_ROLE), "updater")
    var built = SanPrefixes.new(String(DEFAULT_ROLE_URI_PREFIX), String(DEFAULT_HOST_ROLE_URI_PREFIX))
    assert_true(built == default)
    assert_false(built != default)
    assert_true(_kbf() != default)
    assert_false(_kbf() == default)
    assert_true(SanPrefixes.new("urn:a:", "urn:b:") != SanPrefixes.new("urn:a:", "urn:c:"))
    assert_true(SanPrefixes.new("urn:a:", "urn:b:") != SanPrefixes.new("urn:c:", "urn:b:"))


def test_prefixes_are_refused_when_empty_invisible_or_overlapping() raises:
    # An empty prefix, a prefix with a space, a control character, a non-ASCII character or a tab, and two prefixes one
    # of which starts the other are refused with the rule broken, and each refusal writes the crate's text.
    # Catches a pair of prefixes accepted that would make a URI of both namespaces, or a prefix that cannot appear in a
    # URI, and a refusal that does not say which rule broke.
    assert_true(_prefix_refusal("", "urn:b:") == PrefixError.empty())
    assert_true(_prefix_refusal("urn:a:", "") == PrefixError.empty())
    assert_true(_prefix_refusal("urn a:", "urn:b:") == PrefixError.not_visible("urn a:"))
    assert_true(_prefix_refusal("urn:a:", "urn:b\n:") == PrefixError.not_visible("urn:b\n:"))
    var accent = "urn:" + chr(0xE9) + ":"
    assert_true(_prefix_refusal(accent, "urn:b:") == PrefixError.not_visible(accent))
    assert_true(_prefix_refusal("urn:a:", "\t") == PrefixError.not_visible("\t"))
    # The refusal quotes the prefix as Rust's `{:?}` does: NUL, tab, CR, LF, backslash and quote by their escapes,
    # the other C0 and C1 controls and DEL as `\u{hex}`. Catches an escape written another way.
    var controls = String("u") + chr(0) + "\t\r\\\"" + chr(0x1F) + chr(0x7F) + chr(0x9F) + "\n"
    assert_equal(
        String(_prefix_refusal(controls, "urn:b:")),
        'a URI prefix must be visible ASCII without spaces: "u\\0\\t\\r\\\\\\"\\u{1f}\\u{7f}\\u{9f}\\n"',
    )
    assert_true(_prefix_refusal("urn:a:", "urn:a:") == PrefixError.overlap())
    assert_true(_prefix_refusal("urn:a:", "urn:a:b:") == PrefixError.overlap())
    assert_true(_prefix_refusal("urn:a:b:", "urn:a:") == PrefixError.overlap())
    var fine = SanPrefixes.new("urn:a:", "urn:b:")
    assert_equal(fine.role(), "urn:a:")
    assert_equal(fine.host_role(), "urn:b:")
    assert_equal(String(PrefixError.empty()), "a URI prefix is empty")
    assert_equal(
        String(PrefixError.not_visible("a b")), "a URI prefix must be visible ASCII without spaces: \"a b\""
    )
    assert_equal(
        String(PrefixError.overlap()),
        "the role prefix and the host-role prefix must differ, and neither may start the other",
    )
    assert_equal(PrefixError.empty().kind, PrefixError.EMPTY)
    assert_equal(PrefixError.not_visible("a b").kind, PrefixError.NOT_VISIBLE)
    assert_equal(PrefixError.overlap().kind, PrefixError.OVERLAP)


def test_a_host_role_is_any_well_formed_name() raises:
    # A host role no list names, and one the old reader refused, is an identity, while a malformed one is still refused.
    # Catches the roles being a closed list again.
    var open_names = _strings("cache", "gpu-builder", "gateway")
    for name in open_names:
        var der = _signed(_strings("urn:kbf:role:updater", "urn:kbf:host-role:" + name), _strings("h1"))
        assert_equal(_identity(der).role.as_str(), name)
    var malformed = _strings("Frontend", "a--b", "a-", "1abc", _repeat("a", 33))
    for name in malformed:
        var der = _signed(_strings("urn:kbf:role:updater", "urn:kbf:host-role:" + name), _strings("h1"))
        assert_true(_refused(der) == IdentityError.host_role_name(_strings(name)))


# -- what the Rust tests leave out -------------------------------------------


def test_an_identity_compares_and_writes_by_its_host_and_role() raises:
    # Two identities are equal when the host id and the role are, and each writes both.
    # Catches an identity that compares equal when only one of its parts does.
    var a = Identity(_id("s1"), _role("storage"))
    assert_true(a == Identity(_id("s1"), _role("storage")))
    assert_false(a != Identity(_id("s1"), _role("storage")))
    assert_true(a != Identity(_id("s2"), _role("storage")))
    assert_true(a != Identity(_id("s1"), _role("daemon")))
    assert_true(String(a).startswith("Identity("))
    assert_true("s1" in String(a) and "storage" in String(a))
    assert_equal(String(SanPrefixes.default()), 'SanPrefixes("urn:hostkeeper:role:", "urn:hostkeeper:host-role:")')


def test_an_identity_error_compares_by_kind_and_what_it_names() raises:
    # The refusals differ by kind, by the text of a certificate refusal and by the names they carry, and each kind
    # writes its own text with the names quoted as Rust does.
    # Catches two refusals compared equal when their kinds or names differ.
    var roles = IdentityError.not_an_updater(_strings("a"))
    assert_true(roles == IdentityError.not_an_updater(_strings("a")))
    assert_false(roles != IdentityError.not_an_updater(_strings("a")))
    assert_true(roles != IdentityError.not_an_updater(_strings("b")))
    assert_true(roles != IdentityError.host_role_name(_strings("a")))
    assert_true(roles != IdentityError.host_id(_strings("a")))
    assert_true(IdentityError.not_a_certificate("x") != IdentityError.not_a_certificate("y"))
    assert_equal(String(IdentityError.not_a_certificate("x")), "the client certificate does not parse: x")
    assert_equal(
        String(IdentityError.host_role_name(_strings("a", "b\n"))),
        'the client certificate must name exactly one host role (it names ["a", "b\\n"])',
    )
    assert_equal(
        String(IdentityError.host_id(List[String]())),
        "the client certificate must name exactly one host id (it names [])",
    )
    assert_equal(IdentityError.host_role_name(List[String]()).kind, IdentityError.HOST_ROLE_NAME)
    assert_equal(IdentityError.host_id(List[String]()).kind, IdentityError.HOST_ID)
    assert_equal(IdentityError.not_an_updater(List[String]()).kind, IdentityError.NOT_AN_UPDATER)


def main() raises:
    test_an_updater_certificate_names_its_host_and_its_host_role()
    test_a_certificate_of_another_role_is_no_updater()
    test_an_updater_must_name_exactly_one_well_formed_host_role()
    test_an_updater_must_name_exactly_one_host_id()
    test_bytes_that_are_no_certificate_name_no_one()
    test_the_prefixes_decide_which_certificates_are_read()
    test_each_prefix_reads_only_its_own_uris()
    test_the_default_prefixes_are_the_hostkeeper_namespace()
    test_prefixes_are_refused_when_empty_invisible_or_overlapping()
    test_a_host_role_is_any_well_formed_name()
    test_an_identity_compares_and_writes_by_its_host_and_role()
    test_an_identity_error_compares_by_kind_and_what_it_names()
    print("test_identity: PASS")
