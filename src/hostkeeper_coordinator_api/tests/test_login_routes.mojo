# =============================================================================
# test_login_routes.mojo -- the sign-in routes: `POST /v1/login`, `GET /v1/session`, `POST /v1/logout` and the method rule of the four.
# =============================================================================
#
# Proves `login_routes.login_answer` for the login, the session and the logout, through the rig and the requests a browser sends:
# the cookie of the design, the one answer for every wrong login, the lock and the hash cap, the body rules, the CSRF refusal of a
# login, the last sign-in and the stronger hash, the store and the audit that cannot write, a user changed while the password is hashed,
# the session answer and its deadlines, the logout, and the method of each route. The change of a password is in
# test_login_routes_1; the session post's CSRF gate is in test_session_csrf.
#
# Ports, under their Rust names, the 17 tests of `http_tests/login.rs`: `a_login_sets_the_cookie_of_the_design_and_answers_the_csrf_token`,
# `every_wrong_login_is_the_same_answer_and_spends_one_verify`, `a_voided_initial_password_is_refused_as_every_wrong_login_is`,
# `the_fifth_failure_locks_the_name_and_the_lock_ends_by_the_clock`, `a_login_with_no_free_hash_slot_is_told_to_try_later`,
# `a_body_that_is_not_a_login_is_a_bad_request`, `a_login_from_another_site_is_refused_as_csrf`,
# `a_login_stores_the_last_sign_in_and_a_stronger_hash`, `a_failure_the_audit_cannot_record_is_still_refused_and_counted`,
# `a_store_that_cannot_write_refuses_the_login`, `a_login_that_cannot_be_audited_or_given_a_session_is_refused`,
# `a_user_changed_while_the_password_is_hashed_gets_no_session`, `a_password_stored_after_the_checks_is_not_undone_by_a_rehash`,
# `the_session_route_answers_a_live_session_and_no_other`, `logout_ends_the_session_and_clears_the_cookie`,
# `a_logout_that_cannot_be_audited_still_ends_the_session`, and the method half of
# `the_routes_take_their_own_method_and_the_private_surface_only` (here `the_routes_take_their_own_method`; its surface half, the heartbeat
# surface and a coordinator with no sign-in answering the four paths as any unknown path, is the router's and is asserted in
# test_plain_routes).
#
# Differences from the Rust, each tested:
#   * The hooks `when_hashed` and `when_checked` are the `LoginHooks` the test hands to `send_with` (`Doing`, login_testing).
#   * The sessions and the failed logins are in memory: a restart signs every operator out (`a_restart_signs_every_operator_out`).
#   * "a store that cannot write" is the fake refusing every commit (`fake.fail()`); the Rust refuses the accounts' commits alone, and
#     the audit of that path is never reached, so the assertions are the Rust's.
# The sessions and the limiter read the WALL clock, which `rig.at()` moves with the coordinator's; no test waits on a clock.
# =============================================================================

