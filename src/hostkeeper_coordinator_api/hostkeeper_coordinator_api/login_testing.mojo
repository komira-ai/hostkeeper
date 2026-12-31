# =============================================================================
# login_testing.mojo -- what the tests of the sign-in share: users over cheap hashes, the requests a browser sends, the audit as lines.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/login_support.rs (`World`, `Signed`, `page_post`, `user`, `users`, `cheap`) over the
# rig of this package (testing.mojo): the rig is the `World`, and what the Rust `World` method does is a function here (`send`,
# `sign_in`, `said`). It is a public library module because a test file cannot import a sibling test file; the tests of the sign-in,
# of the operator's calls that read a session and of the gateway use it. It holds no test.
#
# `Doing` is the `LoginHooks` the Rust `when_hashed` and `when_checked` closures become: told at a window of a login or a change, it
# changes the user (disables, gives another hash), ends a session, or makes the store refuse, the way a concurrent request would.
#
# Differences from the Rust:
#   * The wall clock of the rig starts at `UNIX + START` and `rig.at(n)` moves it; the Rust `Seconds` clock starts at `START`.
#   * `with_users` adds the users one change each, through `AccountStore.change`; the Rust builds the `Accounts` at once.
# =============================================================================

"""What this file holds: the helpers the sign-in tests share (users, requests, the audit read as lines, the hooks that race a request)."""

from json import JsonValue, parse_json_value
from std.testing import assert_equal

from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_coordinator_api.account_builders import UserEdit, with_enabled, with_user, with_user_edited
from hostkeeper_coordinator_api.account_store import AccountStore, AccountsEdit
from hostkeeper_coordinator_api.limits import COOKIE_NAME, CSRF_HEADER
from hostkeeper_coordinator_api.login_routes import LoginHooks, NoHooks, login_answer
from hostkeeper_coordinator_api.passwords import PasswordSettings, Passwords
from hostkeeper_coordinator_api.sessions import Sessions
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Surface, ascii_lower

comptime PASSWORD = "correct horse battery"
"""The password of every user `with_users` makes."""
comptime NEW_PASSWORD = "another long password"
"""A password that passes the policy and is not `PASSWORD`."""
comptime HOST = "hk.test"
"""The authority every request is made to, and the origin of a page it serves."""
comptime START: Int = 1000
"""The second the rig's clocks start at (the wall clock reads `UNIX + START`)."""
comptime HOUR: Int = 3600
"""How long an initial password `with_users` makes is good."""


def _quote(text: String) -> String:
    """`text` as a JSON string, quotes and escapes included."""
    return JsonValue.from_string(text.copy()).serialize()


def credentials(name: String, password: String) -> String:
    """The body of a login."""
    return String('{"username":', _quote(name), ',"password":', _quote(password), "}")


def change_body(current: String, new: String) -> String:
    """The body of a password change."""
    return String('{"current":', _quote(current), ',"new":', _quote(new), "}")


def _page(path: String, cookie: Optional[String], csrf: String, body: String) -> ApiRequest:
    """A `POST` of `path` as the page served by the listener sends it: its host, origin, content type and, with a session's cookie
    value, the cookie and the CSRF header."""
    var headers = List[Header]()
    headers.append(Header("host", String(HOST)))
    headers.append(Header("origin", String("https://", HOST)))
    headers.append(Header("sec-fetch-site", "same-origin"))
    headers.append(Header("content-type", "application/json"))
    if cookie:
        headers.append(Header("cookie", String(COOKIE_NAME, "=", cookie.value())))
        headers.append(Header(String(CSRF_HEADER), csrf))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), List[UInt8](body.as_bytes()), headers^)


struct Signed(Copyable, Movable):
    """A session a test signed in: the cookie's value and the CSRF token."""

    var id: String
    var csrf: String

    def __init__(out self, id: String, csrf: String):
        self.id = id.copy()
        self.csrf = csrf.copy()

    def post(self, path: String, body: String) -> ApiRequest:
        """A `POST` of `path` with `body` as the page of the session sends it."""
        return _page(path, Optional[String](self.id.copy()), self.csrf, body)

    def get(self, path: String) -> ApiRequest:
        """A `GET` of `path` with the host and the cookie alone."""
        var headers = List[Header]()
        headers.append(Header("host", String(HOST)))
        headers.append(Header("cookie", String(COOKIE_NAME, "=", self.id)))
        return ApiRequest("GET", path, Surface(Surface.CONTROL), List[UInt8](), headers^)


def page_post(path: String, session: Optional[Signed], body: String) -> ApiRequest:
    """A `POST` of `path` with `body` as the page served by the listener sends it: its origin, its content type and, with a session, its
    cookie and CSRF header."""
    if session:
        return _page(path, Optional[String](session.value().id.copy()), session.value().csrf, body)
    return _page(path, Optional[String](), String(), body)


