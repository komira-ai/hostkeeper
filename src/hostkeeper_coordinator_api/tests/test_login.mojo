# =============================================================================
# test_login.mojo -- the rules by which a request is a session's, and the checks the sign-in makes before a hash is made.
# =============================================================================
#
# Proves the rules of `login.mojo` and the hash slots `admit` hands out: the session cookie among other cookies and among folded
# headers, the cookie never read beside an `Authorization` header, the authority, the origin, the media type, the CSRF gate
# `session_request_ok`, the settings the password hash accepts, the order of the checks of a password change, the verify of nobody,
# and the admission of a name to a hash slot (a locked name takes no slot, a full cap is busy, a slot is given back).
#
# Ports, under their Rust names, `login_tests.rs`: `the_session_cookie_is_found_by_its_whole_name`,
# `a_cookie_beside_an_authorization_header_is_not_read`, `the_authority_is_the_host_header_or_the_targets`,
# `an_origin_is_the_listeners_own_or_absent`, `only_the_json_media_type_says_json`, `a_session_post_needs_the_token_the_origin_and_json`,
# `a_sign_in_takes_settings_argon2_allows_and_at_least_one_hash_slot`, `the_checks_of_a_change_run_in_order_and_hash_last`,
# `a_verify_of_nobody_spends_one_verify_and_says_no`; and of `session_tests.rs` the three that go through `admit`:
# `a_free_hash_slot_is_given_and_a_full_cap_is_busy_until_one_is_given_back`, `a_locked_name_takes_no_hash_slot` and
# `the_refusals_and_the_limiter_say_no_name_and_no_count` (the refusals' texts; the limiter's own algorithm is test_login_limiter's).
#
# Differences from the Rust, each tested:
#   * `a_sign_in_prints_no_secret` is not portable: there is no `Login` struct (its functions are over `Api`) and `Api` prints
#     nothing. The redaction is tested where a secret could leave: the answers of the routes (test_login_routes:
#     `an_error_answer_says_nothing_of_the_name_the_password_or_the_hash`) and the refusal texts (here).
#   * A request carries no URI: the authority of an HTTP/2 target is not read (`the_authority_is_the_host_header_or_the_targets`
#     asserts there is none), and a header value is text, so the Rust non-UTF-8 `Origin` is the non-ASCII one here.
#   * A `Cookie` header folded by komira (`a=b, c=d`) is read as the separate cookies it was (decision 9).
#   * `login.change` of a password whose normalised form is past komira's 1024 bytes is `FAILED` (the Rust hashes it).
# Time is the rig's wall clock; no test waits on a clock.
# =============================================================================

