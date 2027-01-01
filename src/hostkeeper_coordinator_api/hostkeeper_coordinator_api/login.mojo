# =============================================================================
# login.mojo -- the operator's sign-in: the rules by which a request is a session's, and the checks made before a hash.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/login.rs (`Held`, `held`, `cookie_in`, `authority`, `same_origin`, `says_json`,
# `session_request_ok`, `Login::verify`, `Login::change`, `Change`) and of `LoginLimiter::admit` of session.rs. A cookie is ambient
# authority: a browser attaches it to a request a hostile page caused. So a request with an `Authorization` header is a bearer's and
# its cookie is never read, and a request with a cookie and no `Authorization` header is a session's, accepted only when `X-HK-CSRF` is
# the session's token, the `Origin` (when there is one) is the listener's own, `Sec-Fetch-Site` (when there is one) is `same-origin`
# and the body says it is JSON.
#
# Differences from the Rust:
#   * There is no `Login` struct: its state is `Api.sessions`, `Api.limiter`, `Api.slots`, `Api.passwords`, `Api.random`, and the
#     operations are the functions below over `Api`. `max_hashes` is the size of `Api.slots` and `temporary_secs` is
#     `Api.config.temporary_secs`.
#   * A request carries no URI, so the authority is the `Host` header alone (the Rust falls back to the authority of an HTTP/2 target).
#   * Hashing runs inline behind the hash slot (no blocking task): `verify` and `change` return when the hash is made.
#   * A header value that is not visible ASCII is no header value for the cookie, host, origin and content-type rules, as `to_str()` of
#     the Rust is.
#   * A new password that normalises past komira's 1024 bytes cannot be hashed: `change` answers `Change.FAILED` (the Rust hashes it).
#   * The `cfg(test)` closures `when_hashed` and `when_checked` are the `LoginHooks` of login_routes.mojo.
#   * The cookie header is also split on `,`, as komira folds repeated `Cookie` headers with a comma (docs of this package, decision 9).
# =============================================================================

"""What this file holds: the rules by which a request is a session's, the CSRF gate, the password checks and the hash admission."""

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.limits import COOKIE_NAME, CSRF_HEADER
from hostkeeper_coordinator_api.login_limiter import LimiterRefused
from hostkeeper_coordinator_api.passwords import HashSlot, PolicyError, StoredHash, Verdict
from hostkeeper_coordinator_api.sessions import SessionView
from hostkeeper_coordinator_api.types import ApiRequest, ascii_lower

comptime MAX_ID_BYTES: Int = 128
"""The most bytes of a session id a request is read for: a longer value is no session's."""

comptime MAX_PASSWORD_BYTES: Int = 256
"""The most bytes of a password a login or a change reads (the policy's own limit)."""


struct Change(Copyable, Movable):
    """What the checks of a password change found."""

    comptime WRONG = 0
    """The current password is not the one held."""
    comptime POLICY = 1
    """The new password breaks the policy: `policy` says which rule."""
    comptime HASH = 2
    """The new password's hash: `hash`."""
    comptime FAILED = 3
    """The hash could not be made."""

    var kind: Int
    var policy: Optional[PolicyError]
    """The rule broken, for `POLICY`."""
    var hash: String
    """The PHC text of the new hash, for `HASH`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.policy = Optional[PolicyError]()
        self.hash = String()

    @staticmethod
    def broken(why: PolicyError) -> Self:
        """A change whose new password breaks the rule `why`."""
        var out = Self(Self.POLICY)
        out.policy = Optional[PolicyError](why.copy())
        return out^

    @staticmethod
    def hashed(hash: String) -> Self:
        """A change whose new password hashes to `hash`."""
        var out = Self(Self.HASH)
        out.hash = hash.copy()
        return out^


struct Held(Copyable, Movable):
    """A live session a request named."""

    var id: String
    """The cookie's value, which names the session in the table."""
    var view: SessionView
    """What the session says about itself."""

    def __init__(out self, var id: String, var view: SessionView):
        self.id = id^
        self.view = view^


def _is_visible(text: String) -> Bool:
    """Whether every byte of `text` is visible ASCII, a space or a tab (what `HeaderValue::to_str` accepts)."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c == 9:
            continue
        if c < 32 or c > 126:
            return False
    return True


def _is_space(c: UInt8) -> Bool:
    """Whether `c` is ASCII white space."""
    return c == 32 or (c >= 9 and c <= 13)


def _slice(text: String, start: Int, end: Int) -> String:
    """The bytes `start` up to `end` of `text`, which holds ASCII at the ends (so the cut is at a character)."""
    return String(unsafe_from_utf8=text.as_bytes()[start:end])


def _trim(text: String) -> String:
    """`text` without the ASCII white space at either end."""
    var bytes = text.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and _is_space(bytes[start]):
        start += 1
    while end > start and _is_space(bytes[end - 1]):
        end -= 1
    return _slice(text, start, end)


def _value_of(request: ApiRequest, name: String) -> Optional[String]:
    """The first header `name` of `request` whose value is visible ASCII."""
    var found = request.header(name)
    if found:
        if _is_visible(found.value()):
            return found
    return Optional[String]()


def _pieces(line: String) -> List[String]:
    """The parts of a `Cookie` header line between `;` and `,`."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == 59 or bytes[i] == 44:
            out.append(_slice(line, start, i))
            start = i + 1
    out.append(_slice(line, start, len(bytes)))
    return out^