def remove_header(mut request: ApiRequest, name: String):
    """Removes every header of the name `name` from `request`."""
    var want = ascii_lower(name)
    var kept = List[Header]()
    for i in range(len(request.headers)):
        if request.headers[i].name != want:
            kept.append(request.headers[i].copy())
    request.headers = kept^


def set_header(mut request: ApiRequest, name: String, value: String):
    """Gives `request` the one header `name` with `value`, in place of any it had."""
    remove_header(request, name)
    request.headers.append(Header(ascii_lower(name), value))


def _failed[T: Writable](why: T) -> Error:
    """The `Error` that says `why`."""
    return Error(String(why))


def cheap_hash(password: String) raises -> String:
    """The hash of `password` under the cheapest settings Argon2id takes (`m=8, t=1, p=1`, at least 12 characters)."""
    try:
        var passwords = Passwords.new(PasswordSettings(8, 1, 1, 12))
        return passwords.hash(password).as_str()
    except why:
        raise _failed(why)


def cheap_user(name: String) raises -> User:
    """A user whose password is `PASSWORD` under the cheap hash, enabled, with nothing to change."""
    var user = User()
    user.name = name.copy()
    user.hash = cheap_hash(String(PASSWORD))
    user.enabled = True
    user.created_by = "coordinator"
    user.created_at = 1
    return user^


struct _AddUser(AccountsEdit, Movable):
    """The change that adds a user."""

    var user: User

    def __init__(out self, var user: User):
        self.user = user^

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user(held, self.user.copy())


struct _Enabled(AccountsEdit, Movable):
    """The change that enables or disables a user."""

    var name: String
    var enabled: Bool

    def __init__(out self, name: String, enabled: Bool):
        self.name = name.copy()
        self.enabled = enabled

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_enabled(held, self.name, self.enabled)


struct _Fix(Copyable, Movable, UserEdit):
    """The edit that voids a user's initial credential or gives the user a hash."""

    var void: Bool
    var hash: String

    def __init__(out self, void: Bool, hash: String):
        self.void = void
        self.hash = hash.copy()

    def apply(mut self, mut user: User):
        if self.void:
            user.initial_void = True
        else:
            user.hash = self.hash.copy()


struct _Fixing(AccountsEdit, Movable):
    """The change that applies a `_Fix` to a user."""

    var name: String
    var fix: _Fix

    def __init__(out self, name: String, var fix: _Fix):
        self.name = name.copy()
        self.fix = fix^

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user_edited(held, self.name, self.fix.copy())


def _change[B: Backend, E: AccountsEdit](accounts: AccountStore[B], mut edit: E) raises:
    """`accounts.change(edit)` with its refusal as an `Error`."""
    try:
        accounts.change(edit)
    except why:
        raise _failed(why)


def add_user(mut rig: ApiRig, var user: User) raises:
    """Adds `user` to the accounts of the rig."""
    var edit = _AddUser(user^)
    _change(rig.api.accounts, edit)


def with_users(mut rig: ApiRig) raises:
    """`alice` and `bob` (ordinary users), `dora` (disabled), `newbie` (must change an initial password good for an hour from the
    start of the rig) and `late` (an initial password whose hour has passed)."""
    add_user(rig, cheap_user("alice"))
    add_user(rig, cheap_user("bob"))
    var dora = cheap_user("dora")
    dora.enabled = False
    add_user(rig, dora^)
    var newbie = cheap_user("newbie")
    newbie.must_change = True
    newbie.initial_expires_at = Optional[UInt64](UNIX + UInt64(START + HOUR))
    newbie.initial_id = Optional[String]("file-1")
    add_user(rig, newbie^)
    var late = cheap_user("late")
    late.must_change = True
    late.initial_expires_at = Optional[UInt64](UNIX + UInt64(START) - 1)
    add_user(rig, late^)


def disable_user[B: Backend](accounts: AccountStore[B], name: String) raises:
    """Disables the user `name`."""
    var edit = _Enabled(name, False)
    _change(accounts, edit)


def void_initial[B: Backend](accounts: AccountStore[B], name: String) raises:
    """Voids the initial credential of the user `name`."""
    var edit = _Fixing(name, _Fix(True, String()))
    _change(accounts, edit)


def set_hash[B: Backend](accounts: AccountStore[B], name: String, hash: String) raises:
    """Gives the user `name` the hash `hash`."""
    var edit = _Fixing(name, _Fix(False, hash))
    _change(accounts, edit)


def send(mut rig: ApiRig, var request: ApiRequest) -> ApiResponse:
    """What the private surface answers `request` with, under no hooks."""
    var hooks = NoHooks()
    return login_answer(rig.api, request, hooks)


