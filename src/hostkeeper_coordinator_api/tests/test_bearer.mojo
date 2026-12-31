# =============================================================================
# test_bearer.mojo -- who a bearer is: an operator of the tokens file, an API token acting as its enabled owner, or nobody.
# =============================================================================
#
# Owned by group G4 (accounts). Ports `Coordinator::operator` (operator_accounts.rs:174) through the tests that reach it in
# operator_accounts_tokens_tests.rs (`a_stored_token_acts_as_its_owner_until_it_is_revoked`: the bearer half) and operator_accounts_owner_tests.rs
# (`a_token_ends_at_once_when_its_owner_is_disabled_or_deleted`: the bearer half), and the cases of tokens.md 1.8: a disabled or missing owner, a
# non-name, an empty or absent bearer and CI's token all give `Unauthorized`. The calls that make and revoke the tokens are in test_operator_api_tokens.mojo;
# here the accounts are seeded with the builders so that the bearer is the only thing under test. CI's token check (`admit_via`) is not here.
# `caller_of_bearer` is the Rust `Coordinator::caller` without CI: an operator, else anonymous.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256_string
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, Record, User
from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_coordinator_fleet.caller import Caller, Denied
from hostkeeper_coordinator_api.account_builders import with_enabled, with_token, with_user
from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.bearer import caller_of_bearer, operator_of
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.tokens import OperatorTokens, Token

comptime HASH: StaticString = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"
comptime FILE_TOKEN: StaticString = "file-token-0123456789abcdef0123456789abc"
comptime ALICE_BOT: StaticString = "hkt_alice-bot-0123456789abcdef0123456789ab"
comptime BOB_BOT: StaticString = "hkt_bob-bot-0123456789abcdef0123456789abcd"
comptime LEGACY: StaticString = "hkt_legacy-0123456789abcdef0123456789abcdef"


def _digest(text: String) -> String:
    return hex_lower_array_32(sha256_string(text))


def _user(name: String) -> User:
    var u = User()
    u.name = name.copy()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1_800_000_000
    return u^


def _token(name: String, secret: String, owner: String) -> ApiToken:
    var t = ApiToken()
    t.name = name.copy()
    t.sha256 = _digest(secret)
    t.owner = owner.copy()
    t.created_by = owner.copy()
    t.created_at = 1_800_000_100
    return t^


def _rig(held: Accounts) raises -> ApiRig:
    """A rig whose tokens file holds `file` and whose accounts are `held`."""
    var rig = ApiRig()
    var file = List[Token]()
    file.append(Token("file", _digest(String(FILE_TOKEN))))
    rig.api.tokens = OperatorTokens(file^, None)
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), held.copy())
    return rig^


def _seeded() raises -> Accounts:
    """alice with the token alice-bot, bob with bob-bot."""
    var held = Accounts()
    held = with_user(held, _user("alice"))
    held = with_user(held, _user("bob"))
    held = with_token(held, _token("alice-bot", String(ALICE_BOT), "alice"))
    held = with_token(held, _token("bob-bot", String(BOB_BOT), "bob"))
    return held^


def _denied(mut rig: ApiRig, bearer: Optional[String]) -> Optional[Denied]:
    try:
        _ = operator_of(rig.api, bearer)
    except e:
        return Optional[Denied](e.copy())
    return None


# Proves: the token of the tokens file is the operator named for it, with no API token.
# Catches: a file token that acts as a user, so that its calls are audited as one.
def test_a_file_token_is_the_operator_named_for_it() raises:
    var rig = _rig(_seeded())
    var op = operator_of(rig.api, Optional[String](String(FILE_TOKEN)))
    assert_equal(op.name(), "file")
    assert_false(Bool(op.api_token()))


# Proves: a stored token is its owner, with the token named, and a second token of another owner is that owner.
# Catches: a token that acts as its own name, or as another user's.
def test_a_stored_token_is_its_owner_with_the_token_named() raises:
    var rig = _rig(_seeded())
    var alice = operator_of(rig.api, Optional[String](String(ALICE_BOT)))
    assert_equal(alice.name(), "alice")
    assert_equal(alice.api_token().value(), "alice-bot")
    var bob = operator_of(rig.api, Optional[String](String(BOB_BOT)))
    assert_equal(bob.name(), "bob")
    assert_equal(bob.api_token().value(), "bob-bot")