"""What this file proves: the login, session and logout routes and the method rule of the four sign-in routes, answered byte for byte."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_coordinator_api.limits import COOKIE_NAME
from hostkeeper_coordinator_api.login import admit
from hostkeeper_coordinator_api.login_routes import is_route
from hostkeeper_coordinator_api.login_testing import (
    Doing,
    HOST,
    HOUR,
    NEW_PASSWORD,
    PASSWORD,
    START,
    Said,
    Signed,
    cheap_hash,
    credentials,
    page_post,
    remove_header,
    said,
    send,
    send_with,
    set_header,
    sign_in,
    void_initial,
    with_users,
)
from hostkeeper_coordinator_api.passwords import HashSlots, PasswordSettings, Passwords, StoredHash, Verdict
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime _ATTRIBUTES = "Secure; HttpOnly; SameSite=Strict; Path=/"
comptime _CLEARED = "__Host-hk_session=; Max-Age=0; Secure; HttpOnly; SameSite=Strict; Path=/"


def _rig() raises -> ApiRig:
    """A rig with the users of the Rust `World`: alice and bob, dora (disabled), newbie (an initial password good for an hour) and late
    (an initial password whose hour has passed)."""
    var rig = ApiRig()
    with_users(rig)
    return rig^


def _error(code: String) -> String:
    return String('{"error":"', code, '"}')


def _session(name: String, csrf: String, must_change: Bool) -> String:
    """The JSON of a session answer with no deadline."""
    return String('{"username":"', name, '","csrf":"', csrf, '","must_change":', "true" if must_change else "false", "}")


def _with_deadline(name: String, csrf: String, until: UInt64) -> String:
    """The JSON of a session answer that must change its password by `until`."""
    return String('{"username":"', name, '","csrf":"', csrf, '","must_change":true,"must_change_until":', until, "}")


def _said(by: String, action: String, subject: Optional[String] = Optional[String]()) -> Said:
    return Said(by, action, subject, Optional[String]())


def _login(mut rig: ApiRig, name: String, password: String) -> ApiResponse:
    return send(rig, page_post("/v1/login", Optional[Signed](), credentials(name, password)))


def _count(response: ApiResponse, name: String) -> Int:
    """How many headers named `name` the answer carries."""
    var n = 0
    for i in range(len(response.headers)):
        if response.headers[i].name == name:
            n += 1
    return n


def _same(got: List[Said], want: List[Said]) -> Bool:
    return got == want


def _id_of(response: ApiResponse) raises -> String:
    """The value of the cookie a login set."""
    var set = response.header("set-cookie").value()
    var prefix = String(COOKIE_NAME, "=")
    assert_true(set.startswith(prefix))
    var parts = set.split("; ")
    var first = String(parts[0])
    return String(unsafe_from_utf8=first.as_bytes()[len(prefix.as_bytes()) :])


def _csrf_of(response: ApiResponse) -> String:
    """The `csrf` of a session answer: the text between `"csrf":"` and the next quote."""
    var text = response.text()
    var parts = text.split('"csrf":"')
    var rest = String(parts[1])
    var end = String(rest.split('"')[0])
    return end^


# Catches: a cookie without `Secure`, `HttpOnly` or `SameSite=Strict`, a `Max-Age` on a login, two cookies, or a source with a port.
def test_a_login_sets_the_cookie_of_the_design_and_answers_the_csrf_token() raises:
    """Proves: a login sets the cookie with exactly the attributes of the design and no other, answers the user's name, the session's CSRF token and `must_change`, is not cached, and is on the audit as the user's `login` with the peer's address, without its port, when the listener knew it."""
    var rig = _rig()
    var sent = _login(rig, "alice", PASSWORD)
    assert_equal(sent.status, 200)
    var id = _id_of(sent)
    assert_equal(len(id.as_bytes()), 43)
    assert_equal(sent.header("set-cookie").value(), String(COOKIE_NAME, "=", id, "; ", _ATTRIBUTES))
    assert_equal(_count(sent, "set-cookie"), 1)
    assert_equal(sent.header("cache-control").value(), "no-store")
    assert_equal(sent.header("content-type").value(), "application/json")
    var csrf = _csrf_of(sent)
    assert_equal(len(csrf.as_bytes()), 43)
    assert_true(csrf != id)
    assert_equal(sent.text(), _session("alice", csrf, False))
    var want = List[Said]()
    want.append(_said("alice", "login"))
    assert_true(_same(said(rig), want))
    var from_peer = page_post("/v1/login", Optional[Signed](), credentials("bob", PASSWORD))
    from_peer.peer = Peer(Optional[List[UInt8]](), Optional[String]("192.0.2.7:51000"))
    assert_equal(send(rig, from_peer^).status, 200)
    assert_equal(said(rig)[1].source.value(), "192.0.2.7")


# Catches: a source cut at a colon that is not a port's, or an invented source.
def test_a_peer_address_without_a_port_is_the_source_as_given() raises:
    """Proves: a peer whose address has no port is the audit's source as given, and a login with no peer address has no source."""
    var rig = _rig()
    var request = page_post("/v1/login", Optional[Signed](), credentials("alice", PASSWORD))
    request.peer = Peer(Optional[List[UInt8]](), Optional[String]("192.0.2.9"))
    assert_equal(send(rig, request^).status, 200)
    assert_equal(said(rig)[0].source.value(), "192.0.2.9")
    assert_equal(send(rig, page_post("/v1/login", Optional[Signed](), credentials("bob", PASSWORD))).status, 200)
    assert_false(Bool(said(rig)[1].source))