"""What this file proves: the rules by which a request is a session's (cookie, origin, media type, CSRF gate) and the admission of a name to a hash slot."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.testing import UNIX

from hostkeeper_coordinator_api.limits import COOKIE_NAME, CSRF_HEADER
from hostkeeper_coordinator_api.login import (
    Change,
    admit,
    authority,
    change,
    cookie_in,
    held,
    same_origin,
    says_json,
    session_of,
    session_request_ok,
    verify,
)
from hostkeeper_coordinator_api.login_limiter import LimiterRefused, LoginLimiter
from hostkeeper_coordinator_api.login_testing import HOST, NEW_PASSWORD, PASSWORD, cheap_user
from hostkeeper_coordinator_api.passwords import (
    HashSlot,
    HashSlots,
    PasswordError,
    PasswordSettings,
    Passwords,
    PolicyError,
    StoredHash,
    Verdict,
)
from hostkeeper_coordinator_api.sessions import OpenedSession
from hostkeeper_coordinator_api.testing import ApiRig, TestApi
from hostkeeper_coordinator_api.types import ApiRequest, Header, Surface


def _request(var headers: List[Header]) -> ApiRequest:
    """A `GET /v1/session` on the private surface with `headers`."""
    return ApiRequest("GET", "/v1/session", Surface(Surface.CONTROL), List[UInt8](), headers^)


def _cookie(value: String) -> ApiRequest:
    """A request with one `Cookie` header, `value`."""
    var headers = List[Header]()
    headers.append(Header("cookie", value))
    return _request(headers^)


def _open(mut rig: ApiRig, name: String) raises -> OpenedSession:
    """A session of `name`, opened now by the wall clock."""
    var now = rig.api.unix_now()
    var random = rig.api.random.copy()
    return rig.api.sessions.open(name, False, Optional[UInt64](), now, random)


def _live(mut rig: ApiRig, request: ApiRequest) -> String:
    """The id of the live session `request` names, or `-` when it names none."""
    var found = held(rig.api, request)
    if found:
        return found.value().id.copy()
    return String("-")


def _without_first_byte(text: String) -> String:
    """`text` without its first byte (ASCII text only)."""
    return String(unsafe_from_utf8=text.as_bytes()[1:])


def _origin_ok(origin: Optional[String], fetch_site: Optional[String], at: Optional[String]) -> Bool:
    """`same_origin` of a request with those `Origin` and `Sec-Fetch-Site` headers, for the authority `at`."""
    var headers = List[Header]()
    if origin:
        headers.append(Header("origin", origin.value()))
    if fetch_site:
        headers.append(Header("sec-fetch-site", fetch_site.value()))
    return same_origin(_request(headers^), at)


def _page(csrf: Optional[String], origin: Optional[String], kind: Optional[String]) -> ApiRequest:
    """A `POST` to the host `HOST` with the given `x-hk-csrf`, `origin` and `content-type` headers (each left out when none)."""
    var headers = List[Header]()
    headers.append(Header("host", String(HOST)))
    if csrf:
        headers.append(Header(String(CSRF_HEADER), csrf.value()))
    if origin:
        headers.append(Header("origin", origin.value()))
    if kind:
        headers.append(Header("content-type", kind.value()))
    return ApiRequest("POST", "/v1/logout", Surface(Surface.CONTROL), List[UInt8](), headers^)


def _refusal(mut api: TestApi, name: String) -> Int:
    """-1 when `name` is admitted (the slot is given back at once), else the kind of the refusal."""
    try:
        var slot = admit(api, name)
        slot.release()
        return -1
    except refused:
        return refused.kind


def _admit_and_drop(mut api: TestApi, name: String) raises:
    """Takes a slot and lets it go out of scope without `release`."""
    _ = admit(api, name)


# Catches: a cookie of another name read as the session's, or a later cookie tried when the first is not live.
def test_the_session_cookie_is_found_by_its_whole_name() raises:
    """Proves: the session cookie is found among other cookies and among several `Cookie` headers, the first of its name wins, and a cookie of another name, with the name as a suffix or a prefix, with no value, with a value of 129 bytes, or whose first of the name is not a session's, names none."""
    var rig = ApiRig()
    var id = _open(rig, "alice").id.copy()
    var name = String(COOKIE_NAME)
    assert_equal(_live(rig, _cookie(String(name, "=", id))), id)
    assert_equal(_live(rig, _cookie(String("theme=dark; ", name, "=", id, "; other=1"))), id)
    var two = List[Header]()
    two.append(Header("cookie", "a=b"))
    two.append(Header("cookie", String(name, "=", id)))
    assert_equal(_live(rig, _request(two^)), id)
    assert_equal(_live(rig, _cookie(String(name, "=", id, "; ", name, "=second"))), id)
    assert_equal(_live(rig, _request(List[Header]())), "-")
    assert_equal(_live(rig, _cookie(String("hk_session=", id))), "-")
    assert_equal(_live(rig, _cookie(String("x", name, "=", id))), "-")
    assert_equal(_live(rig, _cookie(String(name, "x=", id))), "-")
    assert_equal(_live(rig, _cookie(String(name, "="))), "-")
    assert_equal(_live(rig, _cookie(name)), "-")
    assert_equal(_live(rig, _cookie(String(name, "=", "a" * 129))), "-")
    assert_equal(_live(rig, _cookie(String(name, "=second; ", name, "=", id))), "-")


# Catches: a bearer's request answered as the browser session beside it, which a hostile page could cause.
def test_a_cookie_beside_an_authorization_header_is_not_read() raises:
    """Proves: a request with an `Authorization` header, of any scheme, never has its cookie read, even when the cookie names a live session."""
    var rig = ApiRig()
    var id = _open(rig, "alice").id.copy()
    var cookie = String(COOKIE_NAME, "=", id)
    assert_equal(_live(rig, _cookie(cookie)), id)
    var schemes = List[String]()
    schemes.append("Bearer token")
    schemes.append("Basic YTpi")
    schemes.append("nonsense")
    for i in range(len(schemes)):
        var headers = List[Header]()
        headers.append(Header("cookie", cookie))
        headers.append(Header("authorization", schemes[i]))
        var beside = _request(headers^)
        assert_equal(_live(rig, beside), "-")
        assert_false(Bool(session_of(rig.api, beside)))