def send_with[H: LoginHooks](mut rig: ApiRig, var request: ApiRequest, mut hooks: H) -> ApiResponse:
    """What the private surface answers `request` with, `hooks` told at the windows of a login and a change."""
    return login_answer(rig.api, request, hooks)


def sign_in(mut rig: ApiRig, name: String, password: String) raises -> Signed:
    """Signs `name` in with `password` as a page of the listener's origin does: the cookie's value and the CSRF token of the answer."""
    var sent = send(rig, page_post("/v1/login", Optional[Signed](), credentials(name, password)))
    assert_equal(sent.status, 200, sent.text())
    var set = sent.header("set-cookie").value()
    var prefix = String(COOKIE_NAME, "=")
    var bytes = set.as_bytes()
    var start = len(prefix.as_bytes())
    var end = start
    while end < len(bytes) and bytes[end] != 59:
        end += 1
    var id = String(unsafe_from_utf8=bytes[start:end])
    var csrf = parse_json_value(sent.text()).get("csrf").as_string()
    return Signed(id, csrf)


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two options are both none or hold the same text."""
    if a:
        if b:
            return a.value() == b.value()
        return False
    return not b


struct Said(Copyable, Equatable, Movable):
    """One line of the audit as the sign-in tests read it."""

    var by: String
    var action: String
    var subject: Optional[String]
    var source: Optional[String]

    def __init__(out self, by: String, action: String, subject: Optional[String], source: Optional[String]):
        self.by = by.copy()
        self.action = action.copy()
        self.subject = subject.copy()
        self.source = source.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.by == other.by
            and self.action == other.action
            and _same(self.subject, other.subject)
            and _same(self.source, other.source)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def said(rig: ApiRig) raises -> List[Said]:
    """Every line of the audit, in order, as `(by, action, subject, source)`."""
    var out = List[Said]()
    try:
        var lines = rig.api.coordinator.core.ops.audit_after(0)
        for i in range(len(lines)):
            out.append(Said(lines[i].by, lines[i].action, lines[i].subject, lines[i].source))
    except why:
        raise _failed(why)
    return out^


struct Doing(LoginHooks, Movable):
    """A request that comes in between the checks of a login or a change and what they decide: it runs once at the window `when` and
    changes the world the way that other request would."""

    comptime HASHED = 0
    """The window after the password was hashed."""
    comptime CHECKED = 1
    """The window after the checks that follow the hash passed and before the store is written."""

    comptime _DISABLE = 0
    comptime _REHASH = 1
    comptime _END = 2
    comptime _FAIL = 3

    var ran: Int
    """How many times it ran."""
    var failed: Bool
    """Whether what it did was refused."""
    var _action: Int
    var _when: Int
    var _user: String
    var _hash: String
    var _fake: Optional[Fake]

    def __init__(out self, action: Int, when: Int, user: String, hash: String, var fake: Optional[Fake]):
        self.ran = 0
        self.failed = False
        self._action = action
        self._when = when
        self._user = user.copy()
        self._hash = hash.copy()
        self._fake = fake^

    @staticmethod
    def disabling(user: String, when: Int) -> Self:
        """Disables `user` at `when`."""
        return Self(Self._DISABLE, when, user, String(), Optional[Fake]())

    @staticmethod
    def rehashing(user: String, hash: String, when: Int) -> Self:
        """Gives `user` the hash `hash` at `when`."""
        return Self(Self._REHASH, when, user, hash, Optional[Fake]())

    @staticmethod
    def ending(session_id: String, when: Int) -> Self:
        """Ends the session whose cookie value is `session_id` at `when`."""
        return Self(Self._END, when, String(), session_id, Optional[Fake]())

    @staticmethod
    def failing_store(fake: Fake, when: Int) -> Self:
        """Makes the store refuse every write from `when` on."""
        return Self(Self._FAIL, when, String(), String(), Optional[Fake](fake.copy()))

    def _run[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        self.ran += 1
        if self._action == Self._END:
            _ = sessions.close(self._hash)
        elif self._action == Self._FAIL:
            self._fake.value().fail()
        else:
            try:
                if self._action == Self._DISABLE:
                    disable_user(accounts, self._user)
                else:
                    set_hash(accounts, self._user, self._hash)
            except:
                self.failed = True

    def hashed[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Runs at the window after the hash, when that is its window."""
        if self._when == Self.HASHED:
            self._run(accounts, sessions)

    def checked[B: Backend](mut self, accounts: AccountStore[B], mut sessions: Sessions):
        """Runs at the window before the store write, when that is its window."""
        if self._when == Self.CHECKED:
            self._run(accounts, sessions)