# Catches: a refusal that tells a stranger from a wrong password, by its bytes or by the work it did.
def test_every_wrong_login_is_the_same_answer_and_spends_one_verify() raises:
    """Proves: an unknown name, a wrong password, a disabled user and an initial password past its hour are answered with the same status, headers and bytes, each spent exactly one password verify (the count, not the time), and none made a session. The first failure of each name is on the audit as `login_failed` by `coordinator` about the name."""
    var rig = _rig()
    var names = List[String]()
    names.append("nobody")
    names.append("alice")
    names.append("dora")
    names.append("late")
    var passwords = List[String]()
    passwords.append(PASSWORD)
    passwords.append("not the password")
    passwords.append(PASSWORD)
    passwords.append(PASSWORD)
    var answers = List[ApiResponse]()
    for i in range(len(names)):
        var before = rig.api.passwords.verifies
        answers.append(_login(rig, names[i], passwords[i]))
        assert_equal(rig.api.passwords.verifies - before, UInt64(1), names[i])
    for i in range(len(answers)):
        assert_equal(answers[i].status, 401)
        assert_equal(answers[i].text(), _error("invalid_credentials"))
        assert_true(answers[i].headers == answers[0].headers)
        assert_true(answers[i].body == answers[0].body)
        assert_false(Bool(answers[i].header("set-cookie")))
    assert_equal(rig.api.sessions.len(), 0)
    var want = List[Said]()
    want.append(_said("coordinator", "login_failed", Optional[String]("nobody")))
    want.append(_said("coordinator", "login_failed", Optional[String]("alice")))
    want.append(_said("coordinator", "login_failed", Optional[String]("dora")))
    want.append(_said("coordinator", "login_failed", Optional[String]("late")))
    assert_true(_same(said(rig), want))


# Catches: a voided credential that is told from an unknown name, or that still signs in.
def test_a_voided_initial_password_is_refused_as_every_wrong_login_is() raises:
    """Proves: a user whose initial password was voided is refused with the right password as every wrong login is (401, the bytes and the headers of an unknown name's answer, one verify), and gets no session."""
    var rig = _rig()
    var unknown = _login(rig, "nobody", PASSWORD)
    void_initial(rig.api.accounts, "alice")
    var before = rig.api.passwords.verifies
    var sent = _login(rig, "alice", PASSWORD)
    assert_equal(rig.api.passwords.verifies - before, UInt64(1))
    assert_equal(sent.status, 401)
    assert_true(sent.body == unknown.body)
    assert_true(sent.headers == unknown.headers)
    assert_equal(rig.api.sessions.len(), 0)


# Catches: a lock that ends early or late by a second, a hash spent on a locked name, a success that does not clear the count.
def test_the_fifth_failure_locks_the_name_and_the_lock_ends_by_the_clock() raises:
    """Proves: the fifth failure of a name locks it: the audit holds the first failure and the lock and not the failures between; a login of the locked name, with the right password, is 429 `try_later` and starts no hash; the lock ends by the clock, at its last second and not before; after a success four more failures do not lock."""
    var rig = _rig()
    for _ in range(5):
        assert_equal(_login(rig, "alice", "not the password").status, 401)
    var before = rig.api.passwords.verifies
    var locked = _login(rig, "alice", PASSWORD)
    assert_equal(locked.status, 429)
    assert_equal(locked.text(), _error("try_later"))
    assert_equal(rig.api.passwords.verifies, before)
    rig.at(START + 899)
    assert_equal(_login(rig, "alice", PASSWORD).status, 429)
    rig.at(START + 900)
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)
    var want = List[Said]()
    want.append(_said("coordinator", "login_failed", Optional[String]("alice")))
    want.append(_said("coordinator", "login_locked", Optional[String]("alice")))
    want.append(_said("alice", "login"))
    assert_true(_same(said(rig), want))
    for _ in range(4):
        _ = _login(rig, "alice", "not the password")
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)


