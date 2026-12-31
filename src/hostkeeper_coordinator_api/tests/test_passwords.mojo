# =============================================================================
# test_passwords.mojo -- the operator's passwords: the PHC string, verify and rehash, the absent verify, the policy, the cap on hashes.
# =============================================================================
#
# Owned by group G4 (accounts). Ports every test of crates/hostkeeper-coordinator/src/password_tests.rs under its Rust name, except the
# three that need the Rust crate or its file: `a_hash_of_another_argon2_variant_verifies_and_is_replaced_by_argon2id` and
# `an_old_argon2_version_is_replaced` (komira's Argon2idHash reads only `$argon2id$v=19$`: the Mojo tests of the stated difference are
# `a_hash_of_another_argon2_variant_is_wrong_and_spends_one_run` and `an_old_argon2_version_is_wrong_and_spends_one_run`),
# and the three that read the committed fixture (`the_committed_hashes_verify_as_typed`, `a_committed_hash_weaker_than_the_settings_is_replaced`
# are in test_password_rust_fixture.mojo; `the_committed_hashes_are_what_the_argon2_crate_writes` is Rust only: it needs the crate).
# `a_verify_that_replaces_a_weak_hash_runs_argon2_twice_and_a_current_one_once` builds its weak hash at a lower cost, not as Argon2i.
# Mojo-only tests: the order of the parameter checks, komira's caps, the NFKC expansion past komira's 1024 bytes, the clamp of a cap of 0 slots.
# Every hash here is made at the cheapest cost (m=8, t=1, p=1), and runs are counted, never timed.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from password import Argon2idCost, Argon2idHash
from unicode_norm import nfkc

from hostkeeper_coordinator_api.passwords import (
    HashSlots,
    PasswordError,
    PasswordSettings,
    Passwords,
    PolicyError,
    StoredHash,
    Verdict,
)

comptime GOOD: StaticString = "correct horse battery"


def _cheap() -> PasswordSettings:
    return PasswordSettings(8, 1, 1, 12)


def _passwords() raises -> Passwords:
    return Passwords.new(_cheap())


def _hash_under(settings: PasswordSettings, password: String) raises -> StoredHash:
    """A hash of `password` as an earlier release with `settings` would have stored it (NFKC first, as `Passwords.hash` does)."""
    var cost = Argon2idCost(settings.memory_kib, settings.iterations, settings.parallelism)
    return StoredHash(Argon2idHash.create(nfkc(password), cost).as_str())


def _refused(settings: PasswordSettings) -> Optional[PasswordError]:
    """The error `Passwords.new` refuses `settings` with; none when it takes them."""
    try:
        _ = Passwords.new(settings.copy())
    except e:
        return Optional[PasswordError](e.copy())
    return None


def _policy(p: Passwords, new: String, user: String, current: Optional[String] = None) -> Optional[PolicyError]:
    """The refusal of the policy; none when the password passes."""
    try:
        p.check_policy(new, user, current)
    except e:
        return Optional[PolicyError](e.copy())
    return None


def _is_right(verdict: Verdict) -> Bool:
    return verdict.kind == Verdict.RIGHT


def _kept(verdict: Verdict) -> Bool:
    """Right with no replacement hash."""
    return verdict.kind == Verdict.RIGHT and not verdict.rehash


def _replaced(verdict: Verdict) -> Bool:
    """Right with a replacement hash."""
    return verdict.kind == Verdict.RIGHT and Bool(verdict.rehash)


# Proves: a hash is an Argon2id PHC string with the settings' cost, and it verifies the password it was made of with no replacement.
# Catches: a hash in another form or at another cost than the settings name.
def test_a_hash_is_an_argon2id_phc_string_that_verifies_the_password() raises:
    var p = _passwords()
    var stored = p.hash(String(GOOD))
    assert_true(stored.as_str().startswith("$argon2id$v=19$m=8,t=1,p=1$"))
    assert_true(_kept(p.verify(String(GOOD), stored)))