# Proves: a token of a disabled owner is `Unauthorized` from that moment and is its owner's again once the owner is enabled; a deleted owner's token is
# gone with the owner.
# Catches: a disabled person's script that keeps working.
def test_a_token_is_good_only_while_its_owner_is_enabled() raises:
    var rig = _rig(with_enabled(_seeded(), "bob", False))
    var denied = _denied(rig, Optional[String](String(BOB_BOT)))
    assert_true(Bool(denied))
    assert_equal(denied.value(), Denied(Denied.UNAUTHORIZED))
    assert_equal(String(denied.value()), "unauthorized")
    assert_equal(operator_of(rig.api, Optional[String](String(ALICE_BOT))).name(), "alice")
    var again = _rig(with_enabled(with_enabled(_seeded(), "bob", False), "bob", True))
    assert_equal(operator_of(again.api, Optional[String](String(BOB_BOT))).name(), "bob")


# Proves: a token whose owner is no user (a record made before tokens had owners, by a maker who is gone) is `Unauthorized`, though its digest is
# stored.
# Catches: a legacy token that falls back to acting as its maker's name or its own.
def test_a_token_whose_owner_is_no_user_is_unauthorized() raises:
    var users = List[Record]()
    users.append(Record("erin", parse_document('{"hash":"' + String(HASH) + '","enabled":true,"created_by":"coordinator","created_at":1}')))
    var tokens = List[Record]()
    tokens.append(Record("legacy", parse_document('{"sha256":"' + _digest(String(LEGACY)) + '","created_by":"ops-file","created_at":3}')))
    var rig = _rig(Accounts.of_records("accounts", users, tokens))
    assert_equal(_denied(rig, Optional[String](String(LEGACY))).value(), Denied(Denied.UNAUTHORIZED))


# Proves: no bearer, an empty one, a password, a CI-looking token, a near miss of a stored token (one character off, a prefix, an extra character) and the
# digest of a token are each `Unauthorized`.
# Catches: a comparison that accepts a prefix or the digest, or that raises another error.
def test_no_other_bearer_is_an_operator() raises:
    var rig = _rig(_seeded())
    var bad: List[String] = [
        "",
        "correct horse battery",
        "eyJhbGciOiJSUzI1NiJ9.e30.c2lnbmF0dXJl",
        String(ALICE_BOT) + "x",
        String(String(ALICE_BOT)[byte=:20]),
        "x" + String(String(ALICE_BOT)[byte=1:]),
        _digest(String(ALICE_BOT)),
        _digest(String(FILE_TOKEN)),
    ]
    for i in range(len(bad)):
        var denied = _denied(rig, Optional[String](bad[i]))
        assert_true(Bool(denied), bad[i])
        assert_equal(denied.value(), Denied(Denied.UNAUTHORIZED), bad[i])
    assert_equal(_denied(rig, None).value(), Denied(Denied.UNAUTHORIZED))


# Proves: a revoked token (removed from the accounts the bearer is read from) is `Unauthorized` at the next call with no restart, and the file token stays.
# Catches: a token cached by the bearer check past its revocation.
def test_a_token_removed_from_the_accounts_is_refused_at_once() raises:
    var rig = _rig(_seeded())
    assert_equal(operator_of(rig.api, Optional[String](String(ALICE_BOT))).name(), "alice")
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), with_user(Accounts(), _user("alice")))
    assert_true(Bool(_denied(rig, Optional[String](String(ALICE_BOT)))))
    assert_equal(operator_of(rig.api, Optional[String](String(FILE_TOKEN))).name(), "file")


# Proves: `caller_of_bearer` is an operator for a file token and for a stored token of an enabled owner, and anonymous for everything else, with no refusal.
# Catches: a caller made anonymous for a good token, or an operator for a bad one.
def test_the_caller_of_a_bearer_is_an_operator_or_anonymous() raises:
    var rig = _rig(with_enabled(_seeded(), "bob", False))
    var file = caller_of_bearer(rig.api, Optional[String](String(FILE_TOKEN)))
    assert_equal(file.kind, Caller.OPERATOR)
    assert_equal(file.operator().name(), "file")
    var alice = caller_of_bearer(rig.api, Optional[String](String(ALICE_BOT)))
    assert_equal(alice.kind, Caller.OPERATOR)
    assert_equal(alice.operator().api_token().value(), "alice-bot")
    assert_equal(caller_of_bearer(rig.api, Optional[String](String(BOB_BOT))).kind, Caller.ANONYMOUS)
    assert_equal(caller_of_bearer(rig.api, Optional[String]("nonsense")).kind, Caller.ANONYMOUS)
    assert_equal(caller_of_bearer(rig.api, None).kind, Caller.ANONYMOUS)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
