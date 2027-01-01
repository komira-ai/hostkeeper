# =============================================================================
# test_sessions.mojo -- the sessions of the operator's browser: opening, finding, the two deadlines, the cap, ending, the CSRF token.
# =============================================================================
#
# Proves that `Sessions` (sessions.mojo) keeps what crates/hostkeeper-coordinator/src/session_tests.rs pins of `Sessions`, over the
# unix seconds the caller passes (`Api.unix_now()`, which a test steps back as the Rust tests step their `UnixClock`).
#
# Ports, under their Rust names: `the_defaults_are_the_numbers_of_the_design` (its sessions half; the limiter half is in
# test_login_limiter), `a_session_is_32_random_bytes_and_a_csrf_token_of_its_own`, `a_cookie_finds_its_session_and_no_other_value_does`,
# `the_csrf_token_matches_only_itself`, `only_a_hash_of_the_id_is_kept_and_no_debug_text_shows_a_secret`,
# `a_session_ends_at_its_idle_deadline_and_each_use_pushes_it_out`, `a_session_ends_at_its_absolute_deadline_however_used`,
# `a_clock_that_steps_back_keeps_a_session_and_never_ends_it`,
# `a_session_made_while_the_clock_is_behind_has_a_deadline_from_that_clock`, `past_the_cap_the_session_least_recently_used_is_dropped`,
# `of_two_sessions_idle_alike_the_older_one_is_dropped`, `expired_sessions_go_before_a_live_one_is_dropped`,
# `a_cap_of_zero_holds_one_session`, `a_session_ended_by_its_cookie_is_gone_and_a_second_end_finds_none`,
# `ending_a_user_ends_all_their_sessions_and_no_one_elses`, `ending_a_user_can_spare_the_session_that_asked`,
# `a_session_that_cannot_draw_random_bytes_is_not_made`, `a_session_that_chose_a_password_no_longer_must_change_it` and
# `clearing_must_change_of_an_unknown_or_ended_or_expired_session_finds_none`.
# Not ported (step H13): `a_handle_tells_whether_a_session_lives_and_asking_is_no_use`, `touching_a_session_by_its_handle_is_a_use`.
# Differences: the Rust `Debug` redaction of `SessionId`, `SessionView` and `Sessions` has no Mojo form (no type here writes a secret), so
# `only_a_hash_of_the_id_is_kept_and_no_debug_text_shows_a_secret` asserts what is kept at rest (the SHA-256 digest of the id, never the id
# or the CSRF token) and `a_session_is_32_random_bytes_...` asserts the draw order of the source; the sessions are in memory, so
# `a_restart_signs_every_session_out` (new) replaces the Rust tests that restart over the database rows.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import base64_url_encode_nopad

from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.sessions import SessionError, Sessions, session_digest
from hostkeeper_coordinator_api.testing import ApiRig

comptime START: UInt64 = 1_800_000_000

comptime _ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _alive(mut sessions: Sessions, id: String, now: UInt64) -> Bool:
    return Bool(sessions.find(id, now))


def _drawn(draw: Int) -> String:
    """The 43 characters the counting source's `draw`th draw (from 1) of 32 bytes encodes to."""
    var probe = ApiRandom.counting()
    var bytes = List[UInt8](length=32, fill=0)
    for _ in range(draw):
        _ = probe.fill(bytes)
    return base64_url_encode_nopad(Span(bytes))


# Catches: a default changed from the numbers the design page and the flags' help name.
def test_the_defaults_are_the_numbers_of_the_design() raises:
    """Proves: `Sessions()` holds at most 256 sessions, ends one idle for 1800 s and one open for 43200 s."""
    var sessions = Sessions()
    assert_equal(sessions.max_sessions, 256)
    assert_equal(sessions.idle_secs, UInt64(1800))
    assert_equal(sessions.max_secs, UInt64(43200))
    assert_equal(sessions.len(), 0)


