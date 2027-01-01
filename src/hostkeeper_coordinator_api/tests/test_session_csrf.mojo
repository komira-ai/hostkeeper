# =============================================================================
# test_session_csrf.mojo -- a session cookie without its CSRF header is refused (the BRIEF test of step H11).
# =============================================================================
#
# Proves the one rule that refuses a session cookie without its CSRF header, `session_request_ok`, at the two routes that call it,
# `POST /v1/logout` and `POST /v1/password`: with the cookie and every other header right but no `x-hk-csrf`, or a wrong one, the answer
# is 403 `{"error":"csrf"}` with `Cache-Control: no-store`, nothing changes and the session is still open; with the right one the answer
# is 200 (logout clears the cookie); and `session_request_ok` is false for each missing part (CSRF header, origin, content type, host).
#
# Ports (the Rust has no test of this name; its assertions are in) `http_tests/login.rs::logout_ends_the_session_and_clears_the_cookie`
# (the forged logout) and `http_tests/password.rs::a_password_change_is_a_session_post_and_nothing_else` (the six mutations), under the
# new names below; the gateway's side of the rule (`PERMISSION_DENIED "csrf"`, HTTP 403 `{"code":"PERMISSION_DENIED","reason":"csrf"}`,
# `grpc/tests/sessions.rs::a_forged_session_call_is_refused_and_changes_nothing`) is asserted in test_gateway_sessions.
# No test sleeps; the sessions are in memory under the rig's wall clock.
# =============================================================================

"""What this file proves: a session cookie without its CSRF header is refused at logout and at a password change, and the gate's parts each count."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.login import session_request_ok
from hostkeeper_coordinator_api.login_testing import (
    NEW_PASSWORD,
    PASSWORD,
    Signed,
    change_body,
    page_post,
    remove_header,
    said,
    send,
    set_header,
    sign_in,
    with_users,
)
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.types import ApiRequest

comptime _CLEARED = "__Host-hk_session=; Max-Age=0; Secure; HttpOnly; SameSite=Strict; Path=/"
comptime _CSRF = '{"error":"csrf"}'


def _rig() raises -> ApiRig:
    var rig = ApiRig()
    with_users(rig)
    return rig^


def _post(session: Signed, path: String) -> ApiRequest:
    """The page's `POST` of `path` as `session` sends it: a body that is a good one for the route."""
    if path == "/v1/password":
        return session.post(path, change_body(PASSWORD, NEW_PASSWORD))
    return session.post(path, "{}")


def _paths() -> List[String]:
    var paths = List[String]()
    paths.append("/v1/logout")
    paths.append("/v1/password")
    return paths^


# Catches: a state-changing request a hostile page can cause with the cookie the browser attaches (CSRF).
def test_a_session_without_its_csrf_header_is_refused() raises:
    """Proves: a session cookie with every other header right and no `x-hk-csrf` is refused at logout and at a password change: 403 `csrf` with `Cache-Control: no-store` and `application/json`, the session is still open (the same CSRF token answers), nothing is audited beyond the login, and no password is hashed for it."""
    var paths = _paths()
    for i in range(len(paths)):
        var rig = _rig()
        var alice = sign_in(rig, "alice", PASSWORD)
        var before = rig.api.accounts.snapshot()
        var hashed = rig.api.passwords.verifies
        var request = _post(alice, paths[i])
        remove_header(request, "x-hk-csrf")
        var sent = send(rig, request^)
        assert_equal(sent.status, 403, paths[i])
        assert_equal(sent.text(), _CSRF)
        assert_equal(sent.header("cache-control").value(), "no-store")
        assert_equal(sent.header("content-type").value(), "application/json")
        assert_false(Bool(sent.header("set-cookie")), "the cookie is not cleared by a refused logout")
        assert_equal(rig.api.sessions.len(), 1)
        assert_equal(rig.api.passwords.verifies, hashed)
        assert_true(rig.api.accounts.snapshot() == before)
        assert_equal(len(said(rig)), 1)
        var still = send(rig, alice.get("/v1/session"))
        assert_equal(still.status, 200)
        assert_true(alice.csrf in still.text())


