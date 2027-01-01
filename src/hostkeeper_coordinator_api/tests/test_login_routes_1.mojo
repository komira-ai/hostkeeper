# =============================================================================
# test_login_routes_1.mojo -- the change of a password at `POST /v1/password`.
# =============================================================================
#
# Proves `login_routes.login_answer` for `/v1/password`: the current password it needs and counts a wrong one, the policy and its texts,
# what a change ends (the user's other sessions) and keeps (the session that asked), the hour of an initial password, a user who is gone,
# a store or an audit that cannot write, a change that races another, the checks of a session's `POST`, and the initial-admin file a
# change deletes.
#
# Ports, under their Rust names, every test of `http_tests/password.rs`: `a_password_change_needs_the_current_password_and_counts_a_wrong_one`,
# `a_new_password_that_breaks_the_policy_is_refused_with_the_rule`, `a_password_change_ends_other_sessions_and_keeps_this_one`,
# `an_initial_password_is_changed_before_its_hour_is_out_and_not_after`, `a_user_who_is_gone_cannot_change_a_password`,
# `a_change_that_cannot_be_stored_or_audited_changes_nothing`, `a_change_that_raced_another_is_refused`,
# `a_password_stored_after_the_checks_is_not_overwritten`, `a_password_change_is_a_session_post_and_nothing_else`,
# `the_first_change_deletes_the_file_that_made_the_password` and
# `a_change_leaves_a_file_it_did_not_come_from_and_one_that_does_not_read`.
# The other tests of this file have no Rust counterpart: `a_wrong_current_password_is_refused_before_the_policy_is_read`,
# `a_password_change_is_audited_with_the_peer_address`, `a_new_password_that_normalises_past_komiras_cap_is_an_internal_error` and
# `a_user_with_no_initial_id_leaves_the_file`.
#
# Differences from the Rust, each tested:
#   * `a_change_that_cannot_be_stored_or_audited_changes_nothing`: the store that cannot write while the audit can is the hook `Doing`
#     that makes the fake refuse after the audit was written (`Doing.failing_store`), since the fake refuses every commit or the commits
#     that carry audit lines, not the accounts' alone.
#   * A new password that komira cannot hash (past 1024 bytes once normalised) is 500 `internal` (`a_new_password_that_normalises_past_komiras_cap_is_an_internal_error`).
#   * The initial-admin file is read by `adopt_initial_admin(api)` over `Api.initial_admin`; its directory is a scratch directory.
# No test sleeps; time is the rig's wall clock.
# =============================================================================

"""What this file proves: the change of a password at `POST /v1/password`, its policy, its races and the initial-admin file it deletes."""

from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat

from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_coordinator_api.initial_admin import InitialAdmin, adopt_initial_admin
from hostkeeper_coordinator_api.login_testing import (
    Doing,
    HOUR,
    NEW_PASSWORD,
    PASSWORD,
    START,
    Signed,
    add_user,
    change_body,
    cheap_hash,
    cheap_user,
    credentials,
    page_post,
    remove_header,
    said,
    send,
    send_with,
    set_header,
    sign_in,
    void_initial,
    disable_user,
    with_users,
)
from hostkeeper_coordinator_api.passwords import PasswordSettings, Passwords, StoredHash, Verdict
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.types import ApiResponse, Peer

comptime _FILE = "initial-admin.toml"


def _rig() raises -> ApiRig:
    """A rig with the users of the Rust `World`: alice, bob, dora (disabled), newbie and late."""
    var rig = ApiRig()
    with_users(rig)
    return rig^


def _error(code: String) -> String:
    return String('{"error":"', code, '"}')


def _session(name: String, csrf: String) -> String:
    """The JSON of a session answer with `must_change` false."""
    return String('{"username":"', name, '","csrf":"', csrf, '","must_change":false}')


def _login(mut rig: ApiRig, name: String, password: String) -> ApiResponse:
    return send(rig, page_post("/v1/login", Optional[Signed](), credentials(name, password)))


def _hash_of(rig: ApiRig, name: String) -> String:
    return rig.api.accounts.snapshot().user(name).value().hash.copy()


