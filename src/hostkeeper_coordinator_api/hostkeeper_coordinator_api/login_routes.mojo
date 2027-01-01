# =============================================================================
# login_routes.mojo -- the four sign-in routes of the private surface: login, logout, session and password.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/login_routes.rs: `POST /v1/login`, `POST /v1/logout`, `GET /v1/session` and
# `POST /v1/password`. Every answer carries `Cache-Control: no-store`. An error is `{"error":"<code>"}` from a closed set:
# `bad_request` (400), `invalid_credentials` (401: one text for an unknown name, a wrong password, a disabled user and an initial
# password past its hour), `sign_in_required` (401), `initial_password_expired` (401), `csrf` (403), `try_later` (429),
# `store_unreachable` (503), `internal` (500), and `password_policy` (400) whose `reason` is the text of the rule broken. A name or a
# password is in the answer of no error. A session answer is `{"username","csrf","must_change"}` and, for a session that must
# change its password, `must_change_until`.
#
# The router decides which surface serves these routes and whether the coordinator has a sign-in (`is_route`); `login_answer`
# answers a request for one of the four paths. Time is the wall clock (`Api.unix_now()`).
#
# Differences from the Rust:
#   * The hooks `when_hashed` and `when_checked` (Rust `cfg(test)` closures) are the `LoginHooks` the caller hands to `login_answer`;
#     `login_route` is the call with `NoHooks`. A hook gets the accounts and the sessions, since `login_answer` holds the `Api`.
#   * The sessions end by `Sessions.close` and cannot fail, so a logout never answers `store_unreachable` for the session's end.
#   * Hashing runs inline behind the hash slot (no blocking task).
#   * The body is read whole by the router: a body over 4096 bytes is `bad_request`, as the Rust reader refuses it.
#   * The peer's address is the text the connection gave, cut at its port when it has one.
#   * JSON answers write their keys in the order `username`, `csrf`, `must_change`, `must_change_until`.
#   * One log text covers every account change that cannot be stored.
# =============================================================================

"""What this file holds: `login_answer`, the four sign-in routes, the hooks a test hands them and the answers they give."""

from json import JSON_STRING, JsonValue, parse_json_bytes
from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_fleet.caller import label
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.audit_actions import (
    LOGIN,
    LOGIN_FAILED,
    LOGIN_LOCKED,
    LOGOUT,
    PASSWORD_CHANGED,
    about,
)
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.ops_store import OpsStore, Write
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.account_builders import UserEdit, with_user_edited
from hostkeeper_coordinator_api.account_store import AccountStore, AccountsEdit
from hostkeeper_coordinator_api.answers import error_answer, json_answer
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.initial_admin import delete_if_adopted
from hostkeeper_coordinator_api.limits import (
    COOKIE_NAME,
    LOGIN_PATH,
    LOGOUT_PATH,
    MAX_LOGIN_BYTES,
    PASSWORD_PATH,
    SESSION_PATH,
)
from hostkeeper_coordinator_api.login import (
    Change,
    Held,
    MAX_PASSWORD_BYTES,
    admit,
    authority,
    change,
    held,
    same_origin,
    says_json,
    session_request_ok,
    verify,
)
from hostkeeper_coordinator_api.login_limiter import Failure
from hostkeeper_coordinator_api.passwords import HashSlot, PolicyError, StoredHash, Verdict
from hostkeeper_coordinator_api.sessions import OpenedSession, SessionView, Sessions
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header

comptime _ATTRIBUTES = "Secure; HttpOnly; SameSite=Strict; Path=/"
"""The attributes of the cookie: kept only over TLS, unreadable by a page, not sent from another site, no `Domain`, the path `/`, and
no `Max-Age`: the server's deadlines are what count."""

comptime _MODULE = "hostkeeper_coordinator_api.login_routes"
"""The module named in the log lines."""