# Catches: a busy cap answered as a wrong password (a lock for an honest user), or a hash made past the cap.
def test_a_login_with_no_free_hash_slot_is_told_to_try_later() raises:
    """Proves: a login that finds every hash slot taken is 429 `try_later`, starts no hash and counts no failure; with the slot given back it is answered."""
    var rig = _rig()
    rig.api.slots = HashSlots(1)
    var slot = admit(rig.api, "someone")
    var before = rig.api.passwords.verifies
    var sent = _login(rig, "alice", PASSWORD)
    assert_equal(sent.status, 429)
    assert_equal(sent.text(), _error("try_later"))
    assert_equal(rig.api.passwords.verifies, before)
    assert_equal(rig.api.limiter.tracked(), 0)
    slot.release()
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)


# Catches: a malformed login that spends a hash, a count or an audit line, or a body limit that is not held.
def test_a_body_that_is_not_a_login_is_a_bad_request() raises:
    """Proves: a body that is not a login is a 400 `bad_request` that starts no hash, counts nothing and makes no session: not JSON, a missing key, an extra key, a name that breaks the grammar (capitals, empty, 33 bytes), no password, a password over 256 bytes, and a body over 4 KiB; nothing is audited."""
    var rig = _rig()
    var bodies = List[String]()
    bodies.append("not json")
    bodies.append('{"username":"alice"}')
    bodies.append('{"username":"alice","password":"x","more":1}')
    bodies.append(credentials("Alice", PASSWORD))
    bodies.append(credentials("", PASSWORD))
    bodies.append(credentials("a" * 33, PASSWORD))
    bodies.append(credentials("alice", ""))
    bodies.append(credentials("alice", "p" * 257))
    bodies.append(String('{"username":"alice","password":"', "p" * 4096, '"}'))
    for i in range(len(bodies)):
        var sent = send(rig, page_post("/v1/login", Optional[Signed](), bodies[i]))
        assert_equal(sent.status, 400, String(i))
        assert_equal(sent.text(), _error("bad_request"))
    assert_equal(rig.api.passwords.verifies, UInt64(0))
    assert_equal(rig.api.limiter.tracked(), 0)
    assert_equal(rig.api.sessions.len(), 0)
    assert_equal(len(said(rig)), 0)


# Catches: an off-by-one that refuses the longest name or password a user may have.
def test_the_longest_name_and_password_are_not_a_bad_request() raises:
    """Proves: a password of exactly 256 bytes and a name of exactly 32 bytes are not refused as a bad body (the boundary of the two rules)."""
    var rig = _rig()
    var sent = send(rig, page_post("/v1/login", Optional[Signed](), credentials("a" * 32, "p" * 256)))
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(rig.api.passwords.verifies, UInt64(1))


# Catches: a login that takes a cross-site form post, or a refusal of `hk` and scripts that send no browser headers.
def test_a_login_from_another_site_is_refused_as_csrf() raises:
    """Proves: a login from another site is refused 403 `csrf` before the body is read: another `Origin`, the origin `null`, `Sec-Fetch-Site: cross-site`, a body that says it is not JSON, none; an `Origin` when the request names no host; none starts a hash or makes a session. The same body with the JSON type in capitals and a charset, and a client with no browser headers at all, is a login."""
    var rig = _rig()
    var body = credentials("alice", PASSWORD)
    var names = List[String]()
    var values = List[Optional[String]]()
    names.append("origin")
    values.append(Optional[String]("https://evil.test"))
    names.append("origin")
    values.append(Optional[String]("null"))
    names.append("sec-fetch-site")
    values.append(Optional[String]("cross-site"))
    names.append("content-type")
    values.append(Optional[String]("text/plain"))
    names.append("content-type")
    values.append(Optional[String]())
    for i in range(len(names)):
        var request = page_post("/v1/login", Optional[Signed](), body)
        remove_header(request, names[i])
        if values[i]:
            set_header(request, names[i], values[i].value())
        var sent = send(rig, request^)
        assert_equal(sent.status, 403, names[i])
        assert_equal(sent.text(), _error("csrf"))
    var no_host = List[Header]()
    no_host.append(Header("origin", String("https://", HOST)))
    no_host.append(Header("content-type", "application/json"))
    var bare = ApiRequest(
        "POST", "/v1/login", Surface(Surface.CONTROL), List[UInt8](body.as_bytes()), no_host^
    )
    assert_equal(send(rig, bare^).status, 403)
    assert_equal(rig.api.passwords.verifies, UInt64(0))
    assert_equal(rig.api.sessions.len(), 0)
    var loud = page_post("/v1/login", Optional[Signed](), body)
    set_header(loud, "content-type", "Application/JSON; charset=utf-8")
    assert_equal(send(rig, loud^).status, 200)
    var plain_headers = List[Header]()
    plain_headers.append(Header("content-type", "application/json"))
    var plain = ApiRequest("POST", "/v1/login", Surface(Surface.CONTROL), List[UInt8](body.as_bytes()), plain_headers^)
    assert_equal(send(rig, plain^).status, 200)