# Proves: a password one character short, and the empty password, are wrong against a hash.
# Catches: a verify that matches a prefix or accepts an empty attempt.
def test_a_wrong_password_is_wrong() raises:
    var p = _passwords()
    var stored = p.hash(String(GOOD))
    assert_equal(p.verify("correct horse batter", stored).kind, Verdict.WRONG)
    assert_equal(p.verify("", stored).kind, Verdict.WRONG)


# Proves: two hashes of one password differ (a random salt each) and both verify it.
# Catches: a fixed salt, which makes equal passwords show equal hashes.
def test_two_hashes_of_one_password_differ_and_both_verify() raises:
    var p = _passwords()
    var a = p.hash(String(GOOD))
    var b = p.hash(String(GOOD))
    assert_true(a != b)
    assert_true(_is_right(p.verify(String(GOOD), a)))
    assert_true(_is_right(p.verify(String(GOOD), b)))


# Proves: a stored string that is not a hash is wrong for any password.
# Catches: a verify that raises, or accepts, on a damaged row.
def test_a_stored_string_that_is_not_a_hash_is_wrong() raises:
    var p = _passwords()
    assert_equal(p.verify("anything at all", StoredHash("not a hash")).kind, Verdict.WRONG)


# Proves: the default settings are the OWASP minimum: 19456 KiB, 2 passes, 1 lane, 12 characters.
# Catches: a default weakened below the minimum.
def test_the_default_settings_are_the_owasp_minimum() raises:
    assert_equal(PasswordSettings(), PasswordSettings(19456, 2, 1, 12))
    assert_equal(String(PasswordSettings()), "PasswordSettings { memory_kib: 19456, iterations: 2, parallelism: 1, min_length: 12 }")


# Proves: settings the algorithm refuses are refused when the coordinator is made, as `PasswordError.PARAMS` with the text in full.
# Catches: a coordinator that starts and then fails every login.
def test_settings_outside_the_algorithms_range_are_refused() raises:
    var err = _refused(PasswordSettings(1, 1, 1, 12))
    assert_true(Bool(err))
    assert_equal(err.value().kind, PasswordError.PARAMS)
    assert_equal(String(err.value()), "the password hash parameters are refused: memory cost is too small")


# Proves: the checks run in the algorithm's order and each has its text: memory below 8 and memory below 8 per lane are "memory cost is too small",
# no lane is "not enough threads", more than 0xFFFFFF lanes is "too many threads", no pass is "time cost is too small".
# Catches: a refusal that names another reason than the rule broken, or a setting the algorithm refuses that is taken.
def test_settings_are_judged_in_the_order_of_the_algorithm() raises:
    var prefix = String("the password hash parameters are refused: ")
    assert_equal(String(_refused(PasswordSettings(8, 1, 0, 12)).value()), prefix + "not enough threads")
    assert_equal(String(_refused(PasswordSettings(8, 1, 0x1000000, 12)).value()), prefix + "too many threads")
    assert_equal(String(_refused(PasswordSettings(15, 1, 2, 12)).value()), prefix + "memory cost is too small")
    assert_equal(String(_refused(PasswordSettings(8, 0, 1, 12)).value()), prefix + "time cost is too small")
    assert_false(Bool(_refused(PasswordSettings(16, 1, 2, 12))))


# Proves: settings above komira's caps (262144 KiB, 16 passes, 16 lanes) are refused with `PasswordError.PARAMS` too, because komira could
# not read back a hash made under them, and settings at the lane and pass caps are taken.
# Catches: a coordinator that stores hashes it can never verify.
def test_settings_above_komiras_caps_are_refused() raises:
    assert_equal(_refused(PasswordSettings(262145, 1, 1, 12)).value().kind, PasswordError.PARAMS)
    assert_equal(_refused(PasswordSettings(8, 17, 1, 12)).value().kind, PasswordError.PARAMS)
    assert_equal(_refused(PasswordSettings(1024, 1, 17, 12)).value().kind, PasswordError.PARAMS)
    assert_false(Bool(_refused(PasswordSettings(8, 16, 1, 12))))
    assert_false(Bool(_refused(PasswordSettings(128, 1, 16, 12))))


