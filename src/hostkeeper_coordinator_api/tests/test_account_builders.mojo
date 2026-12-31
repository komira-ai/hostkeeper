# =============================================================================
# test_account_builders.mojo -- the changes made to the accounts: users and tokens added, edited and removed, and whose bearer a token is.
# =============================================================================
#
# Owned by group G4 (accounts). Ports the builder tests of crates/hostkeeper-coordinator/src/accounts_tests.rs
# (`a_name_is_one_name_of_the_token_grammar_for_a_user_or_a_token`, `a_hash_that_is_not_a_phc_string_is_refused`,
# `a_token_digest_is_64_lowercase_hex_digits_and_belongs_to_one_token`, `the_last_enabled_user_cannot_be_disabled_or_deleted`,
# `an_edit_changes_the_record_and_never_the_name`, `an_edit_that_disables_the_last_enabled_user_is_refused`) and every test of
# accounts_owner_tests.rs. A record "written without an owner" is read through `Accounts.of_records` (the Rust reads a file the Mojo store
# does not have). The tests of the data (`a_password_hash_is_not_in_the_debug_text_or_the_error_of_a_record`,
# `accounts_made_with_a_token_whose_name_is_not_a_name_are_refused`, `a_token_record_that_does_not_read_is_refused_naming_the_record`,
# `records_are_read_under_their_keys_and_refused_by_the_place_that_held_them`) are the store package's, in tests/test_types_accounts.mojo; the
# file-store tests are not ported (the Mojo store is Postgres only). The AccountStore tests are in test_account_store.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, Record, User
from hostkeeper_coordinator_store.errors_accounts import AccountsError, TokenNameError

from hostkeeper_coordinator_api.account_builders import (
    UserEdit,
    acting_owner,
    enabled_users,
    tokens_of,
    with_enabled,
    with_token,
    with_user,
    with_user_edited,
    without_token,
    without_user,
)

comptime HASH: StaticString = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"


def _user(name: String) -> User:
    var u = User()
    u.name = name.copy()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1_800_000_000
    return u^


def _token(name: String, fill: String, owner: String = "alice") -> ApiToken:
    var t = ApiToken()
    t.name = name.copy()
    t.sha256 = fill * 64
    t.owner = owner.copy()
    t.created_by = owner.copy()
    t.created_at = 1_800_000_100
    return t^


def _with(users: List[String]) raises -> Accounts:
    var held = Accounts()
    for i in range(len(users)):
        held = with_user(held, _user(users[i]))
    return held^


def _record(name: String, json: String) raises -> Record:
    return Record(name, parse_document(json))


struct _Hash(UserEdit):
    """An edit that puts `hash` in the record."""

    var hash: String

    def __init__(out self, hash: String):
        self.hash = hash.copy()

    def apply(mut self, mut user: User):
        user.hash = self.hash.copy()


struct _Mutate(UserEdit):
    """An edit that sets what it is told to, and tries to rename the record when `rename` is set."""

    var must_change: Bool
    var expires: Optional[UInt64]
    var rename: Optional[String]
    var disable: Bool

    def __init__(out self, must_change: Bool, expires: Optional[UInt64], rename: Optional[String], disable: Bool):
        self.must_change = must_change
        self.expires = expires
        self.rename = rename.copy()
        self.disable = disable

    def apply(mut self, mut user: User):
        if self.must_change:
            user.must_change = True
        if self.expires:
            user.initial_expires_at = self.expires
        if self.rename:
            user.name = self.rename.value().copy()
        if self.disable:
            user.enabled = False


struct _Nothing(UserEdit):
    def __init__(out self):
        pass

    def apply(mut self, mut user: User):
        pass


