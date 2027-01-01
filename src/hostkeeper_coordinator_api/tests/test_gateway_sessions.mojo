# =============================================================================
# test_gateway_sessions.mojo -- the session cookie and the accounts through the JSON gateway.
# =============================================================================
#
# What this file proves: a gateway call with the cookie of a signed-in browser and its CSRF header is made as the
# signed-in user; a forged one is refused `csrf`; a bearer beside a cookie is the bearer's call alone; a user who must change the
# password calls nothing; a cookie that names no live session is no credential; an answer to a bearer call never sets a cookie; and
# users and API tokens are made, listed, disabled and revoked through the gateway under the name of whoever called, with the audit
# holding that name.
#
# Ports `grpc/tests/sessions.rs` (the gateway ones: `a_gateway_call_with_a_session_is_made_as_the_user`,
# `a_forged_session_call_is_refused_and_changes_nothing`, `a_bearer_beside_a_cookie_is_the_bearers_call`,
# `a_session_that_must_change_its_password_calls_nothing`, `a_cookie_that_names_no_live_session_is_no_credential`,
# `a_coordinator_without_a_sign_in_reads_no_cookie`, `a_session_only_method_refuses_a_bearer_and_serves_a_session`),
# `grpc/tests/cookie_separation.rs::an_answer_to_a_bearer_call_never_sets_a_cookie` (the gateway half; the gRPC half is
# `test_operator_admit`'s) and `grpc/tests/accounts.rs` (`a_session_makes_users_and_tokens_under_its_own_name`,
# `a_stored_token_calls_the_gateway_as_its_owner_until_it_is_revoked`, `the_gateway_words_each_refusal_as_its_token`,
# `a_session_that_must_change_its_password_makes_no_user_and_no_token`, `a_session_disables_and_enables_another_user`).
# `a_grpc_call_with_a_live_session_cookie_is_refused` is `test_operator_admit`'s.
#
# Differences from the Rust: (1) sessions and failed logins are in memory (decision 3): the world's users are held by an
# `AccountStore` over the rig's fake, and every time is a unix second read from `Api.unix_now()`. (2) The Mojo `Api` always holds a
# sign-in, so `a_coordinator_without_a_sign_in_reads_no_cookie` proves the nearest thing: a cookie that no sign-in ever issued, on a
# coordinator with no user, is refused as no credential. (3) No method is session-only in this build (the list is empty, as
# in the Rust), so the session-only test proves what is observable of it: the one rule of a method taking both a bearer and a session.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.accounts import ApiToken
from hostkeeper_oidc import AllowList
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime PASSWORD: StaticString = "correct horse battery"
comptime HOST: StaticString = "hk.test"
comptime COOKIE: StaticString = "__Host-hk_session"
comptime LIST: StaticString = "/hostkeeper.operator.v1.Hosts/List"
comptime INCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Include"
comptime EXCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime STATUS: StaticString = "/hostkeeper.operator.v1.Releases/Status"
comptime CONVERGE: StaticString = "/hostkeeper.operator.v1.Releases/Converge"
comptime USERS: StaticString = "/hostkeeper.operator.v1.Users"
comptime TOKENS: StaticString = "/hostkeeper.operator.v1.ApiTokens"
comptime INCLUDE_BODY: StaticString = '{"service":"kbf","nodeId":"h1"}'
comptime EXCLUDE_BODY: StaticString = '{"service":"kbf","nodeId":"h1","reason":"gone"}'
comptime KBF: StaticString = '[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n'


struct Signed(Copyable, Movable):
    """What a signed-in browser holds: the cookie's value and the CSRF token."""

    var id: String
    var csrf: String

    def __init__(out self, id: String, csrf: String):
        self.id = id.copy()
        self.csrf = csrf.copy()


def refusal(code: String, reason: String) -> String:
    return String('{"code":"', code, '","reason":"', reason, '"}')


