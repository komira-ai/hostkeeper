# =============================================================================
# https.mojo -- the production key source: the issuer's discovery document, then the `jwks_uri` it names.
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/https.rs. `HttpsKeys` asks its `DocumentGetter` (one GET of a URL: the body, or
# a `FetchCause`) for the issuer's discovery document, checks that it is the issuer's own and that its `jwks_uri` is on
# the issuer's own origin (scheme and authority), and asks for that. A URL that is not `https://` is never asked for. The
# getter of production is `TlsDocumentGetter` (tls_getter.mojo, over komira's `http_client`); the tests script one.
# =============================================================================

from json import JsonValue, parse_json_bytes

from hostkeeper_oidc.fetch_error import DiscoveryError, FetchCause, FetchError
from hostkeeper_oidc.keys import KeySource

comptime MAX_DOCUMENT_BYTES: Int = 256 * 1024
"""The most a discovery document or a JWKS may be."""


struct Roots(Copyable, ImplicitlyCopyable, Movable):
    """The roots an issuer's certificate chains to."""

    var is_system: Bool
    """Komira's bundled public roots (the Rust `Roots::System`, the host's system store, is komira's bundle here: the
    host's own trust store is never read)."""
    var pem_path: String
    """The PEM file of the roots when `is_system` is false (the Rust `Roots::Given`)."""

    def __init__(out self, is_system: Bool, pem_path: String):
        self.is_system = is_system
        self.pem_path = pem_path

    @staticmethod
    def system() -> Self:
        """Komira's bundled public roots."""
        return Self(True, String())

    @staticmethod
    def given(pem_path: String) -> Self:
        """Exactly the certificates of the PEM file at `pem_path`."""
        return Self(False, pem_path)


struct KeySourceError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why an `HttpsKeys` could not be made."""

    comptime NO_ROOTS: Int = 0
    """The roots hold no usable certificate."""
    comptime TLS: Int = 1
    """The TLS client configuration is refused; `detail` says why."""

    var kind: Int
    """`NO_ROOTS` or `TLS`."""
    var detail: String
    """Why (TLS)."""

    def __init__(out self, kind: Int, detail: String):
        self.kind = kind
        self.detail = detail

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        if self.kind == Self.NO_ROOTS:
            writer.write("no trusted root certificates for fetching the issuer's keys")
        else:
            writer.write("the TLS client configuration: ", self.detail)


trait DocumentGetter(Movable, Deinitable):
    """One GET of a URL: the seam `HttpsKeys` fetches through."""

    def get(mut self, url: String) raises FetchCause -> List[UInt8]:
        """The body of `url`, or why it could not be had. Raises `FetchCause.TIMED_OUT` when it is not answered in time."""
        ...


def _origin_end(url: String) -> Int:
    """The byte where the authority of `url` ends (at its first `/`, `?` or `#`, or the end), or -1 with no authority."""
    var at = url.find("://").or_else(-1)
    if at < 0:
        return -1
    var bytes = url.as_bytes()
    var end = at + 3
    while end < len(bytes) and bytes[end] != 47 and bytes[end] != 63 and bytes[end] != 35:
        end += 1
    if end == at + 3:
        return -1
    return end


def _origin(url: String) -> Optional[String]:
    """The scheme and authority of `url`, if it has both."""
    var at = url.find("://").or_else(-1)
    var end = _origin_end(url)
    if at <= 0 or end < 0:
        return None
    return Optional[String](String(url[byte=0:at]).lower() + String(url[byte=at:end]))


def utf8_problem(bytes: List[UInt8]) -> Optional[String]:
    """Where `bytes` stop being UTF-8, in Rust's words (`Utf8Error`'s Display), or nothing when they are."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            i += 1
            continue
        var width = 0
        var low = 0x80
        var high = 0xBF
        if lead >= 0xC2 and lead <= 0xDF:
            width = 2
        elif lead >= 0xE0 and lead <= 0xEF:
            width = 3
            if lead == 0xE0:
                low = 0xA0
            if lead == 0xED:
                high = 0x9F
        elif lead >= 0xF0 and lead <= 0xF4:
            width = 4
            if lead == 0xF0:
                low = 0x90
            if lead == 0xF4:
                high = 0x8F
        else:
            return Optional[String](String("invalid utf-8 sequence of 1 bytes from index ", i))
        for k in range(1, width):
            if i + k >= n:
                return Optional[String](String("incomplete utf-8 byte sequence from index ", i))
            var c = Int(bytes[i + k])
            if c < (low if k == 1 else 0x80) or c > (high if k == 1 else 0xBF):
                return Optional[String](String("invalid utf-8 sequence of ", k, " bytes from index ", i))
        i += width
    return None


struct HttpsKeys[G: DocumentGetter](KeySource, Movable, Deinitable):
    """Fetches an issuer's keys over HTTPS through a `DocumentGetter`."""

    var issuer: String
    """The issuer (an `https://` URL)."""
    var getter: Self.G
    """What asks for a document."""

    def __init__(out self, issuer: String, var getter: Self.G):
        """A source for `issuer` that asks `getter` for its documents."""
        self.issuer = issuer
        self.getter = getter^

    def _get(mut self, url: String) raises FetchError -> List[UInt8]:
        """The body of `url`, never asked for unless it is `https://`."""
        var scheme_end = url.find("://").or_else(-1)
        if scheme_end < 0 or String(url[byte=0:scheme_end]).lower() != "https":
            raise FetchError.failed(url, FetchCause(FetchCause.NOT_HTTPS))
        try:
            return self.getter.get(url)
        except cause:
            if cause.kind == FetchCause.TIMED_OUT:
                raise FetchError.timed_out(url)
            raise FetchError.failed(url, cause)

    def _jwks_uri(self, doc: List[UInt8]) raises DiscoveryError -> String:
        """The `jwks_uri` of the discovery document `doc`, if the document is the issuer's own and the URI is on the
        issuer's origin."""
        var parsed = Optional[JsonValue]()
        var why = String()
        try:
            parsed = Optional[JsonValue](parse_json_bytes(doc))
        except e:
            why = String(e)
        if not parsed:
            raise DiscoveryError(DiscoveryError.NOT_JSON, why)
        var issuer = Optional[String]()
        var jwks_uri = Optional[String]()
        try:
            var field = parsed.value().get("issuer")
            if field.is_string():
                issuer = Optional[String](field.as_string())
        except:
            pass
        try:
            var field = parsed.value().get("jwks_uri")
            if field.is_string():
                jwks_uri = Optional[String](field.as_string())
        except:
            pass
        if not issuer or issuer.value() != self.issuer:
            raise DiscoveryError(DiscoveryError.OTHER_ISSUER, self.issuer)
        if not jwks_uri:
            raise DiscoveryError(DiscoveryError.NO_JWKS_URI)
        var uri_origin = _origin(jwks_uri.value())
        var own_origin = _origin(self.issuer)
        if not uri_origin or not own_origin or uri_origin.value() != own_origin.value():
            raise DiscoveryError(DiscoveryError.OFF_ORIGIN)
        return jwks_uri.take()

    def jwks(mut self) raises FetchError -> String:
        """The issuer's JWKS text: its discovery document, then the `jwks_uri` it names."""
        var discovery = self.issuer + "/.well-known/openid-configuration"
        var doc = self._get(discovery)
        var uri = String()
        try:
            uri = self._jwks_uri(doc)
        except reason:
            raise FetchError.discovery(discovery, reason)
        var body = self._get(uri)
        var problem = utf8_problem(body)
        if problem:
            raise FetchError.not_utf8(uri, problem.take())
        return String(unsafe_from_utf8=Span(body))