def cookie_in(request: ApiRequest) -> Optional[String]:
    """The value of the session cookie among the `Cookie` headers of `request`: the first cookie of that name, if its value is 1 to
    128 bytes. A cookie of another name, with the name as a prefix or a suffix, names none."""
    var lines = request.headers_named("cookie")
    var want = String(COOKIE_NAME)
    for i in range(len(lines)):
        if not _is_visible(lines[i]):
            continue
        var pieces = _pieces(lines[i])
        for j in range(len(pieces)):
            var pair = _trim(pieces[j])
            var bytes = pair.as_bytes()
            var cut = -1
            for k in range(len(bytes)):
                if bytes[k] == 61:
                    cut = k
                    break
            if cut < 0:
                continue
            if _slice(pair, 0, cut) != want:
                continue
            var value = _slice(pair, cut + 1, len(bytes))
            var size = len(value.as_bytes())
            if size == 0 or size > MAX_ID_BYTES:
                return Optional[String]()
            return Optional[String](value^)
    return Optional[String]()


def held[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> Optional[Held]:
    """The live session the cookie of `request` names, its idle deadline pushed out. None for a request with an `Authorization` header
    (a bearer's: the cookie is not read), no cookie, or a cookie that names no live session. Time is the wall clock."""
    if request.header("authorization"):
        return Optional[Held]()
    var id = cookie_in(request)
    if not id:
        return Optional[Held]()
    var now = api.unix_now()
    var view = api.sessions.find(id.value(), now)
    if not view:
        return Optional[Held]()
    return Optional[Held](Held(id.value().copy(), view.take()))


def session_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> Optional[SessionView]:
    """What the live session of `request` says (`held` without the cookie's value)."""
    var found = held(api, request)
    if not found:
        return Optional[SessionView]()
    return Optional[SessionView](found.value().view.copy())


def authority(request: ApiRequest) -> Optional[String]:
    """The authority the request was made to: its `Host` header (a request carries no target to fall back on)."""
    return _value_of(request, "host")


def same_origin(request: ApiRequest, authority: Optional[String]) -> Bool:
    """Whether the request comes from the listener's own origin, as far as it says: an `Origin` header, when there is one, is `https://`
    and the authority asked (in any case), and `Sec-Fetch-Site`, when there is one, is `same-origin`."""
    var origin = request.header("origin")
    if origin:
        if not authority:
            return False
        if not _is_visible(origin.value()):
            return False
        if ascii_lower(origin.value()) != ascii_lower(String("https://", authority.value())):
            return False
    var site = request.header("sec-fetch-site")
    if site:
        if site.value() != "same-origin":
            return False
    return True


def says_json(request: ApiRequest) -> Bool:
    """Whether the body of `request` says it is JSON: the media type `application/json`, in any case, with any parameters."""
    var kind = _value_of(request, "content-type")
    if not kind:
        return False
    var text = kind.value().copy()
    var bytes = text.as_bytes()
    var end = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == 59:
            end = i
            break
    return ascii_lower(_trim(_slice(text, 0, end))) == "application/json"


def session_request_ok(request: ApiRequest, csrf: String) -> Bool:
    """Whether a `POST` of the session whose CSRF token is `csrf` is accepted: its `X-HK-CSRF` header is the token (compared whole, in
    constant time), the origin is the listener's own and the body says it is JSON. Each failure is a 403 `csrf`."""
    var presented = request.header(String(CSRF_HEADER))
    if not presented:
        return False
    var session = SessionView(String(), csrf, False, Optional[UInt64]())
    if not session.csrf_matches(presented.value()):
        return False
    return same_origin(request, authority(request)) and says_json(request)


def admit[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], username: String) raises LimiterRefused -> HashSlot:
    """A hash slot for `username`'s password check. A locked name is `LOCKED` and takes no slot; with none free the answer is `BUSY`;
    both are told as 429 `try_later` and start no hash. The slot is given back when it is released or dropped."""
    var now = api.unix_now()
    if api.limiter.locked(username, now):
        raise LimiterRefused(LimiterRefused.LOCKED)
    var slot = api.slots.try_acquire()
    if not slot:
        raise LimiterRefused(LimiterRefused.BUSY)
    return slot.take()


def verify[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], password: String, stored: Optional[StoredHash]) -> Verdict:
    """Whether `password` is the one `stored` holds; with no stored hash (no such user, a disabled one, a void credential) one verify
    against the fixed hash that no password matches, so the time does not say which, and the answer is `WRONG`."""
    if stored:
        return api.passwords.verify(password, stored.value())
    return api.passwords.verify(password, api.passwords.dummy.copy())


def change[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], user: String, current: String, new: String, stored: String) -> Change:
    """The checks of a password change, in order: `current` is the password `stored` holds, `new` is allowed for `user` by the policy
    (and is not `current`), and then the hash of `new`."""
    var verdict = api.passwords.verify(current, StoredHash(stored))
    if verdict.kind == Verdict.WRONG:
        return Change(Change.WRONG)
    try:
        api.passwords.check_policy(new, user, Optional[String](current.copy()))
    except why:
        return Change.broken(why)
    try:
        var hash = api.passwords.hash(new)
        return Change.hashed(hash.as_str())
    except:
        return Change(Change.FAILED)