# Catches: a hash that is never strengthened, a rehash that does not verify, or a last sign-in stamped in the wrong clock.
def test_a_login_stores_the_last_sign_in_and_a_stronger_hash() raises:
    """Proves: a login of a user whose stored hash is weaker than the settings stores a new hash of the password under the settings, and the user's last sign-in time by the wall clock; the password still works under the new hash."""
    var setup = RigSetup()
    setup.passwords = PasswordSettings(16, 1, 1, 12)
    var rig = ApiRig(setup^)
    with_users(rig)
    rig.at(START + 5)
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)
    var alice = rig.api.accounts.snapshot().user("alice").value().copy()
    assert_equal(alice.last_login_at.value(), UNIX + UInt64(START + 5))
    assert_true(alice.hash.startswith("$argon2id$v=19$m=16,t=1,p=1$"), alice.hash)
    var stronger = Passwords.new(PasswordSettings(16, 1, 1, 12))
    var verdict = stronger.verify(PASSWORD, StoredHash(alice.hash))
    assert_equal(verdict.kind, Verdict.RIGHT)
    assert_false(Bool(verdict.rehash))


# Catches: an account stamped with the seconds since the coordinator started.
def test_a_login_stamps_the_wall_clock_second() raises:
    """Proves: the last sign-in is the WALL clock's second: with the wall clock stepped to a second the coordinator's clock never reached, the user's `last_login_at` is that second."""
    var rig = _rig()
    rig.unix.set(UNIX + 123456)
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)
    assert_equal(rig.api.accounts.snapshot().user("alice").value().last_login_at.value(), UNIX + 123456)
    assert_equal(rig.api.now(), UInt64(1000))


# Catches: a refusal that turns into a 500 when the audit is down, or a failure that is not counted while it is.
def test_a_failure_the_audit_cannot_record_is_still_refused_and_counted() raises:
    """Proves: a failed login whose audit entry cannot be written is still refused as any wrong login is, and still counted: the audit is not what the refusal waits for."""
    var rig = _rig()
    rig.fake.fail()
    var sent = _login(rig, "alice", "not the password")
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(rig.api.limiter.tracked(), 1)
    rig.fake.heal()
    assert_equal(len(said(rig)), 0)


# Catches: a session handed out for a login whose last sign-in could not be stored.
def test_a_store_that_cannot_write_refuses_the_login() raises:
    """Proves: a store that cannot write refuses the login 503 `store_unreachable`: no cookie, no session, nothing on the audit; once it can, the login is made."""
    var rig = _rig()
    rig.fake.fail()
    var sent = _login(rig, "alice", PASSWORD)
    assert_equal(sent.status, 503)
    assert_equal(sent.text(), _error("store_unreachable"))
    assert_false(Bool(sent.header("set-cookie")))
    assert_equal(rig.api.sessions.len(), 0)
    assert_equal(len(said(rig)), 0)
    rig.fake.heal()
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)


# Catches: a session left open for a login that was never audited, or an audit line for a login that got no session.
def test_a_login_that_cannot_be_audited_or_given_a_session_is_refused() raises:
    """Proves: a login whose audit entry cannot be written is 500 `internal`, sets no cookie and leaves no session behind; a login whose session cannot get random bytes is 500 `internal` and audits nothing."""
    var rig = _rig()
    rig.fake.refuse_lines(audit_failure())
    var sent = _login(rig, "alice", PASSWORD)
    assert_equal(sent.status, 500)
    assert_equal(sent.text(), _error("internal"))
    assert_false(Bool(sent.header("set-cookie")))
    assert_equal(rig.api.sessions.len(), 0, "the session was ended")
    var setup = RigSetup()
    setup.random = ApiRandom.failing()
    var blind = ApiRig(setup^)
    with_users(blind)
    var none = _login(blind, "alice", PASSWORD)
    assert_equal(none.status, 500)
    assert_equal(none.text(), _error("internal"))
    assert_equal(len(said(blind)), 0)