def _keep_alive(mut rig: ApiRig, session: Signed, until: Int) raises:
    """Uses the session at three times, the last `until`, so it is never idle for its 30 minutes: what the page does while a person types
    a new password."""
    var times: List[Int] = [START + 1700, START + 3400, until]
    for i in range(len(times)):
        rig.at(times[i])
        assert_equal(send(rig, session.get("/v1/session")).status, 200)


def _put(mut scratch: Scratch, id: String, user: String, valid_until: UInt64, mode: Int) raises:
    """Writes the initial-admin file (replacing the old one) with the given mode."""
    if exists(scratch.path(_FILE)):
        scratch.delete(_FILE)
    var text = String(
        'id = "', id, '"\nuser = "', user, '"\npassword = "', PASSWORD, '"\nvalid_until = ', valid_until, "\n"
    )
    var path = scratch.write(_FILE, text)
    fchmodat(at_cwd(), path, mode)


def _with_file(mut scratch: Scratch) raises -> ApiRig:
    """A rig whose `Api` looks at an initial-admin file in `scratch`, good for an hour."""
    var rig = _rig()
    rig.api.initial_admin = Optional[InitialAdmin](InitialAdmin(scratch.path(_FILE), UInt64(HOUR)))
    return rig^


def _until() -> UInt64:
    """The unix second an initial password good for an hour from the start ends."""
    return UNIX + UInt64(START + HOUR)


# Catches: a password change that can be tried without limit, or one that is made on a wrong current password.
def test_a_password_change_needs_the_current_password_and_counts_a_wrong_one() raises:
    """Proves: a password change needs the current password: a wrong one is 401 `invalid_credentials`, changes nothing and counts as a failed login (the fifth locks the name, and a locked name is 429 `try_later` even with the right password); a body that is not a change is a 400; the audit holds the login, the first failure and the lock."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var before = rig.api.accounts.snapshot()
    var bodies = List[String]()
    bodies.append("not json")
    bodies.append('{"current":"x"}')
    bodies.append('{"current":"x","new":"y","z":1}')
    for i in range(len(bodies)):
        var sent = send(rig, alice.post("/v1/password", bodies[i]))
        assert_equal(sent.status, 400, bodies[i])
        assert_equal(sent.text(), _error("bad_request"))
    for _ in range(5):
        var sent = send(rig, alice.post("/v1/password", change_body("not the password", NEW_PASSWORD)))
        assert_equal(sent.status, 401)
        assert_equal(sent.text(), _error("invalid_credentials"))
    var locked = send(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(locked.status, 429)
    assert_equal(locked.text(), _error("try_later"))
    assert_true(rig.api.accounts.snapshot() == before)
    var lines = said(rig)
    assert_equal(len(lines), 3)
    assert_equal(lines[0].action, "login")
    assert_equal(lines[1].action, "login_failed")
    assert_equal(lines[1].by, "coordinator")
    assert_equal(lines[1].subject.value(), "alice")
    assert_equal(lines[2].action, "login_locked")


# Catches: a policy answer, which names a rule, to someone who does not know the current password.
def test_a_wrong_current_password_is_refused_before_the_policy_is_read() raises:
    """Proves: the wrong current password is told before the policy: a wrong current with a new password under the policy is 401 `invalid_credentials` (and counted), not 400 `password_policy`."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var sent = send(rig, alice.post("/v1/password", change_body("not the password", "short")))
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(len(said(rig)), 2)