trait LoginHooks:
    """A test's progress events, in place of a race: told at the two places the sign-in's checks are separated by a window in which
    another request may change the user."""

    def hashed[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Told after a password was hashed and before what it decides is acted on."""
        ...

    def checked[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Told after the checks that follow a hash passed (a login: after the user was read again; a change: after the audit line was
        written) and before the store is written."""
        ...


struct NoHooks(LoginHooks, Movable):
    """The hooks that do nothing: what a coordinator that is not under test runs."""

    def __init__(out self):
        pass

    def hashed[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Nothing."""
        pass

    def checked[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Nothing."""
        pass


struct Refused(Copyable, Movable, Writable):
    """Why a sign-in call was refused."""

    comptime INVALID = 0
    """One text for every way a login or a current password can be wrong."""
    comptime SIGN_IN = 1
    """No session, or one whose user is gone or disabled."""
    comptime TRY_LATER = 2
    """The name is locked, or no hash slot is free."""
    comptime UNREACHABLE = 3
    """The store did not take the change."""
    comptime EXPIRED = 4
    """The initial password's hour has passed."""
    comptime POLICY = 5
    """The new password breaks the policy: `reason`."""
    comptime INTERNAL = 6
    """Something the coordinator could not do: the audit, the random bytes, a hash."""
    comptime CSRF = 7
    """A session's `POST` that fails the checks of one."""
    comptime BAD_REQUEST = 8
    """A body that is not what the route reads."""

    var kind: Int
    var reason: String
    """The text of the rule broken, for `POLICY`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.reason = String()

    @staticmethod
    def policy(why: PolicyError) -> Self:
        """The refusal of a new password that breaks the rule `why`."""
        var out = Self(Self.POLICY)
        out.reason = String(why)
        return out^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("sign-in refused (", self.kind, ")")

    def answer(self) -> ApiResponse:
        """The answer this refusal is."""
        if self.kind == Self.INVALID:
            return error_answer(401, "invalid_credentials")
        if self.kind == Self.SIGN_IN:
            return error_answer(401, "sign_in_required")
        if self.kind == Self.TRY_LATER:
            return error_answer(429, "try_later")
        if self.kind == Self.UNREACHABLE:
            return error_answer(503, "store_unreachable")
        if self.kind == Self.EXPIRED:
            return error_answer(401, "initial_password_expired")
        if self.kind == Self.POLICY:
            return json_answer(400, String('{"error":"password_policy","reason":', _quote(self.reason), "}"))
        if self.kind == Self.CSRF:
            return error_answer(403, "csrf")
        if self.kind == Self.BAD_REQUEST:
            return error_answer(400, "bad_request")
        return error_answer(500, "internal")


struct _Pair(Copyable, Movable):
    """The two text members of a body."""

    var first: String
    var second: String

    def __init__(out self, var first: String, var second: String):
        self.first = first^
        self.second = second^


struct _Granted(Copyable, Movable):
    """A login that was given a session: the cookie's value and what the session says."""

    var id: String
    var view: SessionView

    def __init__(out self, var id: String, var view: SessionView):
        self.id = id^
        self.view = view^


struct _UserEdit(Copyable, Movable, UserEdit):
    """What a login or a password change writes into the user."""

    var login: Bool
    """A login: stamp `last_login_at` and perhaps a stronger hash; else a password change: the new hash, no `must_change`."""
    var at: UInt64
    var hash: Optional[String]

    def __init__(out self, login: Bool, at: UInt64, var hash: Optional[String]):
        self.login = login
        self.at = at
        self.hash = hash^

    def apply(mut self, mut user: User):
        if self.login:
            user.last_login_at = Optional[UInt64](self.at)
            if self.hash:
                user.hash = self.hash.value().copy()
        else:
            user.hash = self.hash.value().copy()
            user.must_change = False
            user.initial_expires_at = Optional[UInt64]()


struct _IfHash(AccountsEdit, Copyable, Movable):
    """The edit of the user `name` that is made only if the user is still enabled and still has the hash `expected`: the compare runs in
    the store's own step, so a password stored by another request after the caller's check is not undone."""

    var name: String
    var expected: String
    var edit: _UserEdit
    var stale: Bool
    """Set when the user was found changed."""

    def __init__(out self, name: String, expected: String, var edit: _UserEdit):
        self.name = name.copy()
        self.expected = expected.copy()
        self.edit = edit^
        self.stale = False

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        var found = held.user(self.name)
        if found:
            if found.value().enabled and found.value().hash == self.expected:
                return with_user_edited(held, self.name, self.edit.copy())
        self.stale = True
        raise AccountsError.no_user(self.name)


def is_route(path: String) -> Bool:
    """Whether `path` is one of the four sign-in routes."""
    return path == LOGIN_PATH or path == LOGOUT_PATH or path == SESSION_PATH or path == PASSWORD_PATH


def _quote(text: String) -> String:
    """`text` as a JSON string, quotes and escapes included."""
    return JsonValue.from_string(text.copy()).serialize()


def _session_json(view: SessionView) -> String:
    """What a session says, as the JSON of the three answers."""
    var text = String('{"username":', _quote(view.username), ',"csrf":', _quote(view.csrf))
    text += String(',"must_change":', "true" if view.must_change else "false")
    if view.must_change and view.must_change_until:
        text += String(',"must_change_until":', view.must_change_until.value())
    text += "}"
    return text^


def _sealed(var answer: ApiResponse) -> ApiResponse:
    """`answer` with the headers every answer of these routes has."""
    var kept = List[Header]()
    for i in range(len(answer.headers)):
        if answer.headers[i].name != "cache-control":
            kept.append(answer.headers[i].copy())
    kept.append(Header("cache-control", "no-store"))
    answer.headers = kept^
    return answer^


def _with_cookie(var answer: ApiResponse, cookie: String) -> ApiResponse:
    """`answer` setting the cookie `cookie`."""
    answer.headers.append(Header("set-cookie", cookie))
    return answer^


def _source_of(request: ApiRequest) -> Optional[String]:
    """The peer's address as the audit records it: the text the connection gave, cut at its port when it has one."""
    if not request.peer.address:
        return Optional[String]()
    var text = request.peer.address.value().copy()
    var bytes = text.as_bytes()
    if len(bytes) > 0 and bytes[0] == 91:
        for i in range(len(bytes)):
            if bytes[i] == 93:
                return Optional[String](String(unsafe_from_utf8=bytes[1:i]))
        return Optional[String](text^)
    var colons = 0
    var at = 0
    for i in range(len(bytes)):
        if bytes[i] == 58:
            colons += 1
            at = i
    if colons == 1:
        return Optional[String](String(unsafe_from_utf8=bytes[0:at]))
    return Optional[String](text^)


def _two_strings(body: List[UInt8], first: String, second: String) -> Optional[_Pair]:
    """The two text members `first` and `second` of the JSON object `body` of at most `MAX_LOGIN_BYTES`, and no other: none for a body
    that is not that (a member missing, repeated, unknown or not a text)."""
    if len(body) > MAX_LOGIN_BYTES:
        return Optional[_Pair]()
    try:
        var value = parse_json_bytes(body)
        if not value.is_object():
            return Optional[_Pair]()
        var one = Optional[String]()
        var two = Optional[String]()
        for i in range(value.num_members()):
            if value.value_kind(i) != JSON_STRING:
                return Optional[_Pair]()
            var key = value.key_at(i)
            if key == first and not one:
                one = Optional[String](value.value_at(i).as_string())
            elif key == second and not two:
                two = Optional[String](value.value_at(i).as_string())
            else:
                return Optional[_Pair]()
        if one and two:
            return Optional[_Pair](_Pair(one.take(), two.take()))
    except:
        pass
    return Optional[_Pair]()


def _audit[B: Backend](ops: OpsStore[B], var entry: AuditEntry) raises OpsError:
    """Writes `entry` to the audit before anything it records is done."""
    var open = ops.open_change(Write.BEFORE_MEMORY)
    _ = ops.land(open^, entry^)


def _note_failure[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], name: String, source: Optional[String]):
    """Counts a failed login or password check of `name` and audits it: the first failure of a run and the lock, not every failure. An
    entry that cannot be written is logged: the answer is a refusal either way."""
    var now = api.unix_now()
    var failure = api.limiter.failed(name, now)
    var action = String()
    if failure.kind == Failure.FIRST:
        action = String(LOGIN_FAILED)
    elif failure.kind == Failure.LOCKED:
        action = String(LOGIN_LOCKED)
    else:
        return
    var entry = about(Named(String(COORDINATOR)), action, name)
    entry.source = source.copy()
    try:
        _audit(api.coordinator.core.ops, entry^)
    except why:
        warn["a failed login could not be audited", _MODULE](Field("why", ArgStr(String(why))))


def _signing_in[B: Backend](accounts: AccountStore[B], name: String, now: UInt64) -> Optional[User]:
    """The user `name`, if there is one that may sign in: enabled, and with no initial credential that has been voided or has passed
    its deadline at `now`."""
    var found = accounts.snapshot().user(name)
    if not found:
        return Optional[User]()
    var user = found.take()
    if not user.enabled or user.initial_void:
        return Optional[User]()
    if user.initial_expires_at:
        if now >= user.initial_expires_at.value():
            return Optional[User]()
    return Optional[User](user^)


def _store[B: Backend](accounts: AccountStore[B], mut edit: _IfHash) raises Refused:
    """Edits the user in the store only if the user is still enabled and still has the hash expected. A user that changed is
    `INVALID`; a store that cannot write is `UNREACHABLE`."""
    try:
        accounts.change(edit)
    except why:
        if edit.stale:
            raise Refused(Refused.INVALID)
        error["an account change could not be stored", _MODULE](Field("why", ArgStr(String(why))))
        raise Refused(Refused.UNREACHABLE)


def _slot[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], name: String) raises Refused -> HashSlot:
    """A hash slot for `name`, or `TRY_LATER`."""
    try:
        return admit(api, name)
    except:
        raise Refused(Refused.TRY_LATER)