# Catches: a session for a user disabled mid-login, or a failure counted against a user who typed the right password.
def test_a_user_changed_while_the_password_is_hashed_gets_no_session() raises:
    """Proves: a user disabled, or given another password, while the password was being hashed gets no session and is not counted as a failure: the password was right when the hash began."""
    var rig = _rig()
    var disable = Doing.disabling("alice", Doing.HASHED)
    var sent = send_with(rig, page_post("/v1/login", Optional[Signed](), credentials("alice", PASSWORD)), disable)
    assert_equal(disable.ran, 1)
    assert_false(disable.failed)
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(rig.api.sessions.len(), 0)
    assert_equal(rig.api.limiter.tracked(), 0)
    var other = Doing.rehashing("bob", cheap_hash(NEW_PASSWORD), Doing.HASHED)
    var bob = send_with(rig, page_post("/v1/login", Optional[Signed](), credentials("bob", PASSWORD)), other)
    assert_equal(other.ran, 1)
    assert_false(other.failed)
    assert_equal(bob.status, 401)
    assert_equal(rig.api.sessions.len(), 0)


# Catches: a login that undoes a password change that landed between its checks and its write.
def test_a_password_stored_after_the_checks_is_not_undone_by_a_rehash() raises:
    """Proves: a password stored by another request after the login's checks passed and before its write is not overwritten by the login's rehash or its last sign-in time: the compare is made in the store's own step, the login is refused, and no session is made."""
    var setup = RigSetup()
    setup.passwords = PasswordSettings(16, 1, 1, 12)
    var rig = ApiRig(setup^)
    with_users(rig)
    var other = cheap_hash(NEW_PASSWORD)
    var hook = Doing.rehashing("alice", other, Doing.CHECKED)
    var sent = send_with(rig, page_post("/v1/login", Optional[Signed](), credentials("alice", PASSWORD)), hook)
    assert_equal(hook.ran, 1)
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(rig.api.sessions.len(), 0)
    var alice = rig.api.accounts.snapshot().user("alice").value().copy()
    assert_equal(alice.hash, other)
    assert_false(Bool(alice.last_login_at))