# Catches: a session lost behind another cookie when the listener folds repeated `Cookie` headers.
def test_a_cookie_header_folded_with_commas_is_read() raises:
    """Proves: the cookie of a header that komira folded (`a=b, name=id`) is found as the separate cookies it was, and the first of the name wins across the fold."""
    var rig = ApiRig()
    var id = _open(rig, "alice").id.copy()
    var name = String(COOKIE_NAME)
    assert_equal(_live(rig, _cookie(String("a=b, ", name, "=", id))), id)
    assert_equal(_live(rig, _cookie(String("a=b; c=d, ", name, "=", id, ", e=f"))), id)
    assert_equal(_live(rig, _cookie(String(name, "=second, ", name, "=", id))), "-")
    assert_equal(cookie_in(_cookie(String("a=b, ", name, "=", id))).value(), id)
    assert_false(Bool(cookie_in(_cookie(String("a=b, c=d")))))


# Catches: an off-by-one at the longest session id a request is read for.
def test_the_cookie_value_is_one_to_128_bytes() raises:
    """Proves: `cookie_in` answers the first cookie of the name with a value of 1 to 128 bytes, and none for 0 or 129 bytes, as text only."""
    var name = String(COOKIE_NAME)
    assert_equal(cookie_in(_cookie(String(name, "=", "a" * 128))).value(), "a" * 128)
    assert_equal(cookie_in(_cookie(String(name, "=", "a"))).value(), "a")
    assert_false(Bool(cookie_in(_cookie(String(name, "=", "a" * 129)))))
    assert_false(Bool(cookie_in(_cookie(String(name, "=")))))


# Catches: an origin check made against an authority the request never named.
def test_the_authority_is_the_host_header_or_the_targets() raises:
    """Proves: the authority asked is the `Host` header; with none it is none (a request carries no target: the difference from the Rust, whose HTTP/2 request names its authority in the URI)."""
    var with_host = List[Header]()
    with_host.append(Header("host", String(HOST)))
    assert_equal(authority(_request(with_host^)).value(), String(HOST))
    assert_false(Bool(authority(_request(List[Header]()))))


# Catches: an origin check that lets `http://`, another port, `null` or another host through.
def test_an_origin_is_the_listeners_own_or_absent() raises:
    """Proves: an `Origin` is the listener's own only when it is `https://` and the authority asked (in any case); no `Origin` passes; with no authority an `Origin` does not; `Sec-Fetch-Site` passes only as `same-origin` or not at all; a non-ASCII `Origin` fails."""
    var at = Optional[String](String(HOST))
    var none = Optional[String]()
    var own = Optional[String](String("https://", HOST))
    assert_true(_origin_ok(none, none, at))
    assert_true(_origin_ok(own, none, at))
    assert_true(_origin_ok(Optional[String]("HTTPS://HK.TEST"), none, at))
    assert_false(_origin_ok(Optional[String]("http://hk.test"), none, at))
    assert_false(_origin_ok(Optional[String]("https://hk.test:8443"), none, at))
    assert_false(_origin_ok(Optional[String]("https://evil.test"), none, at))
    assert_false(_origin_ok(Optional[String]("null"), none, at))
    assert_false(_origin_ok(own, none, none))
    assert_true(_origin_ok(none, Optional[String]("same-origin"), at))
    assert_false(_origin_ok(none, Optional[String]("same-site"), at))
    assert_false(_origin_ok(none, Optional[String]("cross-site"), at))
    assert_false(_origin_ok(none, Optional[String]("none"), at))
    assert_false(_origin_ok(Optional[String]("https://hk.t\u00e9st"), none, at))
    assert_true(_origin_ok(none, none, none))