# Proves: a hash at a lower memory cost than the settings is replaced at a right password, by a hash at the settings' cost that is current.
# Catches: a stored hash that stays at the cost of the release that wrote it.
def test_a_hash_with_weaker_parameters_is_replaced_at_a_right_password() raises:
    var old = _hash_under(_cheap(), String(GOOD))
    var stronger = Passwords.new(PasswordSettings(16, 1, 1, 12))
    var verdict = stronger.verify(String(GOOD), old)
    assert_true(_replaced(verdict))
    var new = verdict.rehash.value().copy()
    assert_true(new.as_str().startswith("$argon2id$v=19$m=16,t=1,p=1$"))
    assert_true(_kept(stronger.verify(String(GOOD), new)))


# Proves: each parameter that grew (memory, passes, lanes) makes a replacement.
# Catches: a weakness test that looks at memory only.
def test_each_parameter_that_grew_makes_a_rehash() raises:
    var old = _hash_under(PasswordSettings(16, 1, 1, 12), String(GOOD))
    var grown = List[PasswordSettings]()
    grown.append(PasswordSettings(32, 1, 1, 12))
    grown.append(PasswordSettings(16, 2, 1, 12))
    grown.append(PasswordSettings(16, 1, 2, 12))
    for i in range(len(grown)):
        var p = Passwords.new(grown[i].copy())
        assert_true(_replaced(p.verify(String(GOOD), old)), String(grown[i]))


# Proves: a wrong password against a weaker hash is wrong and makes no replacement.
# Catches: a rehash made for whoever asks.
def test_a_wrong_password_never_makes_a_rehash() raises:
    var old = _hash_under(_cheap(), String(GOOD))
    var stronger = Passwords.new(PasswordSettings(8, 2, 1, 12))
    assert_equal(stronger.verify("not the password", old).kind, Verdict.WRONG)


# Proves: a hash stronger than the settings in every parameter is kept as it is.
# Catches: a replacement that weakens a hash.
def test_a_hash_stronger_than_the_settings_is_kept() raises:
    var strong = _hash_under(PasswordSettings(16, 2, 2, 12), String(GOOD))
    var passwords = _passwords()
    assert_true(_kept(passwords.verify(String(GOOD), strong)))


# Proves: the difference with the Rust: an Argon2i hash is not one komira reads, so it is wrong for the right password and spends one run.
# Catches: an Argon2i hash accepted, or refused without the work of a real verify.
def test_a_hash_of_another_argon2_variant_is_wrong_and_spends_one_run() raises:
    var p = _passwords()
    var other = StoredHash("$argon2i$v=19$m=8,t=1,p=1$AAECAwQFBgcICQoLDA0ODw$Df5QnPsxnm9jlneZqtPE2c4G1+mr75903MRdMO2p1gw")
    assert_equal(p.verify("correct horse battery", other).kind, Verdict.WRONG)
    assert_equal(p.argon2_runs, UInt64(1))


# Proves: the difference with the Rust: a `v=16` Argon2id hash is wrong for the right password and spends one run.
# Catches: an old-version hash accepted, or refused without the work of a real verify.
def test_an_old_argon2_version_is_wrong_and_spends_one_run() raises:
    var p = _passwords()
    var old = StoredHash("$argon2id$v=16$m=8,t=1,p=1$AAECAwQFBgcICQoLDA0ODw$Df5QnPsxnm9jlneZqtPE2c4G1+mr75903MRdMO2p1gw")
    assert_equal(p.verify("correct horse battery", old).kind, Verdict.WRONG)
    assert_equal(p.argon2_runs, UInt64(1))