# Catches: a policy that is not applied on a change, a rule text that differs from the design's, or a password echoed in the answer.
def test_a_new_password_that_breaks_the_policy_is_refused_with_the_rule() raises:
    """Proves: a new password that breaks the policy is 400 `password_policy` with the text of the rule and never the password: too short, the current password, over 256 bytes, and the user's name; the stored hash is not changed."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var news = List[String]()
    var reasons = List[String]()
    news.append("short")
    reasons.append("the password must be at least 12 characters")
    news.append(String(PASSWORD))
    reasons.append("the new password must differ from the current one")
    news.append("p" * 257)
    reasons.append("the password must be at most 256 bytes")
    for i in range(len(news)):
        var sent = send(rig, alice.post("/v1/password", change_body(PASSWORD, news[i])))
        assert_equal(sent.status, 400)
        assert_equal(sent.text(), String('{"error":"password_policy","reason":"', reasons[i], '"}'))
    var named = _rig()
    add_user(named, cheap_user("a-long-user-name"))
    var signed = sign_in(named, "a-long-user-name", PASSWORD)
    var same = send(named, signed.post("/v1/password", change_body(PASSWORD, "a-long-user-name")))
    assert_equal(same.status, 400)
    assert_equal(same.text(), '{"error":"password_policy","reason":"the password must not be the user name"}')
    var stored = Passwords.new(PasswordSettings(8, 1, 1, 12))
    var verdict = stored.verify(PASSWORD, StoredHash(_hash_of(rig, "alice")))
    assert_equal(verdict.kind, Verdict.RIGHT)
    assert_false(Bool(verdict.rehash))


# Catches: a change that leaves another session of the user open (the reason for the change), ends the asker's, or ends another user's.
def test_a_password_change_ends_other_sessions_and_keeps_this_one() raises:
    """Proves: a change stores the new hash, clears `must_change` and the deadline, keeps the session that asked (now free of `must_change`), ends every other session of the user and no one else's, audits `password_changed` by the user, and the old password no longer logs in where the new one does."""
    var rig = _rig()
    var first = sign_in(rig, "newbie", PASSWORD)
    var second = sign_in(rig, "newbie", PASSWORD)
    var other = sign_in(rig, "alice", PASSWORD)
    var sent = send(rig, first.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(sent.status, 200)
    assert_equal(sent.text(), _session("newbie", first.csrf))
    assert_equal(sent.header("cache-control").value(), "no-store")
    var newbie = rig.api.accounts.snapshot().user("newbie").value().copy()
    assert_false(newbie.must_change)
    assert_false(Bool(newbie.initial_expires_at))
    assert_equal(send(rig, first.get("/v1/session")).text(), _session("newbie", first.csrf))
    assert_equal(send(rig, second.get("/v1/session")).status, 401)
    assert_equal(send(rig, other.get("/v1/session")).status, 200)
    assert_equal(_login(rig, "newbie", PASSWORD).status, 401)
    assert_equal(_login(rig, "newbie", NEW_PASSWORD).status, 200)
    var entry = said(rig)[3].copy()
    assert_equal(entry.by, "newbie")
    assert_equal(entry.action, "password_changed")
    assert_false(Bool(entry.subject))
    assert_false(Bool(entry.source))


# Catches: a password change that cannot be traced to where it came from.
def test_a_password_change_is_audited_with_the_peer_address() raises:
    """Proves: the audit of a change carries the peer's address, without its port, as its source."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var request = alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD))
    request.peer = Peer(Optional[List[UInt8]](), Optional[String]("192.0.2.50:1234"))
    assert_equal(send(rig, request^).status, 200)
    var lines = said(rig)
    assert_equal(lines[1].action, "password_changed")
    assert_equal(lines[1].source.value(), "192.0.2.50")


# Catches: a deadline off by one second, a change accepted after the hour, or a session ended with the hour.
def test_an_initial_password_is_changed_before_its_hour_is_out_and_not_after() raises:
    """Proves: an initial password is changed up to its deadline and not after: at the last second it is, at the deadline it is 401 `initial_password_expired` and nothing changes, and so is a voided one; a session that outlived the deadline is still a session."""
    var rig = _rig()
    var session = sign_in(rig, "newbie", PASSWORD)
    _keep_alive(rig, session, START + HOUR - 1)
    var sent = send(rig, session.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(sent.status, 200, "the last second of the hour")

    var late = _rig()
    var second = sign_in(late, "newbie", PASSWORD)
    _keep_alive(late, second, START + HOUR)
    var refused = send(late, second.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(refused.status, 401)
    assert_equal(refused.text(), _error("initial_password_expired"))
    assert_equal(send(late, second.get("/v1/session")).status, 200, "the session outlives the hour")

    var voided = _rig()
    var third = sign_in(voided, "newbie", PASSWORD)
    void_initial(voided.api.accounts, "newbie")
    var gone = send(voided, third.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(gone.text(), _error("initial_password_expired"))


# Catches: a disabled user who changes a password with a session that outlived the disabling.
def test_a_user_who_is_gone_cannot_change_a_password() raises:
    """Proves: a session whose user was disabled cannot change a password: 401 `sign_in_required`, and the hash stays."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var before = _hash_of(rig, "alice")
    disable_user(rig.api.accounts, "alice")
    var sent = send(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("sign_in_required"))
    assert_equal(_hash_of(rig, "alice"), before)


# Catches: a change stored when its audit line was not, a session ended for a password that did not change, or a half change.
def test_a_change_that_cannot_be_stored_or_audited_changes_nothing() raises:
    """Proves: a store that cannot write refuses the change 503 `store_unreachable` and the old password still works; an audit that cannot be written refuses it 500 `internal`, changes nothing and leaves the other sessions."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var second = sign_in(rig, "alice", PASSWORD)
    var before = _hash_of(rig, "alice")
    var down = Doing.failing_store(rig.fake, Doing.CHECKED)
    var sent = send_with(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)), down)
    assert_equal(down.ran, 1)
    assert_equal(sent.status, 503)
    assert_equal(sent.text(), _error("store_unreachable"))
    rig.fake.heal()
    rig.fake.refuse_lines(audit_failure())
    var unaudited = send(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(unaudited.status, 500)
    assert_equal(unaudited.text(), _error("internal"))
    rig.fake.heal()
    assert_equal(_hash_of(rig, "alice"), before)
    assert_equal(send(rig, second.get("/v1/session")).status, 200)
    assert_equal(_login(rig, "alice", PASSWORD).status, 200)


# Catches: a change that overwrites a password another request set a moment before, or hands a session back after it was ended.
def test_a_change_that_raced_another_is_refused() raises:
    """Proves: a change made while another one was being hashed is refused 401 `invalid_credentials` (the password it checked is no longer the user's), and a session ended while the change ran is told 401 `sign_in_required`."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var other = Doing.rehashing("alice", cheap_hash("the other change won"), Doing.HASHED)
    var sent = send_with(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)), other)
    assert_equal(other.ran, 1)
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))

    var again = _rig()
    var bob = sign_in(again, "bob", PASSWORD)
    var ending = Doing.ending(bob.id, Doing.HASHED)
    var answer = send_with(again, bob.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)), ending)
    assert_equal(ending.ran, 1)
    assert_equal(answer.status, 401)
    assert_equal(answer.text(), _error("sign_in_required"))


