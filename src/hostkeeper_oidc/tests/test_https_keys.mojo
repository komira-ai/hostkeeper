# =============================================================================
# test_https_keys.mojo -- HttpsKeys: the discovery rules and every way of failing to fetch an issuer's keys.
# =============================================================================
#
# The port of the fetch tests of crates/hostkeeper-oidc/src/tests.rs and tests_edges.rs over a scripted
# DocumentGetter (one GET of a URL: the body, or a FetchCause), where the Rust tests ran a fake TLS issuer over
# in-process streams: the issuer match, the same-origin `jwks_uri`, the JWKS that is not UTF-8, the URL that is not
# https, a cause or a timeout carried to the operator's text with the URL asked, and a verifier that finds no keys when
# the discovery document points them off the issuer's origin.
#
# What is not here: the production getter over komira's `http_client` is tested on loopback TLS in the
# implementation step if that package's test fixtures can be reached; the Rust tests of an untrusted certificate and of
# the handshake failures (`an_untrusted_issuer_certificate_yields_no_keys`, the dead and refused dials,
# `the_fake_issuer_and_the_fetch_survive_odd_clients`) belong to that getter, not to the discovery rules.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc import (
    AllowList,
    DiscoveryError,
    DocumentGetter,
    FetchCause,
    FetchError,
    HttpsKeys,
    KeySourceError,
    MAX_DOCUMENT_BYTES,
    Refusal,
    Roots,
    Verified,
    Verifier,
)
from hostkeeper_oidc.testing import SettableClock, SpentInMemory
from hostkeeper_testkit import NOW, TestKey, config_text, good_claims, jwks_of, mint, test_keys

comptime _ISSUER = "https://issuer.test"
comptime _DISCOVERY = "https://issuer.test/.well-known/openid-configuration"
comptime _JWKS_URL = "https://issuer.test/.well-known/jwks"


struct _Docs(DocumentGetter):
    """A getter that serves the documents it is given by URL, fails the URLs it is told to, answers 404 for any other,
    and records every URL it is asked for."""

    var urls: List[String]
    var bodies: List[List[UInt8]]
    var failures: List[Int]
    var details: List[String]
    var asked: List[String]

    def __init__(out self):
        self.urls = List[String]()
        self.bodies = List[List[UInt8]]()
        self.failures = List[Int]()
        self.details = List[String]()
        self.asked = List[String]()

    def serve(mut self, url: String, body: String):
        """`url` answers `body`."""
        self.serve_bytes(url, body.as_bytes())

    def serve_bytes(mut self, url: String, body: Span[UInt8, _]):
        """`url` answers the bytes `body`."""
        self.urls.append(url)
        var copy = List[UInt8]()
        for i in range(len(body)):
            copy.append(body[i])
        self.bodies.append(copy^)
        self.failures.append(-1)
        self.details.append(String())

    def fail(mut self, url: String, kind: Int, detail: String):
        """`url` fails with the cause of `kind` whose text is `detail`."""
        self.urls.append(url)
        self.bodies.append(List[UInt8]())
        self.failures.append(kind)
        self.details.append(detail)

    def get(mut self, url: String) raises FetchCause -> List[UInt8]:
        self.asked.append(url)
        for i in range(len(self.urls)):
            if self.urls[i] == url:
                if self.failures[i] >= 0:
                    raise FetchCause(self.failures[i], self.details[i])
                return self.bodies[i].copy()
        raise FetchCause(FetchCause.STATUS, "status 404 Not Found")


def _discovery_of(issuer: String, jwks_uri: String) raises -> String:
    var doc = JsonValue.empty_object()
    doc.set_member("issuer", JsonValue.from_string(issuer))
    doc.set_member("jwks_uri", JsonValue.from_string(jwks_uri))
    return doc.serialize()


def _key_list(*indices: Int) raises -> List[TestKey]:
    var out = List[TestKey]()
    for index in indices:
        out.append(test_keys()[index].copy())
    return out^


def _good_docs() raises -> _Docs:
    """The documents of the issuer `_ISSUER`: its discovery document and its JWKS of `k1`."""
    var docs = _Docs()
    docs.serve(_DISCOVERY, _discovery_of(_ISSUER, _JWKS_URL))
    docs.serve(_JWKS_URL, jwks_of(_key_list(0)))
    return docs^


def _fetched(mut keys: HttpsKeys[_Docs]) raises -> String:
    """The JWKS text `keys` fetches; raises with the error's text when it is refused."""
    try:
        return keys.jwks()
    except e:
        raise Error(String("refused: ") + String(e))