# Proves: a password typed as the ligature and the fullwidth letters is the password typed plainly (NFKC before the hash).
# Catches: a password that cannot be typed on another keyboard.
def test_the_same_text_typed_two_ways_is_one_password() raises:
    var p = _passwords()
    var typed = chr(0xFB01) + "nd the " + chr(0xFF21) + chr(0xFF22) + chr(0xFF23) + chr(0xFF24) + " key"
    var stored = p.hash(typed)
    assert_true(_is_right(p.verify("find the ABCD key", stored)))


# Proves: a hash does not count as a verify, each verify does, and an absent verify counts as one.
# Catches: a counter that the login's constant-work test cannot rely on.
def test_verify_counts_each_verify_and_absent_spends_one() raises:
    var p = _passwords()
    assert_equal(p.verifies, UInt64(0))
    var stored = p.hash(String(GOOD))
    assert_equal(p.verifies, UInt64(0), "hashing is not a verify")
    _ = p.verify(String(GOOD), stored)
    assert_equal(p.verifies, UInt64(1))
    p.verify_absent(String(GOOD))
    assert_equal(p.verifies, UInt64(2))


# Proves: the longest password the policy takes (256 bytes) never matches the dummy hash an absent user is verified against.
# Catches: a dummy that a password can be found for.
def test_the_absent_verify_never_matches_even_the_longest_password() raises:
    var p = _passwords()
    var longest = String("x") * 256
    assert_false(Bool(_policy(p, longest, "admin")))
    assert_equal(p.verify(longest, p.dummy.copy()).kind, Verdict.WRONG)


# Proves: the dummy is an Argon2id hash at the settings' cost, so an absent verify costs what a real one does, and the settings are those given.
# Catches: an absent verify that is cheaper than a present one, which tells a caller which names exist.
def test_the_absent_verify_costs_the_parameters_of_a_real_one() raises:
    var p = _passwords()
    assert_true(p.dummy.as_str().startswith("$argon2id$v=19$m=8,t=1,p=1$"))
    assert_equal(p.settings, _cheap())


# Proves: the policy takes 12 characters and refuses 11 as `TOO_SHORT` naming the minimum.
# Catches: an off-by-one at the minimum.
def test_the_policy_takes_12_characters_and_refuses_11() raises:
    var p = _passwords()
    assert_false(Bool(_policy(p, "abcdefghijkl", "admin")))
    var short = _policy(p, "abcdefghijk", "admin")
    assert_equal(short.value().kind, PolicyError.TOO_SHORT)
    assert_equal(short.value().min, 12)


# Proves: the length is counted in characters: 12 two-byte characters pass and 11 three-byte ones (33 bytes) are short.
# Catches: a minimum counted in bytes, which lets a short password in and keeps a long one out.
def test_the_policy_counts_characters_not_bytes() raises:
    var p = _passwords()
    assert_false(Bool(_policy(p, String("é") * 12, "admin")))
    assert_equal(_policy(p, String("€") * 11, "admin").value().kind, PolicyError.TOO_SHORT)


# Proves: the minimum length is the setting's: 4 takes "abcd" and refuses "abc" naming 4.
# Catches: a minimum that is a constant.
def test_the_minimum_length_is_a_setting() raises:
    var p = Passwords.new(PasswordSettings(8, 1, 1, 4))
    assert_false(Bool(_policy(p, "abcd", "admin")))
    var short = _policy(p, "abc", "admin")
    assert_equal(short.value().kind, PolicyError.TOO_SHORT)
    assert_equal(short.value().min, 4)


# Proves: the policy takes 256 bytes and refuses 257 as `TOO_LONG`.
# Catches: a cap off by one, or none, which lets a password cost the hash more than its bound.
def test_the_policy_takes_256_bytes_and_refuses_257() raises:
    var p = _passwords()
    assert_false(Bool(_policy(p, String("a") * 256, "admin")))
    assert_equal(_policy(p, String("a") * 257, "admin").value().kind, PolicyError.TOO_LONG)