def _open[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], name: String, must_change: Bool, until: Optional[UInt64]) raises Refused -> OpenedSession:
    """A session of `name`, or `INTERNAL` when no random bytes could be had."""
    var now = api.unix_now()
    try:
        return api.sessions.open(name, must_change, until, now, api.random)
    except why:
        error["a session could not be made", _MODULE](Field("why", ArgStr(String(why))))
        raise Refused(Refused.INTERNAL)


def _grant[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, H: LoginHooks
](
    mut api: Api[B, E, K, S, C], name: String, password: String, source: Optional[String], mut hooks: H
) raises Refused -> _Granted:
    """A login: the session id for the cookie and what the session says.

    A locked name or a full set of hash slots is refused before any hash. An unknown name, a disabled user and a credential past its
    hour spend one verify against a fixed hash, so the refusal and its text are a wrong password's. A right password is audited as the
    session is made (a login that cannot be audited gets none), the user's last sign-in (and a stronger hash, when the settings grew)
    is stored, and a store that cannot write refuses the login."""
    var slot = _slot(api, name)
    var now = api.unix_now()
    var user = _signing_in(api.accounts, name, now)
    var stored = Optional[StoredHash]()
    if user:
        stored = Optional[StoredHash](StoredHash(user.value().hash))
    var verdict = verify(api, password, stored)
    slot.release()
    hooks.hashed(api.accounts, api.sessions)
    if not user or verdict.kind != Verdict.RIGHT:
        _note_failure(api, name, source)
        raise Refused(Refused.INVALID)
    var known = user.take()
    # The password was right when the hash began: it is not if the user was disabled, or given another password, while it ran.
    now = api.unix_now()
    var again = _signing_in(api.accounts, name, now)
    if not again or again.value().hash != known.hash:
        raise Refused(Refused.INVALID)
    now = api.unix_now()
    hooks.checked(api.accounts, api.sessions)
    var rehash = Optional[String]()
    if verdict.rehash:
        rehash = Optional[String](verdict.rehash.value().as_str())
    var edit = _IfHash(name, known.hash, _UserEdit(True, now, rehash^))
    _store(api.accounts, edit)
    api.limiter.succeeded(name)
    var until = Optional[UInt64]()
    if known.must_change:
        until = known.initial_expires_at
    var opened = _open(api, name, known.must_change, until)
    var entry = AuditEntry.new(name, String(LOGIN))
    entry.source = source.copy()
    try:
        _audit(api.coordinator.core.ops, entry^)
    except why:
        # A login that is not on the record gives no session: nobody has the id yet.
        _ = api.sessions.close(opened.id)
        error["a login could not be audited", _MODULE](Field("why", ArgStr(String(why))))
        raise Refused(Refused.INTERNAL)
    return _Granted(opened.id.copy(), opened.view.copy())