def between(text: String, start: String, stop: String) -> String:
    """The text of `text` after the first `start` and before the next `stop` (empty when `start` is not there)."""
    var at = text.find(start).or_else(-1)
    if at < 0:
        return String()
    var from_here = String(text[byte = at + start.byte_length() :])
    var to = from_here.find(stop).or_else(-1)
    if to < 0:
        return String()
    return String(from_here[byte=:to])


def user_of(name: String, hash: String, enabled: Bool, must_change: Bool, until: Optional[UInt64], file: Optional[String]) -> User:
    var user = User()
    user.name = name.copy()
    user.hash = hash.copy()
    user.enabled = enabled
    user.must_change = must_change
    user.initial_expires_at = until.copy()
    user.initial_id = file.copy()
    user.created_by = String("coordinator")
    user.created_at = 1
    return user^


def world() raises -> ApiRig:
    """The rig of the Rust `World`: the kbf coordinator, cheap hashes, users alice and bob (ordinary), dora (disabled), newbie (must
    change an initial password good for an hour) and late (an initial password whose hour has passed), all with `PASSWORD`; the
    operator token `OPERATOR`; the wall clock reads `UNIX + 1000`."""
    var setup = RigSetup()
    setup.services_text = String(KBF)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    setup.allow_text = config_text(STATIC_ISSUER)
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    setup.jwks_text = jwks_of(keys)
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(STATIC_ISSUER)), Optional[String]("kbf")
    )
    var hash = rig.api.passwords.hash(String(PASSWORD)).as_str()
    var users = OrderedMap[User]()
    var none = Optional[UInt64]()
    var no_file = Optional[String]()
    _ = users.insert("alice", user_of("alice", hash, True, False, none, no_file))
    _ = users.insert("bob", user_of("bob", hash, True, False, none, no_file))
    _ = users.insert("dora", user_of("dora", hash, False, False, none, no_file))
    _ = users.insert("newbie", user_of("newbie", hash, True, True, Optional[UInt64](UNIX + 1000 + 3600), Optional[String]("file-1")))
    _ = users.insert("late", user_of("late", hash, True, True, Optional[UInt64](UNIX + 1000 - 1), no_file))
    var held = Accounts.new(users^, OrderedMap[ApiToken]())
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), held^)
    return rig^


def page_request(
    rig: ApiRig, method: String, path: String, session: Optional[Signed], body: String
) -> ApiRequest:
    """The request a page of the listener's origin sends: the host, the origin, `same-origin`, JSON, and with a session the cookie and
    the CSRF header."""
    var request = rig.request(method, path, Surface(Surface.CONTROL), body)
    if body == "":
        request.headers.append(Header("content-type", "application/json"))
    request.headers.append(Header("host", String(HOST)))
    request.headers.append(Header("origin", String("https://", HOST)))
    request.headers.append(Header("sec-fetch-site", "same-origin"))
    if session:
        request.headers.append(Header("cookie", String(COOKIE, "=", session.value().id)))
        request.headers.append(Header("x-hk-csrf", session.value().csrf))
    return request^


def sign_in(mut rig: ApiRig, name: String, password: String) raises -> Signed:
    """Signs `name` in through the router as a browser does."""
    var body = String('{"username":"', name, '","password":"', password, '"}')
    var sent = route(rig.api, page_request(rig, "POST", "/v1/login", Optional[Signed](), body))
    assert_equal(sent.status, 200, sent.text())
    var set = sent.header("set-cookie").value()
    var id = between(set, String(COOKIE, "="), ";")
    assert_equal(id.byte_length(), 43)
    return Signed(id, between(sent.text(), '"csrf":"', '"'))


def post(mut rig: ApiRig, session: Signed, path: String, body: String) -> ApiResponse:
    return route(rig.api, page_request(rig, "POST", path, Optional[Signed](session.copy()), body))


def with_bearer(mut request: ApiRequest, token: String):
    request.headers.append(Header("authorization", String("Bearer ", token)))