# Proves: the policy refuses the user's name, and the current password, and takes another current password.
# Catches: a password equal to the name, or a "change" to the same password.
def test_the_policy_refuses_the_user_name_and_the_current_password() raises:
    var p = _passwords()
    assert_equal(_policy(p, "administrator-1", "administrator-1").value().kind, PolicyError.SAME_AS_USER_NAME)
    var same = _policy(p, "correct horse battery", "admin", Optional[String]("correct horse battery"))
    assert_equal(same.value().kind, PolicyError.SAME_AS_CURRENT)
    assert_false(Bool(_policy(p, "correct horse battery", "admin", Optional[String]("another password"))))


# Proves: the comparison with the user name is on the normalised forms: the fullwidth spelling of "admin" plus "-operator" is the name "admin-operator".
# Catches: a name that gets past the policy by being typed in another form.
def test_the_policy_compares_the_normalised_forms() raises:
    var p = _passwords()
    var typed = chr(0xFF41) + chr(0xFF44) + chr(0xFF4D) + chr(0xFF49) + chr(0xFF4E) + "-operator"
    assert_equal(_policy(p, typed, "admin-operator").value().kind, PolicyError.SAME_AS_USER_NAME)


# Proves: the four policy texts name the rule and never a password, by equality.
# Catches: a refusal text that quotes what was typed.
def test_the_policy_texts_name_the_rule_and_never_a_password() raises:
    var p = _passwords()
    assert_equal(String(_policy(p, "abcdefghijk", "admin").value()), "the password must be at least 12 characters")
    assert_equal(String(_policy(p, String("a") * 257, "admin").value()), "the password must be at most 256 bytes")
    assert_equal(String(_policy(p, "administrator-1", "administrator-1").value()), "the password must not be the user name")
    var same = _policy(p, "correct horse battery", "admin", Optional[String]("correct horse battery"))
    assert_equal(String(same.value()), "the new password must differ from the current one")


# Proves: the printed forms of a stored hash and of the passwords hold no hash.
# Catches: a hash in a log line through a debug print.
def test_debug_output_holds_no_hash() raises:
    var p = _passwords()
    var stored = p.hash(String(GOOD))
    assert_equal(String(stored), "StoredHash(..)")
    assert_equal(
        String(p),
        "Passwords { settings: PasswordSettings { memory_kib: 8, iterations: 1, parallelism: 1, min_length: 12 }, .. }",
    )


# Proves: a cap of 2 gives two slots and refuses a third, gives one back when a slot is released, and takes them all back.
# Catches: a cap that does not bound the hashes in flight, or a slot that is never given back.
def test_the_cap_gives_out_its_slots_and_takes_them_back() raises:
    var slots = HashSlots(2)
    var first = slots.try_acquire()
    var second = slots.try_acquire()
    assert_true(Bool(first) and Bool(second))
    assert_equal(slots.running(), 2)
    assert_false(Bool(slots.try_acquire()), "a third hash must not start")
    first.value().release()
    var third = slots.try_acquire()
    assert_true(Bool(third))
    assert_false(Bool(slots.try_acquire()))
    second.value().release()
    third.value().release()
    assert_equal(slots.running(), 0)
    assert_true(Bool(slots.try_acquire()))


# Proves: copies of the cap share one count: a slot taken through one is not free through the other, and is again once released.
# Catches: a copy with a count of its own, which doubles the cap.
def test_clones_of_the_cap_share_it() raises:
    var slots = HashSlots(1)
    var other = slots.copy()
    var held = slots.try_acquire()
    assert_true(Bool(held))
    assert_false(Bool(other.try_acquire()))
    held.value().release()
    assert_true(Bool(other.try_acquire()))


# Proves: a cap of 0 is a cap of 1 (the Rust takes a non-zero count and the caller clamps).
# Catches: a cap of 0 that refuses every login.
def test_a_cap_of_zero_is_a_cap_of_one() raises:
    var slots = HashSlots(0)
    var held = slots.try_acquire()
    assert_true(Bool(held))
    assert_false(Bool(slots.try_acquire()))
    held.value().release()


