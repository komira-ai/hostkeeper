# =============================================================================
# keys.mojo -- the issuer's signing keys: a JWKS, kept in memory.
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/keys.rs. A key is looked up by `kid`. An unknown `kid` makes one refetch, at
# most once per refetch interval, and is then refused. A failed fetch with keys already held keeps verifying with them;
# a failed first fetch fails closed. A key set older than `MAX_KEY_AGE_SECS` is fetched again, so a key the issuer has
# withdrawn is refused within that long (and within the refetch interval after it), whether or not a token with an
# unknown `kid` ever comes.
#
# The Rust cache was shared by concurrent tasks and never held its lock across a fetch. This one is synchronous: its
# `key` takes `mut self`, and whoever shares a verifier across threads serializes the calls (step H11), so there is no
# second caller to leave waiting and no lock. The Rust warning logged when a fetch fails is not written: the failure
# leaves the keys held as they were, and a caller that wants it logged wraps its `KeySource`.
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_oidc.fetch_error import FetchError
from hostkeeper_oidc.jwt import jwk_integer
from hostkeeper_oidc.refusal import Refusal

comptime MAX_KEY_AGE_SECS: UInt64 = 3600
"""How long a fetched key set is trusted without being fetched again."""


trait KeySource(Movable, Deinitable):
    """Where the keys come from. The production source is `HttpsKeys`."""

    def jwks(mut self) raises FetchError -> String:
        """The issuer's JWKS document (JSON text)."""
        ...


struct RsaKey(Copyable, Movable):
    """An RSA public key: its name, modulus and exponent, big-endian."""

    var kid: String
    """The key's name."""
    var n: List[UInt8]
    """The modulus."""
    var e: List[UInt8]
    """The exponent."""

    def __init__(out self, var kid: String, var n: List[UInt8], var e: List[UInt8]):
        self.kid = kid^
        self.n = n^
        self.e = e^