# Catches: a compare and write that are two steps, so the later writer wins over a password it never checked.
def test_a_password_stored_after_the_checks_is_not_overwritten() raises:
    """Proves: a password stored by another request after this change's checks passed and before its write is not overwritten by this change: it is refused as a change of a password that is no longer the user's, and the other request's hash stays."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var other = cheap_hash("the other change won")
    var hook = Doing.rehashing("alice", other, Doing.CHECKED)
    var sent = send_with(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)), hook)
    assert_equal(hook.ran, 1)
    assert_equal(sent.status, 401)
    assert_equal(sent.text(), _error("invalid_credentials"))
    assert_equal(_hash_of(rig, "alice"), other)


# Catches: a password change a hostile page can cause with the cookie the browser attaches.
def test_a_password_change_is_a_session_post_and_nothing_else() raises:
    """Proves: a change refuses a session's call that fails the checks of a session's `POST`: no CSRF header, a wrong one, another origin, a cross-site request, a body not said to be JSON, none; each is 403 `csrf` and changes nothing and hashes nothing. No session at all is 401 `sign_in_required`."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var body = change_body(PASSWORD, NEW_PASSWORD)
    var names = List[String]()
    var values = List[Optional[String]]()
    names.append("x-hk-csrf")
    values.append(Optional[String]())
    names.append("x-hk-csrf")
    values.append(Optional[String]("wrong"))
    names.append("origin")
    values.append(Optional[String]("https://evil.test"))
    names.append("sec-fetch-site")
    values.append(Optional[String]("same-site"))
    names.append("content-type")
    values.append(Optional[String]("text/plain"))
    names.append("content-type")
    values.append(Optional[String]())
    var before = _hash_of(rig, "alice")
    for i in range(len(names)):
        var request = alice.post("/v1/password", body)
        remove_header(request, names[i])
        if values[i]:
            set_header(request, names[i], values[i].value())
        var sent = send(rig, request^)
        assert_equal(sent.status, 403, names[i])
        assert_equal(sent.text(), _error("csrf"))
    assert_equal(rig.api.passwords.verifies, UInt64(1), "only the login hashed")
    assert_equal(_hash_of(rig, "alice"), before)
    var none = send(rig, page_post("/v1/password", Optional[Signed](), body))
    assert_equal(none.status, 401)
    assert_equal(none.text(), _error("sign_in_required"))