# Catches: a session that outlives its deadline, an idle deadline that does not slide, or a cookie honoured beside a bearer.
def test_the_session_route_answers_a_live_session_and_no_other() raises:
    """Proves: `GET /v1/session` answers a live session's user, CSRF token and `must_change` with the cookie alone (no CSRF header), the deadline only for a session that must change its password, and 401 `sign_in_required` for no cookie, an unknown one, one of 129 bytes, an `Authorization` header (the cookie is not read beside a bearer), and a session past its idle or absolute deadline; each use pushes the idle deadline out, and the absolute deadline holds at 43199 seconds and ends the session at 43200."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var sent = send(rig, alice.get("/v1/session"))
    assert_equal(sent.status, 200)
    assert_equal(sent.text(), _session("alice", alice.csrf, False))
    assert_equal(sent.header("cache-control").value(), "no-store")
    assert_false(Bool(sent.header("set-cookie")))
    var newbie = sign_in(rig, "newbie", PASSWORD)
    assert_equal(send(rig, newbie.get("/v1/session")).text(), _with_deadline("newbie", newbie.csrf, UNIX + UInt64(START + HOUR)))
    var signed_out = _error("sign_in_required")
    var none = ApiRequest("GET", "/v1/session", Surface(Surface.CONTROL))
    var unknown = Signed("x" * 43, "")
    var long = Signed("x" * 129, "")
    var refused = List[ApiRequest]()
    refused.append(none^)
    refused.append(unknown.get("/v1/session"))
    refused.append(long.get("/v1/session"))
    for i in range(len(refused)):
        var answer = send(rig, refused[i].copy())
        assert_equal(answer.status, 401)
        assert_equal(answer.text(), signed_out)
    var beside = alice.get("/v1/session")
    set_header(beside, "authorization", "Bearer anything")
    assert_equal(send(rig, beside^).text(), signed_out)
    rig.at(START + 1799)
    assert_equal(send(rig, alice.get("/v1/session")).status, 200)
    rig.at(START + 1799 + 1799)
    assert_equal(send(rig, alice.get("/v1/session")).status, 200)
    rig.at(START + 1799 + 1799 + 1800)
    assert_equal(send(rig, alice.get("/v1/session")).text(), signed_out)
    var start = START + 1799 + 1799 + 1800
    var bob = sign_in(rig, "bob", PASSWORD)
    var now = start
    while now + 1500 < start + 43199:
        now += 1500
        rig.at(now)
        assert_equal(send(rig, bob.get("/v1/session")).status, 200)
    rig.at(start + 43199)
    assert_equal(send(rig, bob.get("/v1/session")).status, 200)
    rig.at(start + 43200)
    assert_equal(send(rig, bob.get("/v1/session")).text(), signed_out)


# Catches: a logout that leaves the session open, a cookie that is not cleared, or a logout of someone else's cookie by a forged post.
def test_logout_ends_the_session_and_clears_the_cookie() raises:
    """Proves: logout ends the session and tells the browser to drop the cookie; a wrong CSRF header is 403 `csrf` and the session stays; it is audited as the user's `logout`, a session that must still change its password may log out, and a second logout of the same cookie is 401 `sign_in_required`."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var forged = alice.post("/v1/logout", "{}")
    set_header(forged, "x-hk-csrf", "wrong")
    var refused = send(rig, forged^)
    assert_equal(refused.status, 403)
    assert_equal(refused.text(), _error("csrf"))
    assert_equal(send(rig, alice.get("/v1/session")).status, 200)
    var sent = send(rig, alice.post("/v1/logout", "{}"))
    assert_equal(sent.status, 200)
    assert_equal(sent.header("set-cookie").value(), _CLEARED)
    assert_equal(sent.header("cache-control").value(), "no-store")
    assert_equal(sent.text(), "{}")
    var again = send(rig, alice.post("/v1/logout", "{}"))
    assert_equal(again.status, 401)
    assert_equal(again.text(), _error("sign_in_required"))
    assert_equal(send(rig, alice.get("/v1/session")).status, 401)
    var newbie = sign_in(rig, "newbie", PASSWORD)
    assert_equal(send(rig, newbie.post("/v1/logout", "{}")).status, 200)
    var want = List[Said]()
    want.append(_said("alice", "login"))
    want.append(_said("alice", "logout"))
    want.append(_said("newbie", "login"))
    want.append(_said("newbie", "logout"))
    assert_true(_same(said(rig), want))