def _sign_in[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, H: LoginHooks
](mut api: Api[B, E, K, S, C], request: ApiRequest, mut hooks: H) -> ApiResponse:
    """`POST /v1/login`."""
    if not (same_origin(request, authority(request)) and says_json(request)):
        return Refused(Refused.CSRF).answer()
    var body = _two_strings(request.body, "username", "password")
    if not body:
        return Refused(Refused.BAD_REQUEST).answer()
    var pair = body.take()
    var size = len(pair.second.as_bytes())
    if not label(pair.first) or size == 0 or size > MAX_PASSWORD_BYTES:
        return Refused(Refused.BAD_REQUEST).answer()
    try:
        var granted = _grant(api, pair.first, pair.second, _source_of(request), hooks)
        return _with_cookie(
            json_answer(200, _session_json(granted.view)), String(COOKIE_NAME, "=", granted.id, "; ", _ATTRIBUTES)
        )
    except refused:
        return refused.answer()


def _session_post[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) raises Refused -> Held:
    """The session of a request that changes something: the cookie names a live session, and the request passes the checks of a
    session's `POST`."""
    var found = held(api, request)
    if not found:
        raise Refused(Refused.SIGN_IN)
    if not session_request_ok(request, found.value().view.csrf):
        raise Refused(Refused.CSRF)
    return found.take()