# Catches: a CSRF comparison that checks a prefix, accepts an empty value, or accepts any live session's token.
def test_a_session_with_a_wrong_csrf_header_is_refused() raises:
    """Proves: a session cookie with a wrong `x-hk-csrf` (another text, empty, the right one cut by a byte, the right one with a byte added, and the token of another user's session) is refused as one without, and the session stays."""
    var paths = _paths()
    for i in range(len(paths)):
        var rig = _rig()
        var alice = sign_in(rig, "alice", PASSWORD)
        var bob = sign_in(rig, "bob", PASSWORD)
        var wrong = List[String]()
        wrong.append("wrong")
        wrong.append("")
        wrong.append(String(unsafe_from_utf8=alice.csrf.as_bytes()[1:]))
        wrong.append(String(alice.csrf, "x"))
        wrong.append(bob.csrf.copy())
        for j in range(len(wrong)):
            var request = _post(alice, paths[i])
            set_header(request, "x-hk-csrf", wrong[j])
            var sent = send(rig, request^)
            assert_equal(sent.status, 403, String(paths[i], " ", j))
            assert_equal(sent.text(), _CSRF)
            assert_equal(sent.header("cache-control").value(), "no-store")
        assert_equal(rig.api.sessions.len(), 2)
        assert_equal(send(rig, alice.get("/v1/session")).status, 200)


# Catches: a gate that refuses the right token, so no one could sign out or change a password.
def test_a_session_with_the_right_csrf_header_is_served() raises:
    """Proves: with the right `x-hk-csrf` the same post is served: logout is 200 `{}` with the clearing cookie and ends the session; a password change is 200 and answers the session with the same CSRF token."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var out = send(rig, alice.post("/v1/logout", "{}"))
    assert_equal(out.status, 200)
    assert_equal(out.text(), "{}")
    assert_equal(out.header("set-cookie").value(), _CLEARED)
    assert_equal(rig.api.sessions.len(), 0)
    var bob = sign_in(rig, "bob", PASSWORD)
    var changed = send(rig, bob.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(changed.status, 200)
    assert_equal(changed.text(), String('{"username":"bob","csrf":"', bob.csrf, '","must_change":false}'))


# Catches: a route that parses an unauthenticated body first, which tells a page what the server would have taken.
def test_the_csrf_check_comes_before_the_body_is_read() raises:
    """Proves: the CSRF check comes before the body is read: a post with no CSRF header and a body that is not JSON is 403 `csrf`, not 400 `bad_request`, and a post with no session at all is 401 `sign_in_required` whatever its headers."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var paths = _paths()
    for i in range(len(paths)):
        var request = alice.post(paths[i], "not json")
        remove_header(request, "x-hk-csrf")
        var sent = send(rig, request^)
        assert_equal(sent.status, 403, paths[i])
        assert_equal(sent.text(), _CSRF)
        var anonymous = send(rig, page_post(paths[i], Optional[Signed](), "not json"))
        assert_equal(anonymous.status, 401, paths[i])
        assert_equal(anonymous.text(), '{"error":"sign_in_required"}')


# Catches: a browser's ambient cookie that a bearer's request is also judged by.
def test_a_cookie_beside_a_bearer_is_no_session_for_a_session_post() raises:
    """Proves: the cookie is not read beside an `Authorization` header, so a post with the cookie, the right CSRF header and a bearer is 401 `sign_in_required` and the session is not ended."""
    var paths = _paths()
    for i in range(len(paths)):
        var rig = _rig()
        var alice = sign_in(rig, "alice", PASSWORD)
        var request = _post(alice, paths[i])
        set_header(request, "authorization", "Bearer anything")
        var sent = send(rig, request^)
        assert_equal(sent.status, 401, paths[i])
        assert_equal(sent.text(), '{"error":"sign_in_required"}')
        assert_equal(rig.api.sessions.len(), 1)


# Catches: a gate that passes when one of its three parts is missing.
def test_session_request_ok_is_false_for_each_missing_part() raises:
    """Proves: `session_request_ok` is true for the page's post and false for each part left out or wrong: no CSRF header, another token, another origin, `Sec-Fetch-Site: cross-site`, no content type, a media type that is not JSON, and an origin when the request has no host."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var good = alice.post("/v1/logout", "{}")
    assert_true(session_request_ok(good.copy(), alice.csrf))
    assert_false(session_request_ok(good.copy(), "another token"))
    var names = List[String]()
    var values = List[Optional[String]]()
    names.append("x-hk-csrf")
    values.append(Optional[String]())
    names.append("origin")
    values.append(Optional[String]("https://evil.test"))
    names.append("sec-fetch-site")
    values.append(Optional[String]("cross-site"))
    names.append("content-type")
    values.append(Optional[String]())
    names.append("content-type")
    values.append(Optional[String]("text/plain"))
    names.append("host")
    values.append(Optional[String]())
    for i in range(len(names)):
        var request = good.copy()
        remove_header(request, names[i])
        if values[i]:
            set_header(request, names[i], values[i].value())
        assert_false(session_request_ok(request^, alice.csrf), names[i])
    var no_origin = good.copy()
    remove_header(no_origin, "origin")
    remove_header(no_origin, "sec-fetch-site")
    assert_true(session_request_ok(no_origin^, alice.csrf), "a client with no browser headers passes")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