def bearer_post(mut rig: ApiRig, token: String, path: String, body: String) -> ApiResponse:
    """A bearer's call: the request a page makes, with the token in place of the cookie."""
    var request = page_request(rig, "POST", path, Optional[Signed](), body)
    with_bearer(request, token)
    return route(rig.api, request^)


def ci_token(jti: String = "jti-0") raises -> String:
    return mint(test_keys()[0], good_claims(STATIC_ISSUER, jti))


def said(rig: ApiRig) -> List[Tuple[String, String, String]]:
    """The audit's `(by, action, subject)`, in order (the subject empty when there is none)."""
    var out = List[Tuple[String, String, String]]()
    for line in rig.fake.audit():
        var subject = line.detail.subject.value().copy() if line.detail.subject else String()
        out.append((line.by.copy(), line.action.copy(), subject^))
    return out^


def names_in(text: String) -> List[String]:
    """The values of every `"name":"..."` of `text`, in order."""
    var out = List[String]()
    var rest = text.copy()
    while True:
        var at = rest.find('"name":"').or_else(-1)
        if at < 0:
            break
        var tail = String(rest[byte = at + 8 :])
        var to = tail.find('"').or_else(-1)
        out.append(String(tail[byte=:to]))
        rest = String(tail[byte = to :])
    return out^


# Proves: a gateway call with the cookie of a live session and its CSRF header is made as the signed-in user on every kind of operator
# method the router has: the audit holds the user's name as `by` for what it changed, the status and the lists answer, `Converge` takes
# the session first, and no answer sets a cookie.
# Catches: a session call made as the operator, or one whose answer sets a new cookie.
def test_a_gateway_call_with_a_session_is_made_as_the_user() raises:
    """Proves: five calls under a session are not refused, three audited under `alice`, none sets a cookie."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    var calls = List[Tuple[String, String]]()
    calls.append((String(LIST), String("{}")))
    calls.append((String(STATUS), String("{}")))
    calls.append((String(INCLUDE), String(INCLUDE_BODY)))
    calls.append((String(EXCLUDE), String(EXCLUDE_BODY)))
    calls.append((String(CONVERGE), String('{"service":"kbf"}')))
    for entry in calls:
        var sent = post(rig, alice, entry[0], entry[1])
        assert_true(sent.status != 401, entry[0] + ": " + sent.text())
        assert_true(sent.status != 403, entry[0] + ": " + sent.text())
        if entry[0] != String(CONVERGE):
            assert_equal(sent.status, 200, entry[0] + ": " + sent.text())
        assert_false(Bool(sent.header("set-cookie")), entry[0] + ": an answer to a call sets no cookie")
    var audit = said(rig)
    assert_equal(len(audit), 3)
    assert_equal(audit[0][0], "alice")
    assert_equal(audit[0][1], "login")
    assert_equal(audit[1][0], "alice")
    assert_equal(audit[1][1], "include")
    assert_equal(audit[2][0], "alice")
    assert_equal(audit[2][1], "exclude")


# Proves: a gateway call with a live cookie that fails a check of a session's call is 403 `PERMISSION_DENIED` `csrf` and changes nothing:
# no CSRF header, a wrong one, another `Origin`, `Origin: null`, `Sec-Fetch-Site: cross-site`, and a body not said to be JSON.
# Catches: a session call accepted without its CSRF token or from another origin.
def test_a_forged_session_call_is_refused_and_changes_nothing() raises:
    """Proves: six mutations of a good call are each 403 `csrf`, and only the login is on the audit."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    var names = List[String]()
    var values = List[Optional[String]]()
    names.append("x-hk-csrf")
    values.append(Optional[String]())
    names.append("x-hk-csrf")
    values.append(Optional[String]("wrong"))
    names.append("origin")
    values.append(Optional[String]("https://evil.test"))
    names.append("origin")
    values.append(Optional[String]("null"))
    names.append("sec-fetch-site")
    values.append(Optional[String]("cross-site"))
    names.append("content-type")
    values.append(Optional[String]("text/plain"))
    for n in range(len(names)):
        var good = page_request(rig, "POST", INCLUDE, Optional[Signed](alice.copy()), INCLUDE_BODY)
        var request = ApiRequest(good.method, good.path, good.surface, good.body.copy(), List[Header](), "", Peer(), False)
        for header in good.headers:
            if header.name != names[n]:
                request.headers.append(header.copy())
        if values[n]:
            request.headers.append(Header(names[n], values[n].value()))
        var sent = route(rig.api, request^)
        assert_equal(sent.status, 403, names[n])
        assert_equal(sent.text(), refusal("PERMISSION_DENIED", "csrf"), names[n])
    assert_equal(len(said(rig)), 1)