struct JwksError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why a JWKS document is refused."""

    comptime NOT_JSON: Int = 0
    """The text is not a JWKS: not JSON, or not the shape of one; `detail` says what."""
    comptime NO_SIGNING_KEY: Int = 1
    """The document holds no RS256 signing key."""

    var kind: Int
    """`NOT_JSON` or `NO_SIGNING_KEY`."""
    var detail: String
    """What is wrong with the shape (NOT_JSON)."""

    def __init__(out self, kind: Int, detail: String = ""):
        self.kind = kind
        self.detail = detail

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        if self.kind == Self.NOT_JSON:
            writer.write("not a JWKS: ", self.detail)
        else:
            writer.write("the JWKS holds no RS256 signing key")


def _member(key: JsonValue, name: String) raises -> Optional[String]:
    """The string member `name` of the JWK `key`; absent or null is nothing; any other type is an error."""
    if not key.has(name):
        return None
    var value = key.get(name)
    if value.is_null():
        return None
    if not value.is_string():
        raise Error(String("invalid type for `", name, "`, expected a string"))
    return Optional[String](value.as_string())


def _insert(mut keys: List[RsaKey], var key: RsaKey):
    """`key` among `keys`, which are in `kid` order: in the place of the key of its name, if there is one."""
    var at = 0
    while at < len(keys) and keys[at].kid < key.kid:
        at += 1
    if at < len(keys) and keys[at].kid == key.kid:
        keys[at] = key^
    else:
        keys.insert(at, key^)


def _take_jwk(mut keys: List[RsaKey], jwk: JsonValue) raises:
    """The key `jwk` among `keys` if it is an RSA signature key for RS256 with a `kid`, `n` and `e`; skipped otherwise.
    An error when it is not the shape of a JWK."""
    var kty = _member(jwk, "kty")
    if not kty:
        raise Error("missing field `kty`")
    var kid = _member(jwk, "kid")
    var usage = _member(jwk, "use")
    var alg = _member(jwk, "alg")
    var n = _member(jwk, "n")
    var e = _member(jwk, "e")
    if kty.value() != "RSA" or not kid:
        return
    if Bool(usage) and usage.value() != "sig":
        return
    if Bool(alg) and alg.value() != "RS256":
        return
    if not n or not e:
        return
    var n_bytes = jwk_integer(n.value())
    var e_bytes = jwk_integer(e.value())
    if not n_bytes or not e_bytes:
        return
    _insert(keys, RsaKey(kid.take(), n_bytes.take(), e_bytes.take()))


def parse_jwks(text: String) raises JwksError -> List[RsaKey]:
    """The usable keys of a JWKS document, in `kid` order (a repeated `kid` keeps the later key). A key that is not an
    RSA signature key for RS256, or has no `kid`, is skipped; a document with none is an error."""
    var keys = List[RsaKey]()
    var problem = String()
    try:
        var doc = parse_json_value(text)
        if not doc.is_object() or not doc.has("keys"):
            problem = "missing field `keys`"
        else:
            var list = doc.get("keys")
            if not list.is_array():
                problem = "invalid type for `keys`, expected a sequence"
            else:
                for i in range(list.array_len()):
                    _take_jwk(keys, list.element_at(i))
    except e:
        problem = String(e)
    if problem.byte_length() > 0:
        raise JwksError(JwksError.NOT_JSON, problem)
    if len(keys) == 0:
        raise JwksError(JwksError.NO_SIGNING_KEY)
    return keys^


struct KeyCache[K: KeySource](Movable, Deinitable):
    """The keys held and the rule for fetching more.

    A fetch is made when a `kid` is unknown or the key set is older than `MAX_KEY_AGE_SECS`, and never more than once
    per refetch interval. A failed fetch keeps the keys already held (the issuer being down is not a reason to refuse
    every deploy; a withdrawn key is then trusted until a fetch succeeds); a failed first fetch fails closed."""

    var source: Self.K
    """Where the keys come from."""
    var refetch_interval_secs: UInt64
    """The least time between two fetches."""
    var keys: List[RsaKey]
    """The keys of the last fetch that gave any."""
    var fetched_at: Optional[UInt64]
    """Unix seconds of the last fetch that gave keys, if any."""
    var last_attempt: Optional[UInt64]
    """Unix seconds of the last fetch attempt (a failed one counts), if any."""

    def __init__(out self, var source: Self.K, refetch_interval_secs: UInt64):
        """A cache over `source` that refetches at most once per `refetch_interval_secs`."""
        self.source = source^
        self.refetch_interval_secs = refetch_interval_secs
        self.keys = List[RsaKey]()
        self.fetched_at = None
        self.last_attempt = None

    def _held(self, kid: String) -> Optional[RsaKey]:
        """The held key `kid` names, whatever the age of the set."""
        for i in range(len(self.keys)):
            if self.keys[i].kid == kid:
                return Optional[RsaKey](self.keys[i].copy())
        return None

    def _fresh(self, kid: String, now: UInt64) -> Optional[RsaKey]:
        """The key `kid` names if it is held and the set it is in is not too old."""
        if not self.fetched_at:
            return None
        var fetched = self.fetched_at.value()
        if now >= fetched and now - fetched >= MAX_KEY_AGE_SECS:
            return None
        return self._held(kid)

    def _due(self, now: UInt64) -> Bool:
        """Whether the interval since the last attempt allows another."""
        if not self.last_attempt:
            return True
        var at = self.last_attempt.value()
        # A clock that went back reads as no time since the attempt, as Rust's `saturating_sub`.
        var since = now - at if now >= at else UInt64(0)
        return since >= self.refetch_interval_secs

    def _refresh(mut self) raises -> List[RsaKey]:
        """One fetch of the source and the keys it gives."""
        var text = String()
        try:
            text = self.source.jwks()
        except e:
            raise Error(String(e))
        try:
            return parse_jwks(text)
        except e:
            raise Error(String(e))

    def key(mut self, kid: String, now: UInt64) raises Refusal -> RsaKey:
        """The key `kid` names, fetching if it is unknown or the set is old and the interval allows."""
        var fresh = self._fresh(kid, now)
        if fresh:
            return fresh.take()
        if self._due(now):
            self.last_attempt = Optional[UInt64](now)
            try:
                self.keys = self._refresh()
                self.fetched_at = Optional[UInt64](now)
            except:
                pass
        if len(self.keys) == 0:
            raise Refusal(Refusal.KEYS_UNAVAILABLE)
        var held = self._held(kid)
        if not held:
            raise Refusal(Refusal.UNKNOWN_KEY)
        return held.take()