def _failure(mut keys: HttpsKeys[_Docs]) raises -> FetchError:
    """The error `keys.jwks()` is refused with; raises when it answers."""
    var caught = Optional[FetchError]()
    try:
        _ = keys.jwks()
    except e:
        caught = Optional[FetchError](e)
    if not caught:
        raise Error("the keys were fetched")
    return caught.take()


def _discovery_failure(issuer: String, discovery_body: String) raises -> FetchError:
    """The error of an issuer `issuer` whose discovery document is `discovery_body`."""
    var docs = _Docs()
    docs.serve(issuer + "/.well-known/openid-configuration", discovery_body)
    docs.serve(_JWKS_URL, jwks_of(_key_list(0)))
    var keys = HttpsKeys(issuer, docs^)
    return _failure(keys)


# Proves a source fetches the discovery document and then the `jwks_uri` it names, and answers the JWKS text as it
# was served, asking for nothing else. Catches a source that asks for the JWKS at a path of its own, or twice.
def test_a_good_issuer_gives_its_jwks_through_discovery() raises:
    var keys = HttpsKeys(_ISSUER, _good_docs())
    assert_equal(_fetched(keys), jwks_of(_key_list(0)))
    assert_equal(len(keys.getter.asked), 2)
    assert_equal(keys.getter.asked[0], _DISCOVERY)
    assert_equal(keys.getter.asked[1], _JWKS_URL)
    assert_equal(keys.issuer, _ISSUER)


# Proves an issuer with a port asks for its discovery document at that port and takes a `jwks_uri` on the same
# authority. Catches the port dropped from the URL asked, or from the origin compared.
def test_an_issuer_with_a_port_keeps_its_port() raises:
    var issuer = "https://issuer.test:8443"
    var docs = _Docs()
    docs.serve(issuer + "/.well-known/openid-configuration", _discovery_of(issuer, issuer + "/keys"))
    docs.serve(issuer + "/keys", "{}")
    var keys = HttpsKeys(issuer, docs^)
    assert_equal(_fetched(keys), "{}")
    assert_equal(keys.getter.asked[1], "https://issuer.test:8443/keys")


# Proves a plain-http issuer is never fetched: the error names the discovery URL, its cause is `not https`, and the
# getter is not asked. Catches a plain-http issuer fetched.
def test_an_issuer_that_is_not_https_is_not_fetched() raises:
    var docs = _Docs()
    var keys = HttpsKeys("http://issuer.test", docs^)
    var why = _failure(keys)
    assert_equal(why.kind, FetchError.FAILED)
    assert_equal(why.cause.kind, FetchCause.NOT_HTTPS)
    assert_equal(String(why), "http://issuer.test/.well-known/openid-configuration: not https")
    assert_equal(len(keys.getter.asked), 0)


# Proves every cause of a failed request is carried to the operator's text with the URL asked: a refused connection, a
# failed handshake, a name TLS cannot verify, a bad status, a body over the limit. Catches an error that drops the URL
# or its cause from the operator's text.
def test_a_failed_request_names_its_url_and_its_cause() raises:
    var causes: List[Int] = [
        FetchCause.CONNECT, FetchCause.TLS, FetchCause.SERVER_NAME, FetchCause.STATUS, FetchCause.BODY, FetchCause.HTTP
    ]
    var texts: List[String] = [
        "connection refused",
        "broken pipe",
        "invalid dns name",
        "status 503 Service Unavailable",
        "length limit exceeded",
        "connection closed before message completed",
    ]
    for i in range(len(causes)):
        var docs = _Docs()
        docs.fail(_DISCOVERY, causes[i], texts[i])
        var keys = HttpsKeys(_ISSUER, docs^)
        var why = _failure(keys)
        assert_equal(why.kind, FetchError.FAILED)
        assert_equal(why.url, _DISCOVERY)
        assert_equal(why.cause.kind, causes[i])
        assert_equal(String(why), String(_DISCOVERY) + ": " + texts[i])


# Proves a request that is not answered in time is `timed out`, naming the URL that was asked: the discovery document
# and then the JWKS. Catches a timeout reported as another cause, or without the URL.
def test_a_request_that_is_not_answered_in_time_is_timed_out() raises:
    var docs = _Docs()
    docs.fail(_DISCOVERY, FetchCause.TIMED_OUT, "")
    var keys = HttpsKeys(_ISSUER, docs^)
    var why = _failure(keys)
    assert_equal(why.kind, FetchError.TIMED_OUT)
    assert_equal(String(why), String(_DISCOVERY) + ": timed out")
    var later = _Docs()
    later.serve(_DISCOVERY, _discovery_of(_ISSUER, _JWKS_URL))
    later.fail(_JWKS_URL, FetchCause.TIMED_OUT, "")
    var second = HttpsKeys(_ISSUER, later^)
    var again = _failure(second)
    assert_equal(again.kind, FetchError.TIMED_OUT)
    assert_equal(String(again), String(_JWKS_URL) + ": timed out")


