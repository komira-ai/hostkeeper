# =============================================================================
# test_password_rust_fixture.mojo -- a password hash written by Rust verifies.
# =============================================================================
#
# Owned by group G4 (accounts). Reads crates/hostkeeper-coordinator/tests/fixtures/passwords/phc.tsv (staged as fixtures/passwords/phc.tsv by
# `test_data`): the file the Rust tests `password_tests::the_committed_hashes_verify_as_typed` and `a_committed_hash_weaker_than_the_settings_is_replaced`
# read, whose rows are Argon2id (RFC 9106) of the NFKC form of the password and the vector of komira's README that the Rust `argon2` crate wrote.
# `password_tests::the_committed_hashes_are_what_the_argon2_crate_writes` (Rust only) recomputes every row with that crate.
# The rows are read as typed: the tab-separated password is not normalised by this file, `Passwords.verify` does that.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.passwords import PasswordError, PasswordSettings, Passwords, StoredHash, Verdict

comptime FIXTURE: StaticString = "fixtures/passwords/phc.tsv"


@fieldwise_init
struct _Row(Copyable, Movable):
    var typed: String
    var phc: String


def _rows() raises -> List[_Row]:
    """The rows of the file: a line that does not start with `#`, split at its first tab."""
    var text: String
    with open(String(FIXTURE), "r") as file:
        text = file.read()
    var rows = List[_Row]()
    for line in text.split("\n"):
        var one = String(line)
        if one == "" or one.startswith("#"):
            continue
        var tab = one.find("\t")
        assert_true(tab >= 0, "a row is a password, a tab and a hash")
        rows.append(_Row(String(one[byte=:tab]), String(one[byte = tab + 1 :])))
    return rows^


def _cheap() -> PasswordSettings:
    return PasswordSettings(8, 1, 1, 12)


# Proves: every committed row verifies as typed under the cheap settings with no replacement (even the m=19456 and p=2 rows, which are stronger
# than the settings), and a wrong password is wrong against each; the file holds eight rows.
# Catches: a hash Rust writes that the Mojo coordinator refuses at login, which would lock out every user a Rust coordinator made.
def test_the_committed_hashes_verify_as_typed() raises:
    var p = Passwords.new(_cheap())
    var rows = _rows()
    for i in range(len(rows)):
        var stored = StoredHash(rows[i].phc)
        var right = p.verify(rows[i].typed, stored)
        assert_equal(right.kind, Verdict.RIGHT, rows[i].typed + " against " + rows[i].phc)
        assert_false(Bool(right.rehash), rows[i].phc)
        assert_equal(p.verify("not the password at all", stored).kind, Verdict.WRONG, rows[i].phc)
    assert_equal(len(rows), 8, "the file holds eight rows")


# Proves: the m=8 row under settings m=16 is right with a replacement that starts `$argon2id$v=19$m=16,t=1,p=1$`, and the replacement then verifies
# with none of its own.
# Catches: a cost upgrade that does not reach a hash Rust wrote.
def test_a_committed_hash_weaker_than_the_settings_is_replaced() raises:
    var weaker = Passwords.new(PasswordSettings(16, 1, 1, 12))
    var rows = _rows()
    var found = False
    for i in range(len(rows)):
        if not rows[i].phc.startswith("$argon2id$v=19$m=8,t=1,p=1$AAECAwQFBgcICQoLDA0ODw"):
            continue
        found = True
        var verdict = weaker.verify(rows[i].typed, StoredHash(rows[i].phc))
        assert_equal(verdict.kind, Verdict.RIGHT)
        assert_true(Bool(verdict.rehash))
        var new = verdict.rehash.value().copy()
        assert_true(new.as_str().startswith("$argon2id$v=19$m=16,t=1,p=1$"))
        var again = weaker.verify(rows[i].typed, new)
        assert_equal(again.kind, Verdict.RIGHT)
        assert_false(Bool(again.rehash))
    assert_true(found, "the first row is in the file")


# Proves: the p=2 row (two lanes) and the m=19456,t=2 row verify under the default settings too, with no replacement.
# Catches: lanes read wrongly, which only a multi-lane hash from Rust shows.
def test_the_lane_row_and_the_default_cost_row_verify_under_the_defaults() raises:
    var p = Passwords.new(PasswordSettings(19456, 2, 1, 12))
    var rows = _rows()
    var checked = 0
    for i in range(len(rows)):
        if rows[i].phc.startswith("$argon2id$v=19$m=19456,t=2,p=1$") or rows[i].phc.startswith("$argon2id$v=19$m=16,t=1,p=2$"):
            var verdict = p.verify(rows[i].typed, StoredHash(rows[i].phc))
            assert_equal(verdict.kind, Verdict.RIGHT, rows[i].phc)
            if rows[i].phc.startswith("$argon2id$v=19$m=19456"):
                assert_false(Bool(verdict.rehash))
            checked += 1
    assert_equal(checked, 2)


# Proves: settings above komira's caps are refused when the coordinator is made, with `PasswordError.PARAMS` (the coordinator would otherwise
# store hashes it cannot read back).
# Catches: the cap being found at the first login instead of at start.
def test_settings_above_komiras_caps_are_refused_when_the_coordinator_is_made() raises:
    var refused = Optional[PasswordError]()
    try:
        _ = Passwords.new(PasswordSettings(262145, 2, 1, 12))
    except e:
        refused = Optional[PasswordError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, PasswordError.PARAMS)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