# Catches: an id shorter than 32 bytes, a CSRF token equal to the id, padding in a cookie value, the draws in the other order.
def test_a_session_is_32_random_bytes_and_a_csrf_token_of_its_own() raises:
    """Proves: the id is the first 32-byte draw and the CSRF token the second, 43 base64url characters each, and two opens differ."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var first = sessions.open("admin", False, _none(), START, random)
    assert_equal(first.id.byte_length(), 43)
    assert_equal(first.view.csrf.byte_length(), 43)
    assert_equal(first.id, _drawn(1))
    assert_equal(first.csrf, _drawn(2))
    assert_equal(first.view.csrf, first.csrf)
    assert_true(first.id != first.csrf)
    for i in range(43):
        assert_true(String(_ALPHABET).find(String(first.id[byte=i : i + 1])).or_else(-1) >= 0)
        assert_true(String(_ALPHABET).find(String(first.csrf[byte=i : i + 1])).or_else(-1) >= 0)
    var second = sessions.open("admin", False, _none(), START, random)
    assert_true(first.id != second.id)
    assert_true(first.csrf != second.csrf)
    assert_equal(sessions.len(), 2)
    assert_equal(random.draws(), UInt64(4))


# Catches: a lookup by the CSRF token, a lookup that answers for an empty or unknown cookie.
def test_a_cookie_finds_its_session_and_no_other_value_does() raises:
    """Proves: `find` answers the opened view for the id and none for an unknown value, an empty value or the CSRF token."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var opened = sessions.open("admin", True, Optional[UInt64](START + 3600), START, random)
    var found = sessions.find(opened.id, START).value().copy()
    assert_equal(found.username, "admin")
    assert_true(found.must_change)
    assert_equal(found.must_change_until.value(), START + 3600)
    assert_equal(found.csrf, opened.csrf)
    assert_false(_alive(sessions, "not-a-session", START))
    assert_false(_alive(sessions, "", START))
    assert_false(_alive(sessions, opened.csrf, START))


# Catches: a comparison that ends at the shorter text, or that looks at a prefix only.
def test_the_csrf_token_matches_only_itself() raises:
    """Proves: `csrf_matches` is true for the exact token and false for empty, truncated, extended and one-character-off texts."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var opened = sessions.open("admin", False, _none(), START, random)
    var token = opened.csrf.copy()
    assert_true(opened.view.csrf_matches(token))
    assert_false(opened.view.csrf_matches(""))
    assert_false(opened.view.csrf_matches(String(token[byte=0 : token.byte_length() - 1])))
    assert_false(opened.view.csrf_matches(token + "x"))
    var first = "B" if token.startswith("A") else "A"
    assert_false(opened.view.csrf_matches(first + String(token[byte=1:])))


# Catches: a table that holds the cookie value, so a leaked table is a set of working cookies.
def test_only_a_hash_of_the_id_is_kept_and_no_debug_text_shows_a_secret() raises:
    """Proves: the row of a session holds `session_digest(id)` (64 lower hex characters) and not the id."""
    assert_equal(session_digest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var opened = sessions.open("admin", False, _none(), START, random)
    assert_equal(len(sessions.rows), 1)
    assert_equal(sessions.rows[0].id_digest, session_digest(opened.id))
    assert_equal(sessions.rows[0].id_digest.byte_length(), 64)
    assert_true(sessions.rows[0].id_digest != opened.id)
    assert_true(sessions.rows[0].id_digest != opened.csrf)
    assert_equal(sessions.rows[0].csrf, opened.csrf)
    assert_equal(sessions.rows[0].username, "admin")


# Catches: an idle deadline that is not pushed out by use, one that is off by a second, an expired session left in the table.
def test_a_session_ends_at_its_idle_deadline_and_each_use_pushes_it_out() raises:
    """Proves: with 100 idle seconds, finds at +99 and +198 hold the session and a find at +298 ends it and empties the table."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 10_000)
    var opened = sessions.open("admin", False, _none(), START, random)
    assert_true(_alive(sessions, opened.id, START + 99))
    assert_true(_alive(sessions, opened.id, START + 198))
    assert_false(_alive(sessions, opened.id, START + 298))
    assert_equal(sessions.len(), 0)


# Catches: a session kept alive for ever by use.
def test_a_session_ends_at_its_absolute_deadline_however_used() raises:
    """Proves: with 250 absolute seconds and 100 idle, finds up to +249 succeed and the find at +250 does not."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 250)
    var opened = sessions.open("admin", False, _none(), START, random)
    for step in [50, 100, 150, 200, 249]:
        assert_true(_alive(sessions, opened.id, START + UInt64(step)))
    assert_false(_alive(sessions, opened.id, START + 250))


# Catches: an unsigned subtraction that wraps and ends every session when the wall clock is corrected, or a last use that moves back.
def test_a_clock_that_steps_back_keeps_a_session_and_never_ends_it() raises:
    """Proves: after a step back by 5000 s the session is found, a use at +90 still counts for the idle deadline, and +290 ends it."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 1000)
    var opened = sessions.open("admin", False, _none(), START, random)
    assert_true(_alive(sessions, opened.id, START + 90))
    assert_true(_alive(sessions, opened.id, START - 5000))
    assert_true(_alive(sessions, opened.id, START + 189))
    assert_false(_alive(sessions, opened.id, START + 290))