# Proves a JWKS request that fails after a good discovery is an error naming the JWKS URL (a path the issuer does not
# serve is a 404, which is an error, not keys). Catches a status that is not a success read as an empty answer.
def test_a_jwks_that_cannot_be_fetched_is_an_error_naming_its_url() raises:
    var docs = _Docs()
    docs.serve(_DISCOVERY, _discovery_of(_ISSUER, _ISSUER + "/nope"))
    var keys = HttpsKeys(_ISSUER, docs^)
    var why = _failure(keys)
    assert_equal(why.kind, FetchError.FAILED)
    assert_equal(String(why), "https://issuer.test/nope: status 404 Not Found")


# Proves a JWKS that is not UTF-8 is refused, naming the JWKS URL. Catches the bytes of a JWKS read as text without
# a check, which would hand a lossy document to the key parser.
def test_a_jwks_that_is_not_utf8_is_refused() raises:
    var docs = _Docs()
    docs.serve(_DISCOVERY, _discovery_of(_ISSUER, _JWKS_URL))
    var not_utf8: List[UInt8] = [0x7B, 0xFF, 0x7D]
    docs.serve_bytes(_JWKS_URL, not_utf8)
    var keys = HttpsKeys(_ISSUER, docs^)
    var why = _failure(keys)
    assert_equal(why.kind, FetchError.NOT_UTF8)
    assert_equal(why.url, _JWKS_URL)
    assert_true(String(why).startswith(String(_JWKS_URL) + ": "))


# Proves a discovery document that is not JSON is refused with its reason named after the URL. Catches a document
# that is not JSON taken for an empty one.
def test_a_discovery_document_that_is_not_json_is_refused() raises:
    var why = _discovery_failure(_ISSUER, "nonsense")
    assert_equal(why.kind, FetchError.DISCOVERY)
    assert_equal(why.reason.kind, DiscoveryError.NOT_JSON)
    assert_true(String(why).startswith(String(_DISCOVERY) + ": "))


# Proves a discovery document that is the issuer's own is read and one that is another issuer's is refused with
# `its issuer is not <issuer>`: another issuer's name, no issuer, an issuer that is not text, a document that is not an
# object. Catches the issuer comparison removed, or a document of a shape the issuer never serves read as its own.
def test_a_discovery_document_of_another_issuer_is_refused() raises:
    var other = _discovery_failure(_ISSUER, _discovery_of("https://other.example", _JWKS_URL))
    assert_equal(other.kind, FetchError.DISCOVERY)
    assert_equal(other.reason.kind, DiscoveryError.OTHER_ISSUER)
    assert_equal(String(other), String(_DISCOVERY) + ": its issuer is not https://issuer.test")
    var bare = _discovery_failure(_ISSUER, '{"jwks_uri": "https://issuer.test/.well-known/jwks"}')
    assert_equal(bare.reason.kind, DiscoveryError.OTHER_ISSUER)
    var number = _discovery_failure(_ISSUER, '{"issuer": 7, "jwks_uri": "https://issuer.test/.well-known/jwks"}')
    assert_equal(number.reason.kind, DiscoveryError.OTHER_ISSUER)
    var array = _discovery_failure(_ISSUER, "[]")
    assert_equal(array.reason.kind, DiscoveryError.OTHER_ISSUER)
    var slash = _discovery_failure(_ISSUER, _discovery_of(String(_ISSUER) + "/", _JWKS_URL))
    assert_equal(slash.reason.kind, DiscoveryError.OTHER_ISSUER)


# Proves a discovery document with no usable `jwks_uri` is refused as `no jwks_uri`: the key absent, or not text.
# Catches an absent `jwks_uri` read as the issuer's default path.
def test_a_discovery_document_without_a_jwks_uri_is_refused() raises:
    var absent = _discovery_failure(_ISSUER, '{"issuer": "https://issuer.test"}')
    assert_equal(absent.reason.kind, DiscoveryError.NO_JWKS_URI)
    assert_equal(String(absent), String(_DISCOVERY) + ": no jwks_uri")
    var number = _discovery_failure(_ISSUER, '{"issuer": "https://issuer.test", "jwks_uri": 7}')
    assert_equal(number.reason.kind, DiscoveryError.NO_JWKS_URI)