def _err_user(held: Accounts, var user: User) -> Optional[AccountsError]:
    try:
        _ = with_user(held, user^)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _err_token(held: Accounts, var token: ApiToken) -> Optional[AccountsError]:
    try:
        _ = with_token(held, token^)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _err_edit[E: UserEdit](held: Accounts, name: String, var edit: E) -> Optional[AccountsError]:
    try:
        _ = with_user_edited(held, name, edit^)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _err_enabled(held: Accounts, name: String, enabled: Bool) -> Optional[AccountsError]:
    try:
        _ = with_enabled(held, name, enabled)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _err_without_user(held: Accounts, name: String) -> Optional[AccountsError]:
    try:
        _ = without_user(held, name)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _err_without_token(held: Accounts, name: String) -> Optional[AccountsError]:
    try:
        _ = without_token(held, name)
    except e:
        return Optional[AccountsError](e.copy())
    return None


def _names(tokens: List[ApiToken]) -> List[String]:
    var out = List[String]()
    for i in range(len(tokens)):
        out.append(tokens[i].name.copy())
    return out^


# Proves: a user or a token is added only under a name of the token grammar that the audit does not use for its own changes, users and tokens share
# one namespace in both directions, and a name used twice is refused whichever it is.
# Catches: a user and a token that both answer to `alice`, so the audit's `by` means two things.
def test_a_name_is_one_name_of_the_token_grammar_for_a_user_or_a_token() raises:
    var held = with_token(_with(List[String]("alice")), _token("ci-ops", "a"))
    var bad = List[String]("", "Alice", "al_ice", String("a") * 33)
    for i in range(len(bad)):
        var refused = _err_user(held, _user(bad[i]))
        assert_true(Bool(refused), bad[i])
        assert_equal(refused.value().kind, AccountsError.NAME, bad[i])
        assert_equal(refused.value().token_name.kind, TokenNameError.GRAMMAR, bad[i])
    var reserved = List[String]("coordinator", "ci")
    for i in range(len(reserved)):
        var as_user = _err_user(held, _user(reserved[i]))
        assert_equal(as_user.value().kind, AccountsError.NAME)
        assert_equal(as_user.value().token_name.kind, TokenNameError.RESERVED)
        var as_token = _err_token(held, _token(reserved[i], "b"))
        assert_equal(as_token.value().kind, AccountsError.NAME)
        assert_equal(as_token.value().token_name.kind, TokenNameError.RESERVED)
    assert_equal(String(_err_user(held, _user("alice")).value()), "the name alice is already a user's or a token's")
    var user_as_token = _err_user(held, _user("ci-ops")).value()
    assert_equal(user_as_token.kind, AccountsError.TAKEN)
    assert_equal(user_as_token.name, "ci-ops")
    var token_as_user = _err_token(held, _token("alice", "b")).value()
    assert_equal(token_as_user.kind, AccountsError.TAKEN)
    assert_equal(token_as_user.name, "alice")
    var token_twice = _err_token(held, _token("ci-ops", "b")).value()
    assert_equal(token_twice.kind, AccountsError.TAKEN)
    assert_equal(token_twice.name, "ci-ops")
    assert_false(Bool(_err_user(held, _user("bob-2"))))


# Proves: a user record holds a PHC string in the hash's place: plaintext starting with `$`, another algorithm, too few parts, a character outside PHC
# and a string over 512 bytes are refused with the full text on creation, and as `HASH` naming the user when an edit leaves one.
# Catches: a plaintext password written into the store because a caller passed it for its hash.
def test_a_hash_that_is_not_a_phc_string_is_refused() raises:
    var held = _with(List[String]("alice"))
    var bad = List[String](
        "hunter2hunter2",
        "",
        "$plain",
        "$ecret-passw0rd",
        "$1$salt$aGFzaA",
        "$2y$10$abcdefghijklmnopqrstuuabcdefghijklmnopqrstuvwxyz01234",
        "$pbkdf2-sha256$i=1$c2FsdA$aGFzaA",
        "$argon2id$v=19$m=1,t=1,p=1$c2FsdA",
        "$argon2id$v=19$m=1,t=1,p=1$c2 FsdA$aGFzaA",
        String(HASH) + String("a") * 512,
    )
    for i in range(len(bad)):
        var made = _user("bob")
        made.hash = bad[i].copy()
        assert_equal(
            String(_err_user(held, made^).value()),
            "the password hash of bob is not an Argon2id PHC string of at most 512 bytes",
            bad[i],
        )
        var edited = _err_edit(held, "alice", _Hash(bad[i]))
        assert_equal(edited.value().kind, AccountsError.HASH, bad[i])
        assert_equal(edited.value().name, "alice", bad[i])