# Proves: a call with an `Authorization` header is the bearer's alone: the cookie of another user beside the operator's token is made as
# the token's name; beside a wrong token it is refused as a wrong token is (the cookie not read); CI's token beside the cookie is CI's and
# is refused an operator method.
# Catches: a cookie that overrides or rescues a bearer.
def test_a_bearer_beside_a_cookie_is_the_bearers_call() raises:
    """Proves: the operator's token beside a cookie is `operator`, a wrong one 401, CI's 403 `forbidden`."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    var request = page_request(rig, "POST", INCLUDE, Optional[Signed](alice.copy()), INCLUDE_BODY)
    with_bearer(request, String(OPERATOR))
    var sent = route(rig.api, request^)
    assert_equal(sent.status, 200, sent.text())
    assert_equal(said(rig)[1][0], "operator")

    var wrong = page_request(rig, "POST", INCLUDE, Optional[Signed](alice.copy()), INCLUDE_BODY)
    with_bearer(wrong, "not-a-token")
    var kept = List[Header]()
    for header in wrong.headers:
        if header.name != "x-hk-csrf":
            kept.append(header.copy())
    wrong.headers = kept^
    var refused = route(rig.api, wrong^)
    assert_equal(refused.status, 401)
    assert_equal(refused.text(), refusal("UNAUTHENTICATED", "unauthorized"))
    assert_equal(len(said(rig)), 2)

    var ci = page_request(rig, "POST", INCLUDE, Optional[Signed](alice.copy()), INCLUDE_BODY)
    with_bearer(ci, ci_token())
    var forbidden = route(rig.api, ci^)
    assert_equal(forbidden.text(), refusal("PERMISSION_DENIED", "forbidden"))


# Proves: a session that must choose a new password calls no operator method (403 `password_change_required`), and calls them once it
# has chosen one.
# Catches: an initial password that opens the operator API.
def test_a_session_that_must_change_its_password_calls_nothing() raises:
    """Proves: `Hosts.List` is 403 `password_change_required` before the change and 200 after it."""
    var rig = world()
    var newbie = sign_in(rig, "newbie", PASSWORD)
    var sent = post(rig, newbie, LIST, "{}")
    assert_equal(sent.status, 403)
    assert_equal(sent.text(), refusal("PERMISSION_DENIED", "password_change_required"))
    var body = String('{"current":"', PASSWORD, '","new":"a brand new password"}')
    assert_equal(post(rig, newbie, "/v1/password", body).status, 200)
    assert_equal(post(rig, newbie, LIST, "{}").status, 200)


# Proves: a cookie that names no live session is no credential: an id nobody was given, a session past its idle deadline (the wall clock
# moved by 1800 seconds) and one that signed out are each 401 `unauthorized`, as a call with no credential is.
# Catches: an expired or signed-out session that still calls.
def test_a_cookie_that_names_no_live_session_is_no_credential() raises:
    """Proves: an unknown, an idle and a signed-out session are each 401."""
    var rig = world()
    var unknown = Signed(String("y") * 43, String("z") * 43)
    var idle = sign_in(rig, "alice", PASSWORD)
    var gone = sign_in(rig, "bob", PASSWORD)
    assert_equal(post(rig, gone, "/v1/logout", "{}").status, 200)
    rig.at(1000 + 1800)
    var sessions = List[Signed]()
    sessions.append(unknown.copy())
    sessions.append(idle.copy())
    sessions.append(gone.copy())
    for session in sessions:
        var sent = post(rig, session, LIST, "{}")
        assert_equal(sent.status, 401)
        assert_equal(sent.text(), refusal("UNAUTHENTICATED", "unauthorized"))


# Proves: a cookie no sign-in ever issued, on a coordinator that holds no user and no session, is refused as a call with no credential
# (the difference: the Mojo `Api` always holds a sign-in).
# Catches: a cookie read as a credential when nothing issued it.
def test_a_coordinator_without_a_sign_in_reads_no_cookie() raises:
    """Proves: a never-issued cookie on a bare coordinator is 401 `unauthorized`."""
    var rig = ApiRig()
    assert_equal(len(rig.api.sessions.rows), 0)
    var session = Signed(String("y") * 43, String("z") * 43)
    var sent = route(rig.api, page_request(rig, "POST", LIST, Optional[Signed](session^), "{}"))
    assert_equal(sent.status, 401)


# Proves: no method is session-only in this build, and a method that serves a bearer also serves a session: `Hosts.Include` is served
# to the operator's token and to a session (200 each), and CI's token is `forbidden` on it where a session is not.
# Catches: a method that serves a bearer and refuses a session, or serves CI.
def test_a_session_only_method_refuses_a_bearer_and_serves_a_session() raises:
    """Proves: the bearer and the session each serve `Hosts.Include`; the bearer of CI does not."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    assert_equal(bearer_post(rig, String(OPERATOR), INCLUDE, INCLUDE_BODY).status, 200)
    assert_equal(post(rig, alice, INCLUDE, INCLUDE_BODY).status, 200)
    var ci = bearer_post(rig, ci_token(), INCLUDE, INCLUDE_BODY)
    assert_equal(ci.text(), refusal("PERMISSION_DENIED", "forbidden"))