# Catches: a form post, a `text/plain` post or `application/jsonx` taken as a JSON body.
def test_only_the_json_media_type_says_json() raises:
    """Proves: the body says it is JSON only as the media type `application/json`, in any case, with any parameters; nothing else, and no header at all, does."""
    var json = List[String]()
    json.append("application/json")
    json.append("Application/JSON")
    json.append("application/json; charset=utf-8")
    json.append(" application/json ;charset=utf-8")
    for i in range(len(json)):
        var headers = List[Header]()
        headers.append(Header("content-type", json[i]))
        assert_true(says_json(_request(headers^)), json[i])
    var other = List[String]()
    other.append("text/plain")
    other.append("application/x-www-form-urlencoded")
    other.append("application/jsonx")
    other.append("multipart/form-data; boundary=json")
    other.append("")
    for i in range(len(other)):
        var headers = List[Header]()
        headers.append(Header("content-type", other[i]))
        assert_false(says_json(_request(headers^)), other[i])
    assert_false(says_json(_request(List[Header]())))


# Catches: a CSRF gate that checks a prefix, skips the origin, or skips the content type.
def test_a_session_post_needs_the_token_the_origin_and_json() raises:
    """Proves: a session's `POST` passes only with the session's CSRF token, compared whole, and the origin and the content type right: a token that is a prefix or an extension of it, none, an empty one, another origin, another media type, and no authority for an origin each fail; the token the function is given is the session's, so another session's token fails."""
    var rig = ApiRig()
    var opened = _open(rig, "alice")
    var token = opened.csrf.copy()
    var own = Optional[String](String("https://", HOST))
    var json = Optional[String]("application/json")
    assert_true(session_request_ok(_page(Optional[String](token.copy()), own, json), token))
    assert_false(session_request_ok(_page(Optional[String](_without_first_byte(token)), own, json), token))
    assert_false(session_request_ok(_page(Optional[String](String(token, "x")), own, json), token))
    assert_false(session_request_ok(_page(Optional[String](String()), own, json), token))
    assert_false(session_request_ok(_page(Optional[String](token.copy()), Optional[String]("https://evil.test"), json), token))
    assert_false(session_request_ok(_page(Optional[String](token.copy()), own, Optional[String]("text/plain")), token))
    assert_false(session_request_ok(_page(Optional[String](token.copy()), own, Optional[String]()), token))
    assert_false(session_request_ok(_page(Optional[String](), own, json), token))
    assert_false(session_request_ok(_page(Optional[String]("another-token"), own, json), token))
    var no_host = List[Header]()
    no_host.append(Header(String(CSRF_HEADER), token))
    no_host.append(Header("origin", String("https://", HOST)))
    no_host.append(Header("content-type", "application/json"))
    assert_false(session_request_ok(_request(no_host^), token), "an origin with no authority asked")
    assert_true(session_request_ok(_page(Optional[String](token.copy()), Optional[String](), json), token))


# Catches: sessions that read the coordinator's monotonic clock, which a test cannot step and a restart does not keep.
def test_a_session_is_found_by_its_cookie_and_judged_by_the_wall_clock() raises:
    """Proves: a session of a name is found by its cookie, by the wall clock: it ends at its idle deadline when the WALL clock reaches it though the coordinator's own clock has not moved, and a request with an `Authorization` header finds none."""
    var rig = ApiRig()
    var opened = _open(rig, "alice")
    var request = _cookie(String(COOKIE_NAME, "=", opened.id))
    var view = session_of(rig.api, request).value().copy()
    assert_equal(view.username, "alice")
    assert_equal(view.csrf, opened.csrf)
    rig.unix.set(UNIX + 1000 + 1799)
    assert_true(Bool(session_of(rig.api, request)))
    assert_equal(rig.api.now(), UInt64(1000))
    rig.unix.set(UNIX + 1000 + 1799 + 1800)
    assert_false(Bool(session_of(rig.api, request)))
    assert_equal(rig.api.sessions.len(), 0)


# Catches: a coordinator that starts over unusable hash settings, or a cap of 0 that refuses every login.
def test_a_sign_in_takes_settings_argon2_allows_and_at_least_one_hash_slot() raises:
    """Proves: the settings reach the parts: password hash parameters Argon2id refuses (a memory cost of 1 KiB) are refused as `PARAMS` when the passwords are made, and a cap of no hash at once is one: the second name is busy until the first slot is given back."""
    var kind = UInt8(255)
    try:
        _ = Passwords.new(PasswordSettings(1, 1, 1, 12))
    except why:
        kind = why.kind
    assert_equal(kind, PasswordError.PARAMS)
    var rig = ApiRig()
    rig.api.slots = HashSlots(0)
    var first = admit(rig.api, "alice")
    assert_equal(_refusal(rig.api, "bob"), LimiterRefused.BUSY)
    first.release()
    assert_equal(_refusal(rig.api, "bob"), -1)