# Proves: a token's digest is 64 lowercase hex digits (63, an upper-case letter, a letter past f and none are refused with the text, naming the token),
# and a second token with a taken digest is refused naming both, the one that sorts first first.
# Catches: one secret that answers to two names, or a digest no bearer can ever match.
def test_a_token_digest_is_64_lowercase_hex_digits_and_belongs_to_one_token() raises:
    var held = with_token(_with(List[String]("alice")), _token("ci-ops", "a"))
    var bad = List[String](String("a") * 63, String("A") * 64, String("g") * 64, "")
    for i in range(len(bad)):
        var token = _token("backup", "b")
        token.sha256 = bad[i].copy()
        assert_equal(
            String(_err_token(held, token^).value()), "the sha256 of the token backup is not 64 lowercase hex digits"
        )
    assert_equal(String(_err_token(held, _token("backup", "a")).value()), "the tokens backup and ci-ops have the same sha256")
    assert_false(Bool(_err_token(held, _token("backup", "b"))))


# Proves: the last enabled user cannot be disabled or deleted however many disabled users remain, either is allowed once another is enabled,
# disabling a disabled user returns equal accounts, and deleting a disabled user is allowed.
# Catches: a farm locked out of its own UI by an admin who disabled or removed the last way in.
def test_the_last_enabled_user_cannot_be_disabled_or_deleted() raises:
    var held = with_enabled(_with(List[String]("alice", "zed")), "alice", False)
    assert_equal(enabled_users(held), 1)
    var disable = _err_enabled(held, "zed", False).value()
    assert_equal(disable.kind, AccountsError.LAST_ENABLED)
    assert_equal(String(disable), "the last enabled user cannot be disabled or deleted")
    var delete = _err_without_user(held, "zed").value()
    assert_equal(delete.kind, AccountsError.LAST_ENABLED)
    assert_equal(String(delete), "the last enabled user cannot be disabled or deleted")
    assert_true(with_enabled(held, "alice", False) == held)
    assert_equal(len(without_user(held, "alice").users()), 1)
    var both = with_enabled(held, "alice", True)
    assert_equal(enabled_users(both), 2)
    assert_equal(enabled_users(with_enabled(both, "zed", False)), 1)
    assert_equal(enabled_users(without_user(both, "zed")), 1)


# Proves: an edit changes the fields it is given and never the name the record is kept under, the original is untouched, and a user or token that
# is not there is refused by name for each change.
# Catches: an edit that renames a record away from its key, which a load would then read as another user.
def test_an_edit_changes_the_record_and_never_the_name() raises:
    var held = _with(List[String]("alice"))
    var edited = with_user_edited(
        held, "alice", _Mutate(True, Optional[UInt64](1_800_003_600), Optional[String]("mallory"), False)
    )
    var alice = edited.user("alice").value().copy()
    assert_equal(alice.name, "alice")
    assert_true(alice.must_change)
    assert_equal(alice.initial_expires_at.value(), UInt64(1_800_003_600))
    assert_false(Bool(edited.user("mallory")))
    assert_false(held.user("alice").value().must_change, "the original is untouched")
    assert_equal(String(_err_edit(held, "bob", _Nothing()).value()), "there is no user named bob")
    assert_equal(String(_err_enabled(held, "bob", True).value()), "there is no user named bob")
    assert_equal(String(_err_without_user(held, "bob").value()), "there is no user named bob")
    assert_equal(String(_err_without_token(held, "ci-ops").value()), "there is no API token named ci-ops")
    var with_one = with_token(held, _token("ci-ops", "a"))
    assert_false(Bool(without_token(with_one, "ci-ops").token("ci-ops")))