# Proves: an answer to a bearer call never sets a cookie, whether it was answered or refused, on the gateway, the gRPC path routed over
# HTTP/2 and the frozen JSON routes: no `set-cookie` header in any.
# Catches: a route that sets a session cookie from a bearer call.
def test_an_answer_to_a_bearer_call_never_sets_a_cookie() raises:
    """Proves: four calls with each of two bearers set no cookie."""
    var rig = world()
    var tokens = List[String]()
    tokens.append(String(OPERATOR))
    tokens.append(String("not-a-token"))
    for token in tokens:
        var requests = List[ApiRequest]()
        var grpc = rig.request("POST", LIST, Surface(Surface.CONTROL), "", Optional[String](token))
        grpc.http2 = True
        grpc.headers.append(Header("content-type", "application/grpc"))
        grpc.body = [UInt8(0), 0, 0, 0, 0]
        requests.append(grpc^)
        requests.append(rig.request("POST", LIST, Surface(Surface.CONTROL), "{}", Optional[String](token)))
        requests.append(rig.request("POST", "/v1/operator", Surface(Surface.CONTROL), '{"action":"nothing"}', Optional[String](token)))
        requests.append(rig.request("GET", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](token)))
        for request in requests:
            var answer = route(rig.api, request.copy())
            assert_false(Bool(answer.header("set-cookie")), request.method + " " + request.path + " with " + token)