# Catches: a policy answer to someone who does not know the current password, or a change that stores a hash that does not verify.
def test_the_checks_of_a_change_run_in_order_and_hash_last() raises:
    """Proves: the checks of a password change run in order: a wrong current password is `WRONG` before the policy is looked at; a right one with a new password under the policy is that policy's refusal (`TOO_SHORT`, min 12); a right one with a good new password is its hash, which verifies the new password and carries no rehash."""
    var rig = ApiRig()
    var stored = cheap_user("alice").hash.copy()
    var wrong = change(rig.api, "alice", "not the password", "short", stored)
    assert_equal(wrong.kind, Change.WRONG)
    var short = change(rig.api, "alice", PASSWORD, "short", stored)
    assert_equal(short.kind, Change.POLICY)
    assert_equal(short.policy.value().kind, PolicyError.TOO_SHORT)
    assert_equal(short.policy.value().min, 12)
    var hashed = change(rig.api, "alice", PASSWORD, NEW_PASSWORD, stored)
    assert_equal(hashed.kind, Change.HASH)
    var verdict = rig.api.passwords.verify(NEW_PASSWORD, StoredHash(hashed.hash))
    assert_equal(verdict.kind, Verdict.RIGHT)
    assert_false(Bool(verdict.rehash))


# Catches: a change that stores an empty or truncated hash, or answers a policy refusal, for a password it cannot hash.
def test_a_new_password_that_normalises_past_komiras_cap_cannot_be_hashed() raises:
    """Proves: a new password that is 85 characters of U+FDFA (255 bytes, 2805 once normalised) passes the policy but cannot be hashed past komira's 1024-byte cap: the change is `FAILED`, where the Rust hashes it (a documented difference)."""
    var rig = ApiRig()
    var stored = cheap_user("alice").hash.copy()
    var wide = chr(0xFDFA) * 85
    assert_equal(len(wide.as_bytes()), 255)
    var answer = change(rig.api, "alice", PASSWORD, wide, stored)
    assert_equal(answer.kind, Change.FAILED)


# Catches: an absent user answered faster than a present one, which tells a name from a stranger by the time.
def test_a_verify_of_nobody_spends_one_verify_and_says_no() raises:
    """Proves: a verify of no stored hash spends one verify and says `WRONG`; of a stored hash it says what the hash says (`RIGHT`, no rehash)."""
    var rig = ApiRig()
    var before = rig.api.passwords.verifies
    var nobody = verify(rig.api, PASSWORD, Optional[StoredHash]())
    assert_equal(nobody.kind, Verdict.WRONG)
    assert_equal(rig.api.passwords.verifies - before, UInt64(1))
    var present = verify(rig.api, PASSWORD, Optional[StoredHash](StoredHash(cheap_user("alice").hash)))
    assert_equal(present.kind, Verdict.RIGHT)
    assert_false(Bool(present.rehash))
    assert_equal(rig.api.passwords.verifies - before, UInt64(2))


# Catches: a cap that never frees (every login after the Nth is refused) or never fills (any number of hashes at once).
def test_a_free_hash_slot_is_given_and_a_full_cap_is_busy_until_one_is_given_back() raises:
    """Proves: a free hash slot is given and a full cap is busy until one is given back, and a slot given back is given again."""
    var rig = ApiRig()
    rig.api.slots = HashSlots(2)
    var one = admit(rig.api, "ann")
    var two = admit(rig.api, "bob")
    assert_equal(rig.api.slots.running(), 2)
    assert_equal(_refusal(rig.api, "carol"), LimiterRefused.BUSY)
    one.release()
    assert_equal(rig.api.slots.running(), 1)
    var three = admit(rig.api, "carol")
    assert_equal(_refusal(rig.api, "dave"), LimiterRefused.BUSY)
    two.release()
    three.release()
    assert_equal(rig.api.slots.running(), 0)
    assert_equal(_refusal(rig.api, "dave"), -1)