# Proves a `jwks_uri` must be on the issuer's own origin (scheme and authority): another host, another port, another
# scheme, and a relative reference are each `jwks_uri is not on the issuer's origin`. Catches the origin comparison
# removed or loosened to the host, which would send the verifier's key fetch to a host the issuer does not control.
def test_a_jwks_uri_off_the_issuers_origin_is_refused() raises:
    var off: List[String] = [
        "https://elsewhere.example/.well-known/jwks",
        "https://issuer.test:8443/.well-known/jwks",
        "http://issuer.test/.well-known/jwks",
        "/.well-known/jwks",
        "",
    ]
    for i in range(len(off)):
        var why = _discovery_failure(_ISSUER, _discovery_of(_ISSUER, off[i]))
        assert_equal(why.kind, FetchError.DISCOVERY)
        assert_equal(why.reason.kind, DiscoveryError.OFF_ORIGIN)
        assert_equal(String(why), String(_DISCOVERY) + ": jwks_uri is not on the issuer's origin")


# Proves a `jwks_uri` on the issuer's origin may be at any path: a nested one with a query. Catches an origin check
# that also compares the path.
def test_a_jwks_uri_on_the_origin_may_have_any_path() raises:
    var uri = "https://issuer.test/a/b/keys?x=1"
    var docs = _Docs()
    docs.serve(_DISCOVERY, _discovery_of(_ISSUER, uri))
    docs.serve(uri, '{"keys":[]}')
    var keys = HttpsKeys(_ISSUER, docs^)
    assert_equal(_fetched(keys), '{"keys":[]}')


comptime _V = Verifier[HttpsKeys[_Docs], SpentInMemory, SettableClock]


def _accepted(mut v: _V, token: String) raises -> Verified:
    try:
        return v.verify(token)
    except e:
        raise Error(String("refused: ") + String(e))


def _verifier_over(var docs: _Docs) raises -> _V:
    return _V(
        AllowList.parse(config_text(_ISSUER)),
        HttpsKeys(_ISSUER, docs^),
        30,
        SettableClock(NOW),
        SpentInMemory(),
    )


# Proves a verifier over an HttpsKeys takes its keys through discovery: the token of the key the JWKS publishes is
# accepted. Catches an HttpsKeys that does not conform to the KeySource the verifier reads its keys from.
def test_a_verifier_takes_its_keys_through_discovery() raises:
    var v = _verifier_over(_good_docs())
    var who = _accepted(v, mint(test_keys()[0], good_claims(_ISSUER)))
    assert_equal(who.repository_id, "4242")
    assert_equal(len(v.cache.source.getter.asked), 2)


# Proves a discovery document that points the keys at another host yields no keys, even when that host serves the right
# keys: the verifier answers `keys_unavailable`, and the other host is never asked. Catches the origin comparison
# removed (the token then verifies against the other host's keys).
def test_a_jwks_uri_off_the_issuers_origin_is_not_followed() raises:
    var docs = _Docs()
    docs.serve(_DISCOVERY, _discovery_of(_ISSUER, "https://elsewhere.test/.well-known/jwks"))
    docs.serve("https://elsewhere.test/.well-known/jwks", jwks_of(_key_list(0)))
    docs.serve(_JWKS_URL, jwks_of(_key_list(1)))
    var v = _verifier_over(docs^)
    var token = mint(test_keys()[0], good_claims(_ISSUER))
    var caught = Optional[Refusal]()
    try:
        _ = v.verify(token)
    except e:
        caught = Optional[Refusal](e)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, Refusal.KEYS_UNAVAILABLE)
    assert_equal(caught.value().name(), "keys_unavailable")
    assert_equal(len(v.cache.source.getter.asked), 1)
    assert_equal(v.cache.source.getter.asked[0], _DISCOVERY)


# Proves the texts of the errors that no scripted getter reaches: a source with no roots to trust and one whose TLS
# configuration is refused, the fetch limit, and the constructors of Roots. Catches an operator's text changed from the
# Rust crate's.
def test_the_source_errors_and_roots_read_as_the_rust_crate_does() raises:
    assert_equal(
        String(KeySourceError(KeySourceError.NO_ROOTS, "")),
        "no trusted root certificates for fetching the issuer's keys",
    )
    assert_equal(
        String(KeySourceError(KeySourceError.TLS, "no cipher suites")),
        "the TLS client configuration: no cipher suites",
    )
    assert_equal(MAX_DOCUMENT_BYTES, 262144)
    assert_true(Roots.system().is_system)
    var given = Roots.given("roots.pem")
    assert_false(given.is_system)
    assert_equal(given.pem_path, "roots.pem")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