# Proves: a signed-in user makes users and tokens through the gateway under their own name: the answers carry the one-time password (24
# characters) and the token (`hkt_...`), the list holds the users, and the audit holds the user's name as `by` and the user or the token
# as `subject`.
# Catches: an account made under another name, or a password that is not 24 characters.
def test_a_session_makes_users_and_tokens_under_its_own_name() raises:
    """Proves: carol and robot are made as alice, listed, and audited under `alice`."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    var made = post(rig, alice, String(USERS, "/Create"), '{"name":"carol"}')
    assert_equal(made.status, 200, made.text())
    assert_true('"name":"carol"' in made.text())
    assert_true('"mustChange":true' in made.text())
    assert_equal(between(made.text(), '"password":"', '"').byte_length(), 24)
    var token = post(rig, alice, String(TOKENS, "/Create"), '{"name":"robot"}')
    assert_equal(token.status, 200, token.text())
    assert_true(between(token.text(), '"secret":"', '"').startswith("hkt_"))
    var listed = post(rig, alice, String(USERS, "/List"), "{}")
    var names = names_in(listed.text())
    assert_equal(len(names), 6)
    var expected = List[String]()
    expected.append("alice")
    expected.append("bob")
    expected.append("carol")
    expected.append("dora")
    expected.append("late")
    expected.append("newbie")
    for n in range(6):
        assert_equal(names[n], expected[n])
    var audit = said(rig)
    assert_equal(audit[1][0], "alice")
    assert_equal(audit[1][1], "user_create")
    assert_equal(audit[1][2], "carol")
    assert_equal(audit[2][0], "alice")
    assert_equal(audit[2][1], "api_token_create")
    assert_equal(audit[2][2], "robot")


# Proves: a token of the tokens file makes a token for the user it names (`owner`) and with no owner is refused 400 `unknown_owner`; the
# stored token is a bearer acting as its owner (it creates a user, audited `by` alice with `api_token` robot, in `Audit.List`'s `byName` and
# `apiToken`); a revoked token is 401 `unauthorized`; the tokens file's token still calls.
# Catches: a stored token that acts as the operator, or one that still calls after its revoke.
def test_a_stored_token_calls_the_gateway_as_its_owner_until_it_is_revoked() raises:
    """Proves: robot acts as alice until revoked, and the operator's token is never affected."""
    var rig = world()
    var ownerless = bearer_post(rig, String(OPERATOR), String(TOKENS, "/Create"), '{"name":"robot"}')
    assert_equal(ownerless.status, 400)
    assert_equal(ownerless.text(), refusal("FAILED_PRECONDITION", "unknown_owner"))
    var made = bearer_post(rig, String(OPERATOR), String(TOKENS, "/Create"), '{"name":"robot","owner":"alice"}')
    assert_equal(made.status, 200, made.text())
    assert_true('"owner":"alice"' in made.text())
    assert_true('"createdBy":"operator"' in made.text())
    var secret = between(made.text(), '"secret":"', '"')
    var created = bearer_post(rig, secret, String(USERS, "/Create"), '{"name":"carol"}')
    assert_equal(created.status, 200, created.text())
    var revoked = bearer_post(rig, secret, String(TOKENS, "/Revoke"), '{"name":"robot"}')
    assert_equal(revoked.status, 200, revoked.text())
    var after = bearer_post(rig, secret, String(USERS, "/List"), "{}")
    assert_equal(after.status, 401)
    assert_equal(after.text(), refusal("UNAUTHENTICATED", "unauthorized"))
    var still = bearer_post(rig, String(OPERATOR), String(TOKENS, "/List"), "{}")
    assert_equal(still.status, 200)
    assert_true('"name":"operator"' in still.text())
    var lines = rig.fake.audit()
    assert_equal(len(lines), 3)
    assert_equal(lines[0].by, "operator")
    assert_equal(lines[0].action, "api_token_create")
    assert_false(Bool(lines[0].detail.api_token))
    assert_equal(lines[1].by, "alice")
    assert_equal(lines[1].action, "user_create")
    assert_equal(lines[1].detail.api_token.value(), "robot")
    assert_equal(lines[2].by, "alice")
    assert_equal(lines[2].action, "api_token_revoke")
    assert_equal(lines[2].detail.api_token.value(), "robot")
    var audit = bearer_post(rig, String(OPERATOR), "/hostkeeper.operator.v1.Audit/List", "{}")
    assert_equal(audit.status, 200, audit.text())
    assert_true('"byName":"alice"' in audit.text())
    assert_true('"apiToken":"robot"' in audit.text())
    assert_true('"byName":"operator"' in audit.text())


