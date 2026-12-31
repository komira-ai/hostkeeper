# =============================================================================
# test_operator_api_tokens.mojo -- the `ApiTokens` service: what a token is made of, what is kept of it, whose bearer it is, and the names it cannot take.
# =============================================================================
#
# Owned by group G4 (accounts). Ports the ApiTokens tests of crates/hostkeeper-coordinator/src/operator_accounts_tests.rs
# (`no_call_is_served_to_a_caller_who_is_not_an_operator` (the three token calls), `an_unknown_name_is_refused_and_nothing_is_written` (the revoke half),
# `a_store_or_an_audit_that_cannot_write_refuses_the_change` (the token half), `no_random_bytes_make_no_password_and_no_token` (the token half)),
# every test of operator_accounts_tokens_tests.rs (`a_created_token_is_shown_once_and_only_its_digest_is_kept`,
# `a_stored_token_acts_as_its_owner_until_it_is_revoked`, `a_token_cannot_sign_in`, `a_token_cannot_be_made_under_a_name_that_is_not_free`,
# `a_token_that_is_one_of_the_tokens_files_is_not_made`) and of operator_accounts_owner_tests.rs
# (`a_token_is_owned_by_the_user_named_or_else_by_the_caller`, `a_token_ends_at_once_when_its_owner_is_disabled_or_deleted`; the third of that file,
# `a_call_made_with_a_token_is_audited_by_its_owner_with_the_token_named`, is in test_operator_users.mojo).
#
# Differences from the Rust: a login over HTTP is `_signs_in` below (the user is enabled and the stored hash verifies the password: a token is no
# password); the Rust makes a token the tokens file holds by giving the coordinator a random source that is constant 7, which `ApiRandom` has not: the
# counting source's first 32 bytes are what a fresh counting source draws first, so the test puts the digest of exactly that secret in the tokens file.
# No time is read from a clock but the rig's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256_string
from encoding import base64_url_decode, base64_url_encode_nopad
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_fleet.caller import Caller, Denied, Operator, TokenName
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_proto.accounts import (
    ApiTokenInfo,
    ApiTokenSource,
    CreateApiTokenRequest,
    CreateApiTokenResponse,
    CreateUserRequest,
    DeleteUserRequest,
    DisableUserRequest,
    EnableUserRequest,
    ListApiTokensRequest,
    ListApiTokensResponse,
    RevokeApiTokenRequest,
)

from hostkeeper_coordinator_api.account_builders import with_user
from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.bearer import operator_of
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ALREADY_EXISTS,
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_api_tokens import api_tokens_call
from hostkeeper_coordinator_api.operator_users import users_call
from hostkeeper_coordinator_api.passwords import StoredHash, Verdict
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens, Token

comptime PASSWORD: StaticString = "correct horse battery"
comptime OPERATOR_TOKEN: StaticString = "operator-token-0123456789abcdef0123456789"
comptime PREFIX: StaticString = "hkt_"
comptime START: UInt64 = UNIX + 1000


def _digest(text: String) -> String:
    return hex_lower_array_32(sha256_string(text))


def _op(name: String) raises -> Caller:
    return Caller.of_operator(Operator.named(TokenName.parse(name)))


def _stored_user(rig: ApiRig, name: String) raises -> User:
    var u = User()
    u.name = name.copy()
    u.hash = rig.api.passwords.hash(String(PASSWORD)).as_str()
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1
    return u^


def _world_with(var setup: RigSetup, file_tokens: List[Token]) raises -> ApiRig:
    """A rig holding alice, bob and dora (disabled), and a tokens file holding `file_tokens`."""
    var rig = ApiRig(setup^)
    var dora = _stored_user(rig, "dora")
    dora.enabled = False
    var held = Accounts()
    held = with_user(held, _stored_user(rig, "alice"))
    held = with_user(held, _stored_user(rig, "bob"))
    held = with_user(held, dora^)
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), held^)
    rig.api.tokens = OperatorTokens(file_tokens.copy(), None)
    return rig^


def _world() raises -> ApiRig:
    var file = List[Token]()
    file.append(Token("operator", _digest(String(OPERATOR_TOKEN))))
    return _world_with(RigSetup(), file^)