def _sign_out[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """`POST /v1/logout`: the session ends, and the browser is told to forget the cookie. A session that must change its password may
    sign out."""
    try:
        var session = _session_post(api, request)
        _ = api.sessions.close(session.id)
        var entry = AuditEntry.new(session.view.username, String(LOGOUT))
        entry.source = _source_of(request)
        try:
            _audit(api.coordinator.core.ops, entry^)
        except why:
            warn["a logout could not be audited", _MODULE](Field("why", ArgStr(String(why))))
        return _with_cookie(json_answer(200, "{}"), String(COOKIE_NAME, "=; Max-Age=0; ", _ATTRIBUTES))
    except refused:
        return refused.answer()


def _current[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """`GET /v1/session`: the cookie alone, so a page that reloads gets its CSRF token back. No `Access-Control-*` header is sent."""
    var found = held(api, request)
    if not found:
        return Refused(Refused.SIGN_IN).answer()
    return json_answer(200, _session_json(found.value().view))


def _change_password[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, H: LoginHooks
](
    mut api: Api[B, E, K, S, C],
    session: Held,
    current: String,
    new: String,
    source: Optional[String],
    mut hooks: H,
) raises Refused -> SessionView:
    """A change of the signed-in user's own password: what the session says now.

    The current password is verified like a login's, and a wrong one is counted as a failed login. The new one must pass the policy. A
    password that was an initial one is changed only before its hour is out. On success the hash is stored (audited first),
    `must_change` and the deadline are cleared, every other session of the user ends, this one stays, and the initial-admin file that
    made the password, if there is one, is deleted."""
    var name = session.view.username.copy()
    var found = api.accounts.snapshot().user(name)
    if not found:
        raise Refused(Refused.SIGN_IN)
    var user = found.take()
    if not user.enabled:
        raise Refused(Refused.SIGN_IN)
    var now = api.unix_now()
    var past = False
    if user.initial_expires_at:
        past = now >= user.initial_expires_at.value()
    if user.initial_void or past:
        raise Refused(Refused.EXPIRED)
    var slot = _slot(api, name)
    var changed = change(api, name, current, new, user.hash)
    slot.release()
    hooks.hashed(api.accounts, api.sessions)
    if changed.kind == Change.WRONG:
        _note_failure(api, name, source)
        raise Refused(Refused.INVALID)
    if changed.kind == Change.POLICY:
        raise Refused.policy(changed.policy.value())
    if changed.kind != Change.HASH:
        raise Refused(Refused.INTERNAL)
    # Another change, or a disabling, while the hashes ran: this one was of a password that is no longer the user's.
    now = api.unix_now()
    var again = _signing_in(api.accounts, name, now)
    if not again or again.value().hash != user.hash:
        raise Refused(Refused.INVALID)
    var entry = AuditEntry.new(name, String(PASSWORD_CHANGED))
    entry.source = source.copy()
    try:
        _audit(api.coordinator.core.ops, entry^)
    except why:
        error["a password change could not be audited", _MODULE](Field("why", ArgStr(String(why))))
        raise Refused(Refused.INTERNAL)
    hooks.checked(api.accounts, api.sessions)
    var edit = _IfHash(name, user.hash, _UserEdit(False, now, Optional[String](changed.hash.copy())))
    _store(api.accounts, edit)
    api.limiter.succeeded(name)
    _ = api.sessions.close_user(name, Optional[String](session.id.copy()))
    if user.initial_id:
        try:
            delete_if_adopted(api, name, user.initial_id.value())
        except why:
            warn["the initial-admin file was not deleted", _MODULE](Field("why", ArgStr(String(why))))
    now = api.unix_now()
    var view = api.sessions.clear_must_change(session.id, now)
    if not view:
        raise Refused(Refused.SIGN_IN)
    return view.take()


def _password[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, H: LoginHooks
](mut api: Api[B, E, K, S, C], request: ApiRequest, mut hooks: H) -> ApiResponse:
    """`POST /v1/password`."""
    try:
        var session = _session_post(api, request)
        var body = _two_strings(request.body, "current", "new")
        if not body:
            return Refused(Refused.BAD_REQUEST).answer()
        var pair = body.take()
        var view = _change_password(api, session, pair.first, pair.second, _source_of(request), hooks)
        return json_answer(200, _session_json(view))
    except refused:
        return refused.answer()


def login_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, H: LoginHooks
](mut api: Api[B, E, K, S, C], request: ApiRequest, mut hooks: H) -> ApiResponse:
    """The answer to a request for one of the four routes (`is_route`) that came in on the private surface of a coordinator that has a
    sign-in. Any other method of the path is a 405. `hooks` are told at the two windows between the checks and the writes."""
    if request.method == "POST" and request.path == LOGIN_PATH:
        return _sealed(_sign_in(api, request, hooks))
    if request.method == "POST" and request.path == LOGOUT_PATH:
        return _sealed(_sign_out(api, request))
    if request.method == "GET" and request.path == SESSION_PATH:
        return _sealed(_current(api, request))
    if request.method == "POST" and request.path == PASSWORD_PATH:
        return _sealed(_password(api, request, hooks))
    return _sealed(error_answer(405, "method_not_allowed"))


def login_route[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """`login_answer` with `NoHooks`: the call the router makes."""
    var hooks = NoHooks()
    return login_answer(api, request, hooks)