# Proves: an unreadable stored hash ("", "placeholder", "$argon2id$garbage") is wrong and spends exactly one Argon2 run, as a real verify does.
# Catches: a login that answers faster for a row that holds no hash, which tells a caller which rows are placeholders.
def test_an_unreadable_stored_hash_spends_the_argon2_work_of_a_real_verify() raises:
    var p = _passwords()
    var stored = p.hash(String(GOOD))
    assert_equal(p.argon2_runs, UInt64(0))
    _ = p.verify("wrong horse battery", stored)
    assert_equal(p.argon2_runs, UInt64(1))
    var unreadable = List[String]()
    unreadable.append("")
    unreadable.append("placeholder")
    unreadable.append("$argon2id$garbage")
    for i in range(len(unreadable)):
        var before = p.argon2_runs
        assert_equal(p.verify("anything at all", StoredHash(unreadable[i])).kind, Verdict.WRONG, unreadable[i])
        assert_equal(p.argon2_runs, before + 1, unreadable[i])


# Proves: a 257-byte password is wrong even against a hash made of it, and against the dummy, and the work is still spent (2 runs).
# Catches: a password over the cap that verifies, or that skips the work.
def test_a_password_over_the_cap_never_verifies_even_against_a_hash_of_itself() raises:
    var p = _passwords()
    var long = String("x") * 257
    var stored = _hash_under(_cheap(), long)
    assert_equal(p.verify(long, stored).kind, Verdict.WRONG)
    assert_equal(p.verify(long, p.dummy.copy()).kind, Verdict.WRONG)
    assert_equal(p.argon2_runs, UInt64(2), "the work was still spent")


# Proves: the empty password verifies against the hash of nothing, and a 257-byte one does not (it is verified as nothing but never matches).
# Catches: an oversize password reduced to the empty one that then matches a hash of the empty password.
def test_a_password_over_the_cap_never_verifies_against_the_hash_of_nothing() raises:
    var p = _passwords()
    var empty = _hash_under(_cheap(), "")
    assert_true(_kept(p.verify("", empty)))
    assert_equal(p.verify(String("y") * 257, empty).kind, Verdict.WRONG)


# Proves: a verify that replaces a weak hash runs Argon2 twice (the verify and the rehash), a current hash once, a wrong password once.
# Catches: a rehash whose cost is not counted, which a test of constant work then misses.
def test_a_verify_that_replaces_a_weak_hash_runs_argon2_twice_and_a_current_one_once() raises:
    var p = Passwords.new(PasswordSettings(16, 1, 1, 12))
    var weak = _hash_under(_cheap(), String(GOOD))
    var before = p.argon2_runs
    assert_true(_replaced(p.verify(String(GOOD), weak)))
    assert_equal(p.argon2_runs, before + 2, "the verify and the rehash")
    var current = p.hash(String(GOOD))
    before = p.argon2_runs
    assert_true(_kept(p.verify(String(GOOD), current)))
    assert_equal(p.argon2_runs, before + 1)
    assert_equal(p.verify("another horse battery", current).kind, Verdict.WRONG)
    assert_equal(p.argon2_runs, before + 2, "a wrong password still runs once")


# Proves: the difference with the Rust: 85 characters of U+FDFA (255 bytes, under the policy's cap) normalise to over komira's 1024 bytes, and
# `hash` refuses them as `PasswordError.HASH` instead of hashing them.
# Catches: a raise that escapes as another error, or a hash of a truncated password.
def test_a_password_that_normalises_past_komiras_cap_is_a_hash_error() raises:
    var p = _passwords()
    var long = chr(0xFDFA) * 85
    assert_false(Bool(_policy(p, long, "admin")))
    var caught = Optional[PasswordError]()
    try:
        _ = p.hash(long)
    except e:
        caught = Optional[PasswordError](e.copy())
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, PasswordError.HASH)
    assert_true(String(caught.value()).startswith("a password could not be hashed: "))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