# Catches: a deadline measured from a clock other than the one the session was opened by.
def test_a_session_made_while_the_clock_is_behind_has_a_deadline_from_that_clock() raises:
    """Proves: opened at START - 5000 with 100 idle seconds, the session is found at +99 and not at +199 of that time."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 1000)
    var behind = START - 5000
    var opened = sessions.open("admin", False, _none(), behind, random)
    assert_true(_alive(sessions, opened.id, behind + 99))
    assert_false(_alive(sessions, opened.id, behind + 199))


# Catches: an eviction of the oldest-created session instead of the idlest, or a cap that is not held.
def test_past_the_cap_the_session_least_recently_used_is_dropped() raises:
    """Proves: with a cap of 3, the fourth open drops the idlest session and keeps the other three."""
    var random = ApiRandom.counting()
    var sessions = Sessions(3, 1000, 100_000)
    var first = sessions.open("a", False, _none(), START, random)
    var second = sessions.open("b", False, _none(), START + 1, random)
    var third = sessions.open("c", False, _none(), START + 2, random)
    assert_true(_alive(sessions, first.id, START + 3))
    var fourth = sessions.open("d", False, _none(), START + 4, random)
    assert_equal(sessions.len(), 3)
    assert_false(_alive(sessions, second.id, START + 4))
    assert_true(_alive(sessions, first.id, START + 4))
    assert_true(_alive(sessions, third.id, START + 4))
    assert_true(_alive(sessions, fourth.id, START + 4))


# Catches: a tie broken by the order of the table's storage, which a removal changes.
def test_of_two_sessions_idle_alike_the_older_one_is_dropped() raises:
    """Proves: with a cap of 2 and three opens in one second, the first is dropped and the other two stay."""
    var random = ApiRandom.counting()
    var sessions = Sessions(2, 1000, 100_000)
    var older = sessions.open("a", False, _none(), START, random)
    var newer = sessions.open("b", False, _none(), START, random)
    var latest = sessions.open("c", False, _none(), START, random)
    assert_false(_alive(sessions, older.id, START))
    assert_true(_alive(sessions, newer.id, START))
    assert_true(_alive(sessions, latest.id, START))


# Catches: a live session dropped to make room while an expired one still holds a place.
def test_expired_sessions_go_before_a_live_one_is_dropped() raises:
    """Proves: with a cap of 2 and 100 idle seconds, opening at +120 forgets the session of +0 and keeps the one of +60."""
    var random = ApiRandom.counting()
    var sessions = Sessions(2, 100, 100_000)
    var stale = sessions.open("a", False, _none(), START, random)
    var live = sessions.open("b", False, _none(), START + 60, random)
    var newest = sessions.open("c", False, _none(), START + 120, random)
    assert_equal(sessions.len(), 2)
    assert_false(_alive(sessions, stale.id, START + 120))
    assert_true(_alive(sessions, live.id, START + 120))
    assert_true(_alive(sessions, newest.id, START + 120))


# Catches: a cap of 0 that refuses every sign-in, or one that holds none.
def test_a_cap_of_zero_holds_one_session() raises:
    """Proves: `Sessions(0, ...)` holds one session, the latest."""
    var random = ApiRandom.counting()
    var sessions = Sessions(0, 1000, 1000)
    var first = sessions.open("a", False, _none(), START, random)
    var second = sessions.open("a", False, _none(), START, random)
    assert_equal(sessions.len(), 1)
    assert_false(_alive(sessions, first.id, START))
    assert_true(_alive(sessions, second.id, START))


# Catches: a sign-out that ends every session of the user, or one that answers true twice.
def test_a_session_ended_by_its_cookie_is_gone_and_a_second_end_finds_none() raises:
    """Proves: `close` answers true then false for one id, false for an unknown id, and leaves another session open."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var id = sessions.open("admin", False, _none(), START, random)
    var other = sessions.open("admin", False, _none(), START, random)
    assert_true(sessions.close(id.id))
    assert_false(sessions.close(id.id))
    assert_false(sessions.close("not-a-session"))
    assert_false(_alive(sessions, id.id, START))
    assert_true(_alive(sessions, other.id, START))