# Catches: a change that stores a hash that was never made, or ends sessions for a password that was not stored.
def test_a_new_password_that_normalises_past_komiras_cap_is_an_internal_error() raises:
    """Proves: a new password that is 85 characters of U+FDFA (255 bytes, 2805 once normalised) is 500 `internal` (komira cannot hash it past 1024 bytes; the Rust hashes it): nothing changes and the session and the other sessions stay."""
    var rig = _rig()
    var alice = sign_in(rig, "alice", PASSWORD)
    var second = sign_in(rig, "alice", PASSWORD)
    var before = _hash_of(rig, "alice")
    var sent = send(rig, alice.post("/v1/password", change_body(PASSWORD, chr(0xFDFA) * 85)))
    assert_equal(sent.status, 500)
    assert_equal(sent.text(), _error("internal"))
    assert_equal(_hash_of(rig, "alice"), before)
    assert_equal(send(rig, second.get("/v1/session")).status, 200)


# Catches: a password left in a file after its user chose another, or a change that cannot be made by the adopted admin.
def test_the_first_change_deletes_the_file_that_made_the_password() raises:
    """Proves: the whole first-admin path: a file is adopted into the user `admin` with the file's password, who signs in with it and is told to change it, changes it, and the file that held the old password is deleted by that change; the new password logs in and the file's does not."""
    var scratch = Scratch()
    var rig = _with_file(scratch)
    _put(scratch, "first", "admin", _until(), 0o400)
    _ = adopt_initial_admin(rig.api)
    var session = sign_in(rig, "admin", PASSWORD)
    var told = send(rig, session.get("/v1/session")).text()
    assert_true('"must_change":true' in told)
    assert_true(exists(scratch.path(_FILE)))
    var sent = send(rig, session.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(sent.status, 200)
    assert_false(exists(scratch.path(_FILE)), "the file is deleted by the change")
    assert_equal(_login(rig, "admin", PASSWORD).status, 401)
    assert_equal(_login(rig, "admin", NEW_PASSWORD).status, 200)
    scratch.finish()


# Catches: a change that deletes a file it did not come from, or fails because the file cannot be read.
def test_a_change_leaves_a_file_it_did_not_come_from_and_one_that_does_not_read() raises:
    """Proves: a file of another id (a later one, for a lost password) is not the one the change answers for and stays; and a file that does not read (mode 0644) is left for its expiry, the change is made all the same."""
    var scratch = Scratch()
    var rig = _with_file(scratch)
    _put(scratch, "first", "admin", _until(), 0o400)
    _ = adopt_initial_admin(rig.api)
    var session = sign_in(rig, "admin", PASSWORD)
    _put(scratch, "second", "admin", _until(), 0o400)
    var sent = send(rig, session.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(sent.status, 200)
    assert_true(exists(scratch.path(_FILE)), "another id's file stays")
    scratch.finish()

    var bad = Scratch()
    var other = _with_file(bad)
    _put(bad, "first", "admin", _until(), 0o400)
    _ = adopt_initial_admin(other.api)
    var signed = sign_in(other, "admin", PASSWORD)
    _put(bad, "first", "admin", _until(), 0o644)
    var answer = send(other, signed.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD)))
    assert_equal(answer.status, 200)
    assert_true(exists(bad.path(_FILE)), "a file that does not read stays")
    bad.finish()


# Catches: a file deleted by an unrelated user's change, or a change that needs a file to exist.
def test_a_user_with_no_initial_id_leaves_the_file() raises:
    """Proves: a change by a user who was not made from the file (no initial id) leaves the file, and one by an api with no file configured is made without looking for one."""
    var scratch = Scratch()
    var rig = _with_file(scratch)
    _put(scratch, "first", "admin", _until(), 0o400)
    _ = adopt_initial_admin(rig.api)
    var alice = sign_in(rig, "alice", PASSWORD)
    assert_equal(send(rig, alice.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD))).status, 200)
    assert_true(exists(scratch.path(_FILE)))
    scratch.finish()
    var bare = _rig()
    var bob = sign_in(bare, "bob", PASSWORD)
    assert_equal(send(bare, bob.post("/v1/password", change_body(PASSWORD, NEW_PASSWORD))).status, 200)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