# Proves: the gateway words each refusal as its token and the HTTP status of the table: a name taken is 409 `name_taken`, a name that is
# no user's 404 `unknown_user`, CI's token 403 `forbidden`, and a reset of one's own password 400 `own_password`; none audits anything but
# the login.
# Catches: an account refusal worded as another code or status.
def test_the_gateway_words_each_refusal_as_its_token() raises:
    """Proves: four refusals with their status, code and token, and no extra audit line."""
    var rig = world()
    var taken = bearer_post(rig, String(OPERATOR), String(USERS, "/Create"), '{"name":"alice"}')
    assert_equal(taken.status, 409)
    assert_equal(taken.text(), refusal("ALREADY_EXISTS", "name_taken"))
    var unknown = bearer_post(rig, String(OPERATOR), String(USERS, "/Delete"), '{"name":"ghost"}')
    assert_equal(unknown.status, 404)
    assert_equal(unknown.text(), refusal("NOT_FOUND", "unknown_user"))
    var ci = bearer_post(rig, ci_token(), String(USERS, "/List"), "{}")
    assert_equal(ci.status, 403)
    assert_equal(ci.text(), refusal("PERMISSION_DENIED", "forbidden"))
    var alice = sign_in(rig, "alice", PASSWORD)
    var own = post(rig, alice, String(USERS, "/ResetPassword"), '{"name":"alice"}')
    assert_equal(own.status, 400)
    assert_equal(own.text(), refusal("FAILED_PRECONDITION", "own_password"))
    assert_equal(len(said(rig)), 1)


# Proves: a user who must still choose a password makes neither a user nor a token: 403 `password_change_required` on each, nothing audited
# but the login.
# Catches: an initial password that can make accounts.
def test_a_session_that_must_change_its_password_makes_no_user_and_no_token() raises:
    """Proves: Users.Create and ApiTokens.Create under a must-change session are 403 `password_change_required`."""
    var rig = world()
    var newbie = sign_in(rig, "newbie", PASSWORD)
    var paths = List[String]()
    paths.append(String(USERS, "/Create"))
    paths.append(String(TOKENS, "/Create"))
    var bodies = List[String]()
    bodies.append('{"name":"carol"}')
    bodies.append('{"name":"robot"}')
    for n in range(2):
        var sent = post(rig, newbie, paths[n], bodies[n])
        assert_equal(sent.status, 403, paths[n])
        assert_equal(sent.text(), refusal("PERMISSION_DENIED", "password_change_required"), paths[n])
    assert_equal(len(said(rig)), 1)


# Proves: a signed-in user disables and enables another through the gateway; the answers show the user as it is now (a false `enabled` is
# the default of a bool and left out), a session of the disabled user ends at once, and the audit holds `user_disable` then `user_enable`
# under alice with bob as the subject.
# Catches: a disabled user whose session lives on.
def test_a_session_disables_and_enables_another_user() raises:
    """Proves: bob's session is gone after the disable, and the two entries are alice's."""
    var rig = world()
    var alice = sign_in(rig, "alice", PASSWORD)
    var bob = sign_in(rig, "bob", PASSWORD)
    var off = post(rig, alice, String(USERS, "/Disable"), '{"name":"bob"}')
    assert_equal(off.status, 200, off.text())
    assert_true('"name":"bob"' in off.text())
    assert_false('"enabled"' in off.text())
    var gone = route(rig.api, page_request(rig, "GET", "/v1/session", Optional[Signed](bob.copy()), ""))
    assert_equal(gone.status, 401)
    var on = post(rig, alice, String(USERS, "/Enable"), '{"name":"bob"}')
    assert_equal(on.status, 200, on.text())
    assert_true('"enabled":true' in on.text())
    var users = List[Tuple[String, String, String]]()
    for entry in said(rig):
        if entry[1].startswith("user_"):
            users.append(entry.copy())
    assert_equal(len(users), 2)
    assert_equal(users[0][0], "alice")
    assert_equal(users[0][1], "user_disable")
    assert_equal(users[0][2], "bob")
    assert_equal(users[1][1], "user_enable")
    assert_equal(users[1][2], "bob")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