# Catches: a password change that signs another user out, or one that leaves a session of the user open.
def test_ending_a_user_ends_all_their_sessions_and_no_one_elses() raises:
    """Proves: `close_user("ann", none)` answers 2, 0 and 0 for "ann", "ann" again and "nobody", and bob's session lives."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var one = sessions.open("ann", False, _none(), START, random)
    var two = sessions.open("ann", False, _none(), START, random)
    var bob = sessions.open("bob", False, _none(), START, random)
    assert_equal(sessions.close_user("ann", Optional[String]()), 2)
    assert_equal(sessions.close_user("ann", Optional[String]()), 0)
    assert_equal(sessions.close_user("nobody", Optional[String]()), 0)
    assert_false(_alive(sessions, one.id, START))
    assert_false(_alive(sessions, two.id, START))
    assert_true(_alive(sessions, bob.id, START))


# Catches: a password change that signs the user who changed it out, or one that lets a foreign cookie shield the user's sessions.
def test_ending_a_user_can_spare_the_session_that_asked() raises:
    """Proves: `close_user("ann", two)` ends one session and keeps `two`; `close_user("ann", bob's id)` ends the other and keeps bob's."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var one = sessions.open("ann", False, _none(), START, random)
    var two = sessions.open("ann", False, _none(), START, random)
    var bob = sessions.open("bob", False, _none(), START, random)
    assert_equal(sessions.close_user("ann", Optional[String](two.id)), 1)
    assert_false(_alive(sessions, one.id, START))
    assert_true(_alive(sessions, two.id, START))
    assert_equal(sessions.close_user("ann", Optional[String](bob.id)), 1)
    assert_true(_alive(sessions, bob.id, START))


# Catches: a session left half made in the table, with an id and no CSRF token, or a failed draw that raises something else.
def test_a_session_that_cannot_draw_random_bytes_is_not_made() raises:
    """Proves: with `failing_from(2)` and with `failing()` `open` raises "no random bytes for a session id" and the table stays empty."""
    var sources = List[ApiRandom]()
    sources.append(ApiRandom.failing_from(2))
    sources.append(ApiRandom.failing())
    for i in range(len(sources)):
        var sessions = Sessions()
        var said = String()
        try:
            _ = sessions.open("admin", False, _none(), START, sources[i])
        except why:
            said = String(why)
        assert_equal(said, "no random bytes for a session id")
        assert_equal(sessions.len(), 0)
    assert_equal(sources[0].draws(), UInt64(2))
    assert_equal(sources[1].draws(), UInt64(1))


# Catches: a cleared flag that issues a new session, or one that is not stored.
def test_a_session_that_chose_a_password_no_longer_must_change_it() raises:
    """Proves: the view `clear_must_change` answers has `must_change` false, no `must_change_until` and the opened CSRF token."""
    var random = ApiRandom.counting()
    var sessions = Sessions()
    var opened = sessions.open("admin", True, Optional[UInt64](START + 3600), START, random)
    assert_true(opened.view.must_change)
    var cleared = sessions.clear_must_change(opened.id, START).value().copy()
    assert_equal(cleared.username, "admin")
    assert_false(cleared.must_change)
    assert_false(Bool(cleared.must_change_until))
    assert_equal(cleared.csrf, opened.csrf)
    var found = sessions.find(opened.id, START).value().copy()
    assert_false(found.must_change)
    assert_false(Bool(found.must_change_until))


# Catches: a cleared flag that revives an ended or expired session.
def test_clearing_must_change_of_an_unknown_or_ended_or_expired_session_finds_none() raises:
    """Proves: `clear_must_change` answers none for "nobody", for a closed session and for one idle 100 s."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 100, 1000)
    assert_false(Bool(sessions.clear_must_change("nobody", START)))
    var ended = sessions.open("admin", True, _none(), START, random)
    assert_true(sessions.close(ended.id))
    assert_false(Bool(sessions.clear_must_change(ended.id, START)))
    var idle = sessions.open("admin", True, _none(), START, random)
    assert_false(Bool(sessions.clear_must_change(idle.id, START + 100)))


# Catches: a restart that carries a session over, which would be state the design page says is not kept.
def test_a_restart_signs_every_session_out() raises:
    """Proves: after `rig.restart()` the `Api` holds no session and an id of the old one finds none."""
    var rig = ApiRig()
    var opened = rig.api.sessions.open("admin", False, _none(), rig.api.unix_now(), rig.api.random)
    assert_true(_alive(rig.api.sessions, opened.id, rig.api.unix_now()))
    rig.restart()
    assert_equal(rig.api.sessions.len(), 0)
    assert_false(_alive(rig.api.sessions, opened.id, rig.api.unix_now()))


# Catches: a find that moves the last use backwards when the clock was stepped back, which would shorten a session's life.
def test_a_find_moves_the_last_use_forward_only() raises:
    """Proves: the row's `last_seen` is START + 50 after finds at +50 and then at +10."""
    var random = ApiRandom.counting()
    var sessions = Sessions(8, 1000, 100_000)
    var opened = sessions.open("admin", False, _none(), START, random)
    assert_true(_alive(sessions, opened.id, START + 50))
    assert_true(_alive(sessions, opened.id, START + 10))
    assert_equal(sessions.rows[0].last_seen, START + 50)
    assert_equal(sessions.rows[0].created, START)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