# Proves: an edit that disables the only enabled user is refused as `LAST_ENABLED` (even beside another change), an edit of another field is allowed,
# and an edit that disables a user while another stays enabled is allowed.
# Catches: an admin screen that resets and disables the only admin in one edit, leaving nobody able to sign in.
def test_an_edit_that_disables_the_last_enabled_user_is_refused() raises:
    var held = with_enabled(_with(List[String]("alice", "zed")), "alice", False)
    var refused = _err_edit(held, "zed", _Mutate(True, None, None, True))
    assert_equal(refused.value().kind, AccountsError.LAST_ENABLED)
    var kept = with_user_edited(held, "zed", _Mutate(True, None, None, False))
    assert_true(kept.user("zed").value().must_change)
    var both = _with(List[String]("alice", "zed"))
    assert_equal(enabled_users(with_user_edited(both, "zed", _Mutate(False, None, None, True))), 1)


# Proves: a token record with no owner (written before tokens had owners) reads as owned by `created_by`, whose name it acts as, and a record with an
# owner keeps it whoever made it; the owner is in the record's JSON.
# Catches: a token made in the UI before this release that stops working, or acts as its own name, after the upgrade; and an owner lost on the next write.
def test_a_record_without_an_owner_reads_as_owned_by_its_maker_and_is_written_with_one() raises:
    var users = List[Record]()
    users.append(_record("erin", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"coordinator","created_at":1}'))
    users.append(_record("dana", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"erin","created_at":2}'))
    var tokens = List[Record]()
    tokens.append(_record("devbox", '{"sha256":"' + String("a") * 64 + '","created_by":"erin","created_at":3}'))
    tokens.append(_record("robot", '{"sha256":"' + String("b") * 64 + '","owner":"dana","created_by":"erin","created_at":4}'))
    var held = Accounts.of_records("accounts", users, tokens)
    assert_equal(held.token("devbox").value().owner, "erin")
    assert_equal(held.token("devbox").value().created_by, "erin")
    assert_equal(held.token("robot").value().owner, "dana")
    assert_equal(held.token("robot").value().created_by, "erin")
    assert_equal(acting_owner(held, "devbox").value().name, "erin")
    assert_equal(acting_owner(held, "robot").value().name, "dana")
    assert_true(write_text(held.to_json()).find('"devbox":{"sha256":"' + String("a") * 64 + '","owner":"erin"') >= 0)


# Proves: a token acts as its owner only while the owner is an enabled user: as no one once the owner is disabled, as the owner again once enabled, a
# token whose owner is no user (a legacy record) acts as no one, and a name that is no token's acts as no one.
# Catches: a disabled person's script that keeps working, and a token that falls back to acting as its own name or its maker's.
def test_a_token_acts_as_its_owner_only_while_the_owner_is_an_enabled_user() raises:
    var held = with_token(_with(List[String]("erin", "zed")), _token("devbox", "a", "erin"))
    assert_equal(acting_owner(held, "devbox").value().name, "erin")
    var disabled = with_enabled(held, "erin", False)
    assert_false(Bool(acting_owner(disabled, "devbox")))
    var enabled = with_enabled(disabled, "erin", True)
    assert_equal(acting_owner(enabled, "devbox").value().name, "erin")
    assert_false(Bool(acting_owner(held, "nothing")))
    var users = List[Record]()
    users.append(_record("erin", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"coordinator","created_at":1}'))
    var tokens = List[Record]()
    tokens.append(_record("legacy", '{"sha256":"' + String("c") * 64 + '","created_by":"ops-file","created_at":3}'))
    var legacy = Accounts.of_records("accounts", users, tokens)
    assert_equal(legacy.token("legacy").value().owner, "ops-file")
    assert_false(Bool(acting_owner(legacy, "legacy")))


# Proves: a token is added only with an owner who is a user (a disabled one too), the refusal names the owner (an empty one included, by the text),
# a token with no owner is owned by its maker, and a refused add adds nothing.
# Catches: a token owned by no one, which would be stored and refused at every call, or owned by a name a user made later would inherit.
def test_a_token_is_added_only_for_an_owner_who_is_a_user() raises:
    var held = with_enabled(_with(List[String]("erin", "zed")), "zed", False)
    var no_user = _err_token(held, _token("robot", "a", "bob")).value()
    assert_equal(no_user.kind, AccountsError.NO_USER)
    assert_equal(no_user.name, "bob")
    assert_equal(String(no_user), "there is no user named bob")
    var ownerless = _token("robot", "a", "")
    assert_equal(String(_err_token(held, ownerless^).value()), "there is no user named ")
    assert_false(Bool(_err_token(held, _token("robot", "a", "zed"))))
    var by_maker = _token("robot", "a", "erin")
    by_maker.owner = String()
    assert_equal(with_token(held, by_maker^).token("robot").value().owner, "erin")
    assert_equal(len(held.tokens()), 0)


# Proves: deleting a user removes every token they own and no other, `tokens_of` lists a user's tokens in name order, and a user made later under the
# name owns none of them.
# Catches: a deleted person's token that comes back to life when a user of the same name is made, and a deletion that takes another user's token.
def test_deleting_a_user_removes_the_tokens_they_own_and_no_other() raises:
    var held = _with(List[String]("erin", "zed"))
    held = with_token(held, _token("devbox", "a", "zed"))
    held = with_token(held, _token("ci-ops", "b", "zed"))
    held = with_token(held, _token("laptop", "c", "erin"))
    var owned = _names(tokens_of(held, "zed"))
    assert_equal(len(owned), 2)
    assert_equal(owned[0], "ci-ops")
    assert_equal(owned[1], "devbox")
    var deleted = without_user(held, "zed")
    var left = _names(deleted.tokens())
    assert_equal(len(left), 1)
    assert_equal(left[0], "laptop")
    var again = with_user(deleted, _user("zed"))
    assert_equal(len(tokens_of(again, "zed")), 0)
    assert_false(Bool(acting_owner(again, "devbox")))


# Proves: a legacy token whose maker was deleted before this release acts as no one and is dropped when a user is made under the maker's name: the new
# user owns no token, the old secret acts as no one, and another user's token stays.
# Catches: a deleted person's old token that a new user of the same name inherits, with that user's console and SSH rights.
def test_a_user_made_under_a_gone_makers_name_does_not_inherit_the_old_token() raises:
    var users = List[Record]()
    users.append(_record("erin", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"coordinator","created_at":1}'))
    var tokens = List[Record]()
    tokens.append(_record("old", '{"sha256":"' + String("a") * 64 + '","created_by":"gone","created_at":3}'))
    tokens.append(_record("kept", '{"sha256":"' + String("b") * 64 + '","created_by":"erin","created_at":4}'))
    var held = Accounts.of_records("accounts", users, tokens)
    assert_false(Bool(acting_owner(held, "old")))
    var again = with_user(held, _user("gone"))
    assert_false(Bool(again.token("old")))
    assert_false(Bool(acting_owner(again, "old")))
    assert_equal(len(tokens_of(again, "gone")), 0)
    assert_equal(acting_owner(again, "kept").value().name, "erin")


# Proves: a record rewritten without an owner (after a rollback) is owned by its maker again, who acts as the owner when a user.
# Catches: a rollback and roll-forward that leaves a token acting as someone it was never tied to, other than its maker.
def test_a_record_rewritten_without_an_owner_is_owned_by_its_maker_again() raises:
    var users = List[Record]()
    users.append(_record("erin", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"coordinator","created_at":1}'))
    users.append(_record("dana", '{"hash":"' + String(HASH) + '","enabled":true,"created_by":"erin","created_at":2}'))
    var tokens = List[Record]()
    tokens.append(_record("robot", '{"sha256":"' + String("a") * 64 + '","created_by":"dana","created_at":3}'))
    var held = Accounts.of_records("accounts", users, tokens)
    assert_equal(acting_owner(held, "robot").value().name, "dana")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