# Catches: a session kept open because the audit of its end failed, so a signed-out browser is still signed in.
def test_a_logout_that_cannot_be_audited_still_ends_the_session() raises:
    """Proves: a logout the audit cannot record still ends the session, and answers 200."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    rig.fake.fail()
    var sent = send(rig, alice.post("/v1/logout", "{}"))
    assert_equal(sent.status, 200)
    assert_equal(rig.api.sessions.len(), 0)


# Catches: a `GET` that logs out, or a `POST` of the session route that is answered.
def test_the_routes_take_their_own_method() raises:
    """Proves: the sign-in routes take their own method only: any other is 405 `method_not_allowed` with no cache, with or without a session."""
    var rig = _rig()
    var methods = List[String]()
    var paths = List[String]()
    methods.append("GET")
    paths.append("/v1/login")
    methods.append("GET")
    paths.append("/v1/logout")
    methods.append("POST")
    paths.append("/v1/session")
    methods.append("GET")
    paths.append("/v1/password")
    methods.append("PUT")
    paths.append("/v1/login")
    methods.append("DELETE")
    paths.append("/v1/session")
    for i in range(len(methods)):
        var sent = send(rig, ApiRequest(methods[i], paths[i], Surface(Surface.CONTROL)))
        assert_equal(sent.status, 405, String(methods[i], " ", paths[i]))
        assert_equal(sent.text(), _error("method_not_allowed"))
        assert_equal(sent.header("cache-control").value(), "no-store")
    var alice = sign_in(rig, "alice", PASSWORD)
    var get_logout = alice.get("/v1/logout")
    assert_equal(send(rig, get_logout^).status, 405)
    assert_equal(send(rig, alice.get("/v1/session")).status, 200, "the wrong method did not end the session")


# Catches: a route table that answers `/v1/login/` or `/v1/Login`, or one that misses a route of the four.
def test_is_route_names_the_four_paths_and_nothing_else() raises:
    """Proves: `is_route` is true for exactly the four paths (the path, not the query), and false for a longer or shorter path, another case and the empty path."""
    assert_true(is_route("/v1/login"))
    assert_true(is_route("/v1/logout"))
    assert_true(is_route("/v1/session"))
    assert_true(is_route("/v1/password"))
    assert_false(is_route("/v1/login/"))
    assert_false(is_route("/v1/Login"))
    assert_false(is_route("/v1/loginx"))
    assert_false(is_route("/v1/status"))
    assert_false(is_route("/v1"))
    assert_false(is_route(""))


# Catches: a name, a password or a hash that leaks into an error body or its headers (the Rust test `a_sign_in_prints_no_secret`'s intent).
def test_an_error_answer_says_nothing_of_the_name_the_password_or_the_hash() raises:
    """Proves: every error of a login is exactly `{"error":"<code>"}` and says nothing of the name, the password or the stored hash: a wrong password, a locked name, a bad body, a store that cannot write; each is compared whole."""
    var rig = _rig()
    var wrong = _login(rig, "alice", "hunter2 hunter2 hunter2")
    assert_equal(wrong.text(), '{"error":"invalid_credentials"}')
    var hash = rig.api.accounts.snapshot().user("alice").value().hash.copy()
    for i in range(len(wrong.headers)):
        assert_false("alice" in wrong.headers[i].value)
        assert_false("hunter2" in wrong.headers[i].value)
        assert_false(hash in wrong.headers[i].value)
    for _ in range(4):
        _ = _login(rig, "alice", "hunter2 hunter2 hunter2")
    var locked = _login(rig, "alice", "hunter2 hunter2 hunter2")
    assert_equal(locked.text(), '{"error":"try_later"}')
    var bad = send(rig, page_post("/v1/login", Optional[Signed](), '{"username":"alice","password":"hunter2","more":1}'))
    assert_equal(bad.text(), '{"error":"bad_request"}')
    rig.fake.fail()
    var down = _login(rig, "bob", PASSWORD)
    assert_equal(down.text(), '{"error":"store_unreachable"}')
    rig.fake.heal()


# Catches: a restart that keeps a session it has no record of, or one that fails on the old cookie instead of refusing it.
def test_a_restart_signs_every_operator_out() raises:
    """Proves: the sessions are held in memory: a coordinator restarted over the same store starts with no session, so a cookie that was live is 401 `sign_in_required` (the difference from the Rust, whose sessions are database rows)."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    assert_equal(send(rig, alice.get("/v1/session")).status, 200)
    rig.restart()
    assert_equal(rig.api.sessions.len(), 0)
    var after = send(rig, alice.get("/v1/session"))
    assert_equal(after.status, 401)
    assert_equal(after.text(), _error("sign_in_required"))


# Catches: a failed-login line that cannot be told from which address it came, which is what the line is for.
def test_a_failure_is_audited_with_the_peer_address() raises:
    """Proves: a failed login is audited with the peer's address as its source, a lock too, and a failure counted between is not audited."""
    var rig = _rig()
    for _ in range(5):
        var request = page_post("/v1/login", Optional[Signed](), credentials("alice", "not the password"))
        request.peer = Peer(Optional[List[UInt8]](), Optional[String]("198.51.100.4:40000"))
        assert_equal(send(rig, request^).status, 401)
    var lines = said(rig)
    assert_equal(len(lines), 2)
    assert_equal(lines[0].action, "login_failed")
    assert_equal(lines[0].source.value(), "198.51.100.4")
    assert_equal(lines[1].action, "login_locked")
    assert_equal(lines[1].source.value(), "198.51.100.4")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