def _signs_in(mut rig: ApiRig, name: String, password: String) -> Bool:
    var user = rig.api.accounts.user(name)
    if not user:
        return False
    var u = user.value().copy()
    if not u.enabled:
        return False
    return rig.api.passwords.verify(password, StoredHash(u.hash)).kind == Verdict.RIGHT


def _status(code: UInt8, token: String) -> GrpcStatus:
    return GrpcStatus(code, token)


def _tokens(mut rig: ApiRig, method: String, caller: Caller, message: List[UInt8]) -> GrpcAnswer:
    return api_tokens_call(rig.api, method, caller, Span(message))


def _create(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _tokens(rig, "Create", caller, encode_proto(CreateApiTokenRequest(name, None)))


def _create_for(mut rig: ApiRig, caller: Caller, name: String, owner: String) raises -> GrpcAnswer:
    return _tokens(rig, "Create", caller, encode_proto(CreateApiTokenRequest(name, Optional[String](owner))))


def _revoke(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _tokens(rig, "Revoke", caller, encode_proto(RevokeApiTokenRequest(name)))


def _list(mut rig: ApiRig, caller: Caller) raises -> GrpcAnswer:
    return _tokens(rig, "List", caller, encode_proto(ListApiTokensRequest()))


def _secret(answer: GrpcAnswer) raises -> String:
    return decode_proto[CreateApiTokenResponse](answer.body.copy()).secret


@fieldwise_init
struct _Said(Copyable, Movable):
    var by: String
    var action: String
    var subject: Optional[String]
    var api_token: Optional[String]
    var reason: Optional[String]


def _audit(rig: ApiRig) raises -> List[_Said]:
    var out = List[_Said]()
    var entries = rig.api.coordinator.core.ops.audit_after(0)
    for i in range(len(entries)):
        out.append(_Said(entries[i].by.copy(), entries[i].action.copy(), entries[i].subject.copy(), entries[i].api_token.copy(), entries[i].reason.copy()))
    return out^


def _is(entry: _Said, by: String, action: String, subject: String) -> Bool:
    return entry.by == by and entry.action == action and Bool(entry.subject) and entry.subject.value() == subject


def _operator_is(mut rig: ApiRig, bearer: String, name: String, token: Optional[String]) raises -> Bool:
    """Whether `bearer` is the operator `name` with `token` as its API token."""
    var op = operator_of(rig.api, Optional[String](bearer))
    return op.name() == name and op.api_token() == token


def _unauthorized(mut rig: ApiRig, bearer: Optional[String]) -> Bool:
    try:
        _ = operator_of(rig.api, bearer)
    except e:
        return e == Denied(Denied.UNAUTHORIZED)
    return False


# Proves: a token is made as `hkt_` and 43 base64url characters (32 bytes), shown once; the store keeps its SHA-256, its owner (the caller, as none is named),
# the creator and the time, never the token; the answer and the list show name, source, creator, time and owner and nothing that could be used (the
# tokens file's names first); the audit holds exactly the creation, with the owner as its reason.
# Catches: a token kept in the clear, a token of another length, an owner left empty, a list that shows a digest.
def test_a_created_token_is_shown_once_and_only_its_digest_is_kept() raises:
    var rig = _world()
    rig.at(1007)
    var answer = _create(rig, _op("alice"), "robot")
    assert_equal(answer.status, GrpcStatus.ok())
    var made = decode_proto[CreateApiTokenResponse](answer.body.copy())
    assert_equal(made.secret.byte_length(), String(PREFIX).byte_length() + 43)
    assert_true(made.secret.startswith(PREFIX))
    var body = String(made.secret[byte = String(PREFIX).byte_length() :])
    assert_equal(len(base64_url_decode(body)), 32)
    var stored = rig.api.accounts.snapshot().token("robot").value().copy()
    assert_equal(stored.sha256, _digest(made.secret))
    assert_equal(stored.owner, "alice")
    assert_equal(stored.created_by, "alice")
    assert_equal(stored.created_at, START + 7)
    var info = made.token.value().copy()
    assert_equal(info.name, "robot")
    assert_true(info.source == ApiTokenSource(ApiTokenSource.API_TOKEN_SOURCE_STORE))
    assert_equal(info.created_by, "alice")
    assert_equal(info.created_unix, START + 7)
    assert_equal(info.owner, "alice")
    var listed = decode_proto[ListApiTokensResponse](_list(rig, _op("alice")).body.copy()).tokens.copy()
    assert_equal(len(listed), 2)
    assert_equal(listed[0].name, "operator")
    assert_true(listed[0].source == ApiTokenSource(ApiTokenSource.API_TOKEN_SOURCE_TOKENS_FILE))
    assert_equal(listed[0].created_by, "")
    assert_equal(listed[0].created_unix, UInt64(0))
    assert_equal(listed[0].owner, "")
    assert_equal(listed[1].name, "robot")
    assert_equal(listed[1].owner, "alice")
    assert_equal(listed[1].created_unix, START + 7)
    var said = _audit(rig)
    assert_equal(len(said), 1)
    assert_true(_is(said[0], "alice", "api_token_create", "robot"))
    assert_equal(said[0].reason.value(), "owner alice")


# Proves: a stored token is an operator's bearer acting as its owner with the token named, from the call that made it to the call that revokes it, and not
# after; a token of the tokens file acts as its own name with no API token, and revoking leaves it; a password, a CI-looking token and no bearer are refused.
# Catches: a token that works after its revocation, or that acts as its own name.
def test_a_stored_token_acts_as_its_owner_until_it_is_revoked() raises:
    var rig = _world()
    var secret = _secret(_create(rig, _op("alice"), "robot"))
    assert_true(_operator_is(rig, secret, "alice", Optional[String]("robot")))
    assert_true(_operator_is(rig, String(OPERATOR_TOKEN), "operator", None))
    assert_true(_unauthorized(rig, Optional[String](String(PASSWORD))))
    assert_true(_unauthorized(rig, Optional[String]("eyJhbGciOiJSUzI1NiJ9.e30.c2lnbmF0dXJl")))
    assert_true(_unauthorized(rig, None))
    assert_equal(_revoke(rig, _op("alice"), "robot").status, GrpcStatus.ok())
    assert_true(_unauthorized(rig, Optional[String](secret)))
    assert_true(_operator_is(rig, String(OPERATOR_TOKEN), "operator", None))
    var said = _audit(rig)
    assert_equal(len(said), 2)
    assert_true(_is(said[0], "alice", "api_token_create", "robot"))
    assert_true(_is(said[1], "alice", "api_token_revoke", "robot"))


# Proves: a token cannot sign in: the secret of a stored token used as the password of the user of its name, or of any, is a wrong password.
# Catches: an API token that is also a password.
def test_a_token_cannot_sign_in() raises:
    var rig = _world()
    var secret = _secret(_create(rig, _op("alice"), "robot"))
    assert_false(_signs_in(rig, "robot", secret))
    assert_false(_signs_in(rig, "alice", secret))


# Proves: a token name that is not a name or is one the audit uses is `invalid_request`, one a user, the tokens file or a stored token has is
# `name_taken`, and nothing is written beyond the first token.
# Catches: a token made under a name another actor answers to.
def test_a_token_cannot_be_made_under_a_name_that_is_not_free() raises:
    var rig = _world()
    assert_equal(_create(rig, _op("alice"), "robot").status, GrpcStatus.ok())
    var before = rig.api.accounts.snapshot()
    var invalid = _status(GRPC_INVALID_ARGUMENT, "invalid_request")
    var taken = _status(GRPC_ALREADY_EXISTS, "name_taken")
    var names: List[String] = ["", "Bad Name", "coordinator", "alice", "operator", "robot"]
    for i in range(len(names)):
        var want = invalid.copy() if i < 3 else taken.copy()
        assert_equal(_create(rig, _op("alice"), names[i]).status, want, names[i])
    assert_true(rig.api.accounts.snapshot() == before)
    var said = _audit(rig)
    assert_equal(len(said), 1)
    assert_true(_is(said[0], "alice", "api_token_create", "robot"))


# Proves: a token whose digest is one the tokens file holds is refused as `store_failed` and not made (the coordinator's random bytes are not random),
# nothing is audited, so one secret never answers to two names.
# Catches: one secret that answers to a file token and a stored token.
def test_a_token_that_is_one_of_the_tokens_files_is_not_made() raises:
    var fresh = ApiRandom.counting()
    var bytes = List[UInt8](length=32, fill=0)
    assert_true(fresh.fill(bytes))
    var secret = String(PREFIX) + base64_url_encode_nopad(Span(bytes))
    var file = List[Token]()
    file.append(Token("operator", _digest(String(OPERATOR_TOKEN))))
    file.append(Token("same", _digest(secret)))
    var rig = _world_with(RigSetup(), file^)
    assert_equal(_create(rig, _op("alice"), "robot").status, _status(GRPC_INTERNAL, "store_failed"))
    assert_false(Bool(rig.api.accounts.snapshot().token("robot")))
    assert_equal(len(_audit(rig)), 0)


# Proves: a caller who is no operator is refused every token call before the request is looked at (`unauthorized` for none, `forbidden` for CI), and
# nothing is changed or audited.
# Catches: a token made for a caller nobody identified.
def test_no_call_is_served_to_a_caller_who_is_not_an_operator() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    var callers: List[Caller] = [Caller.anonymous(), Caller.ci()]
    var wants: List[GrpcStatus] = [_status(GRPC_UNAUTHENTICATED, "unauthorized"), _status(GRPC_PERMISSION_DENIED, "forbidden")]
    for i in range(2):
        assert_equal(_list(rig, callers[i]).status, wants[i])
        assert_equal(_create(rig, callers[i], "robot").status, wants[i])
        assert_equal(_revoke(rig, callers[i], "robot").status, wants[i])
        var garbage = List[UInt8](length=3, fill=0xFF)
        assert_equal(_tokens(rig, "Create", callers[i], garbage).status, wants[i], "before the message is read")
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: a name that is no stored token's, a token of the tokens file included, is `unknown_token` on revoke; the file's token still works; nothing is
# written or audited.
# Catches: a revoke that claims to remove a token only the file holds.
def test_an_unknown_name_is_refused_and_nothing_is_written() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    var unknown = _status(GRPC_NOT_FOUND, "unknown_token")
    var each_name: List[String] = ["ghost", "Not A Name", "", "operator"]
    for name in each_name:
        assert_equal(_revoke(rig, _op("ops"), name).status, unknown, name)
    assert_true(_operator_is(rig, String(OPERATOR_TOKEN), "operator", None), "a file token is removed by editing the file")
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: a store that cannot write the accounts refuses a token `store_failed` and an audit that cannot be written refuses it `audit_unavailable`, each
# leaving the accounts as they were.
# Catches: a token shown to its maker that was never stored.
def test_a_store_or_an_audit_that_cannot_write_refuses_the_change() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    rig.fake.refuse_accounts(store_failure())
    assert_equal(_create_for(rig, _op("ops"), "robot", "alice").status, _status(GRPC_INTERNAL, "store_failed"))
    assert_true(rig.api.accounts.snapshot() == before)
    rig.fake.heal()
    rig.fake.refuse_lines(audit_failure())
    assert_equal(_create_for(rig, _op("ops"), "robot", "alice").status, _status(GRPC_UNAVAILABLE, "audit_unavailable"))
    assert_true(rig.api.accounts.snapshot() == before)
    rig.fake.heal()
    assert_equal(_create_for(rig, _op("ops"), "robot", "alice").status, GrpcStatus.ok())


# Proves: random bytes that cannot be had make no token (`store_failed`), nothing is changed and nothing is audited.
# Catches: a token made of nothing.
def test_no_random_bytes_make_no_password_and_no_token() raises:
    var setup = RigSetup()
    setup.random = ApiRandom.failing()
    var file = List[Token]()
    var rig = _world_with(setup^, file^)
    var before = rig.api.accounts.snapshot()
    assert_equal(_create_for(rig, _op("ops"), "robot", "alice").status, _status(GRPC_INTERNAL, "store_failed"))
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: a token is owned by the user the request names whoever calls (a tokens file token, or a user for another, a disabled one too) or by the caller
# when none is named; a file-token caller naming no owner and an owner who is no user (nor an operator or token name) are `unknown_owner` with nothing
# written or audited; the creation is audited by the caller with the owner as its reason.
# Catches: a token owned by a tokens file name, an owner taken from the request without a check, a creation for another person the audit does not tell apart.
def test_a_token_is_owned_by_the_user_named_or_else_by_the_caller() raises:
    var rig = _world()
    rig.at(1003)
    var file = _op("operator")
    var unknown = _status(GRPC_FAILED_PRECONDITION, "unknown_owner")
    assert_equal(_create(rig, file, "robot").status, unknown)
    assert_equal(_create_for(rig, file, "robot", "nobody").status, unknown)
    assert_equal(_create_for(rig, file, "robot", "operator").status, unknown)
    assert_equal(_create_for(rig, _op("alice"), "robot", "nobody").status, unknown)
    assert_equal(len(_audit(rig)), 0)
    assert_equal(len(rig.api.accounts.snapshot().tokens()), 0)

    var for_bob = decode_proto[CreateApiTokenResponse](_create_for(rig, file, "for-bob", "bob").body.copy()).token.value().copy()
    var for_dora = decode_proto[CreateApiTokenResponse](_create_for(rig, _op("alice"), "for-dora", "dora").body.copy()).token.value().copy()
    var mine = decode_proto[CreateApiTokenResponse](_create(rig, _op("alice"), "mine").body.copy()).token.value().copy()
    assert_equal(for_bob.owner, "bob")
    assert_equal(for_bob.created_by, "operator")
    assert_equal(for_dora.owner, "dora")
    assert_equal(for_dora.created_by, "alice")
    assert_equal(mine.owner, "alice")
    assert_equal(mine.created_by, "alice")
    assert_equal(rig.api.accounts.snapshot().token("for-bob").value().owner, "bob")
    var said = _audit(rig)
    assert_equal(len(said), 3)
    assert_true(_is(said[0], "operator", "api_token_create", "for-bob"))
    assert_equal(said[0].reason.value(), "owner bob")
    assert_true(_is(said[1], "alice", "api_token_create", "for-dora"))
    assert_equal(said[1].reason.value(), "owner dora")
    assert_true(_is(said[2], "alice", "api_token_create", "mine"))
    assert_equal(said[2].reason.value(), "owner alice")
    for i in range(3):
        assert_false(Bool(said[i].api_token))


# Proves: a token whose owner is disabled is refused as no bearer from that moment and works again once the owner is enabled; deleting the owner removes
# their tokens (and no other user's), audits `user_delete` then an `api_token_revoke` of each with the reason `owner deleted`, and a user made again under
# the name does not bring the token back.
# Catches: a disabled or deleted person's script that keeps working, a token left for the next user of the name, a token removed with no audit line.
def test_a_token_ends_at_once_when_its_owner_is_disabled_or_deleted() raises:
    var rig = _world()
    var bobs = _secret(_create_for(rig, _op("alice"), "bob-bot", "bob"))
    var alices = _secret(_create(rig, _op("alice"), "alice-bot"))
    assert_true(_operator_is(rig, bobs, "bob", Optional[String]("bob-bot")))
    assert_equal(users_call(rig.api, "Disable", _op("alice"), Span(encode_proto(DisableUserRequest("bob")))).status, GrpcStatus.ok())
    assert_true(_unauthorized(rig, Optional[String](bobs)))
    assert_equal(users_call(rig.api, "Enable", _op("alice"), Span(encode_proto(EnableUserRequest("bob")))).status, GrpcStatus.ok())
    assert_true(_operator_is(rig, bobs, "bob", Optional[String]("bob-bot")))
    assert_equal(users_call(rig.api, "Delete", _op("alice"), Span(encode_proto(DeleteUserRequest("bob")))).status, GrpcStatus.ok())
    assert_true(_unauthorized(rig, Optional[String](bobs)))
    assert_false(Bool(rig.api.accounts.snapshot().token("bob-bot")))
    assert_true(_operator_is(rig, alices, "alice", Optional[String]("alice-bot")))
    assert_equal(users_call(rig.api, "Create", _op("alice"), Span(encode_proto(CreateUserRequest("bob")))).status, GrpcStatus.ok())
    assert_true(_unauthorized(rig, Optional[String](bobs)))
    var said = _audit(rig)
    assert_equal(len(said), 7)
    assert_true(_is(said[4], "alice", "user_delete", "bob"))
    assert_false(Bool(said[4].reason))
    assert_true(_is(said[5], "alice", "api_token_revoke", "bob-bot"))
    assert_equal(said[5].reason.value(), "owner deleted")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