# Catches: a slot lost by an early return of the login, which would shrink the cap until nothing hashes.
def test_a_slot_that_is_dropped_is_given_back() raises:
    """Proves: a slot that goes out of scope without `release` is given back, and `release` twice does not give back two."""
    var rig = ApiRig()
    rig.api.slots = HashSlots(1)
    _admit_and_drop(rig.api, "ann")
    assert_equal(rig.api.slots.running(), 0)
    var slot = admit(rig.api, "ann")
    slot.release()
    slot.release()
    assert_equal(rig.api.slots.running(), 0)
    assert_equal(_refusal(rig.api, "bob"), -1)


# Catches: a locked name that still takes a slot, so a flood of locked names starves the hashes of everyone.
def test_a_locked_name_takes_no_hash_slot() raises:
    """Proves: a locked name takes no hash slot and is `LOCKED`; the one slot there is was never taken, so another name is admitted."""
    var rig = ApiRig()
    rig.api.slots = HashSlots(1)
    rig.api.limiter = LoginLimiter(1, 900, 4096)
    var now = rig.api.unix_now()
    _ = rig.api.limiter.failed("ann", now)
    assert_equal(_refusal(rig.api, "ann"), LimiterRefused.LOCKED)
    assert_equal(rig.api.slots.running(), 0)
    assert_equal(_refusal(rig.api, "bob"), -1)


# Catches: a full cap that hides a lock, so the answer says which names are locked by when it is busy.
def test_a_lock_is_told_before_a_full_cap() raises:
    """Proves: a locked name is `LOCKED` even when every slot is taken (the lock is looked at first), and a name that is not locked is `BUSY`."""
    var rig = ApiRig()
    rig.api.slots = HashSlots(1)
    rig.api.limiter = LoginLimiter(1, 900, 4096)
    var taken = admit(rig.api, "someone")
    var now = rig.api.unix_now()
    _ = rig.api.limiter.failed("ann", now)
    assert_equal(_refusal(rig.api, "ann"), LimiterRefused.LOCKED)
    assert_equal(_refusal(rig.api, "bob"), LimiterRefused.BUSY)
    taken.release()


# Catches: a limiter that reads the monotonic clock, so a test that steps the wall clock back cannot unlock a name.
def test_the_lock_of_admit_ends_by_the_wall_clock() raises:
    """Proves: a lock ends by the WALL clock: still locked at the last second of the lockout, free at 900 seconds, with the coordinator's own clock never moved."""
    var rig = ApiRig()
    rig.api.limiter = LoginLimiter(1, 900, 4096)
    var now = rig.api.unix_now()
    _ = rig.api.limiter.failed("ann", now)
    rig.unix.set(UNIX + 1000 + 899)
    assert_equal(_refusal(rig.api, "ann"), LimiterRefused.LOCKED)
    rig.unix.set(UNIX + 1000 + 900)
    assert_equal(_refusal(rig.api, "ann"), -1)
    assert_equal(rig.api.now(), UInt64(1000))


# Catches: a refusal that carries the name or the failure count into a log or an answer.
def test_the_refusals_and_the_limiter_say_no_name_and_no_count() raises:
    """Proves: the refusals say "the user is locked" and "no password hash slot is free", whole, and the one `admit` raises names neither the user nor a count."""
    assert_equal(String(LimiterRefused(LimiterRefused.LOCKED)), "the user is locked")
    assert_equal(String(LimiterRefused(LimiterRefused.BUSY)), "no password hash slot is free")
    var rig = ApiRig()
    rig.api.slots = HashSlots(1)
    rig.api.limiter = LoginLimiter(5, 900, 4096)
    var now = rig.api.unix_now()
    _ = rig.api.limiter.failed("ann", now)
    var busy = String()
    var held_slot = admit(rig.api, "ann")
    try:
        _ = admit(rig.api, "bob")
    except why:
        busy = String(why)
    held_slot.release()
    assert_equal(busy, "no password hash slot is free")
    rig.api.limiter = LoginLimiter(1, 900, 4096)
    _ = rig.api.limiter.failed("ann", now)
    var locked = String()
    try:
        _ = admit(rig.api, "ann")
    except why:
        locked = String(why)
    assert_equal(locked, "the user is locked")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
