# =============================================================================
# test_operator_users.mojo -- the `Users` service: what a call makes and refuses, what it audits, what it ends.
# =============================================================================
#
# Ports the Users tests of crates/hostkeeper-coordinator/src/operator_accounts_tests.rs
# (`a_temporary_password_is_drawn_without_favouring_a_character`, `a_created_user_has_a_temporary_password_good_for_an_hour`,
# `a_user_cannot_be_made_under_a_name_that_is_not_free`, `no_call_is_served_to_a_caller_who_is_not_an_operator` (the six Users calls),
# `the_list_of_users_says_what_the_page_shows_and_no_hash`, `disabling_a_user_ends_their_sessions_and_enabling_lets_them_back`,
# `the_last_enabled_user_can_be_neither_disabled_nor_deleted`, `an_unknown_name_is_refused_and_nothing_is_written` (the user calls),
# `a_reset_gives_a_temporary_password_and_ends_the_sessions`, `a_reset_of_the_callers_own_password_is_refused`,
# `a_deleted_user_is_gone_and_the_audit_that_names_them_stays`, `a_reset_deletes_the_file_that_made_the_old_password`,
# `a_reset_leaves_a_file_it_did_not_come_from_and_one_that_does_not_read`, `a_store_or_an_audit_that_cannot_write_refuses_the_change`,
# `no_random_bytes_make_no_password_and_no_token`, `a_reset_is_made_without_a_file_to_look_at`) and of operator_accounts_owner_tests.rs
# (`a_call_made_with_a_token_is_audited_by_its_owner_with_the_token_named`). The adapters.rs tests of the Users methods are the status of each
# refusal below, which the answer carries as `(code, message)`.
#
# The Rust checks a sign-in over HTTP (`login_status`, `sign_in`, `session_status`); the login routes have tests of their own, so each such check is the
# call the Rust login makes: `Sessions.find` for a session, and `_signs_in` below (the user is enabled, the stored hash verifies, and an initial
# password is not past its second). Sessions and the limiter read the unix clock, which the rig's `at` moves.
#
# Differences from the Rust, each a test: `a_coordinator_without_a_sign_in_makes_no_password_or_token` is not portable (every `Api` has its passwords
# and its random source); the call that must not make a password when the random source is dead is `no_random_bytes_make_no_password_and_no_token`,
# which also checks that disable and delete are still served.
# =============================================================================

from std.os import mkdir, remove, rmdir
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256_string
from libc.at_calls import at_cwd, fchmodat
from proto_codec import decode_proto, encode_proto
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_proto.accounts import (
    CreateApiTokenRequest,
    CreateApiTokenResponse,
    CreateUserRequest,
    CreateUserResponse,
    DeleteUserRequest,
    DisableUserRequest,
    DisableUserResponse,
    EnableUserRequest,
    EnableUserResponse,
    ListUsersRequest,
    ListUsersResponse,
    ResetPasswordRequest,
    ResetPasswordResponse,
)

from hostkeeper_coordinator_api.account_builders import with_user
from hostkeeper_coordinator_api.account_store import AccountStore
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
from hostkeeper_coordinator_api.bearer import operator_of
from hostkeeper_coordinator_api.initial_admin import InitialAdmin, Outcome, adopt_initial_admin
from hostkeeper_coordinator_api.operator_api_tokens import api_tokens_call
from hostkeeper_coordinator_api.operator_users import ALPHABET, PASSWORD_CHARS, random_password, users_call
from hostkeeper_coordinator_api.passwords import StoredHash, Verdict
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens, Token

comptime PASSWORD: StaticString = "correct horse battery"
comptime OPERATOR_TOKEN: StaticString = "operator-token-0123456789abcdef0123456789"
comptime HOUR: UInt64 = 3600
comptime START: UInt64 = UNIX + 1000


def _digest(text: String) -> String:
    return hex_lower_array_32(sha256_string(text))


def _op(name: String) raises -> Caller:
    return Caller.of_operator(Operator.named(TokenName.parse(name)))


def _stored_user(rig: ApiRig, name: String) raises -> User:
    """An enabled user whose password is `PASSWORD` under the rig's cheap hashes."""
    var u = User()
    u.name = name.copy()
    u.hash = rig.api.passwords.hash(String(PASSWORD)).as_str()
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1
    return u^


def _world(var setup: RigSetup = RigSetup()) raises -> ApiRig:
    """A rig holding alice and bob (ordinary), dora (disabled), newbie (must change an initial password good for an hour from START) and late
    (an initial password whose hour has passed), and a tokens file with the token `operator`."""
    var rig = ApiRig(setup^)
    var dora = _stored_user(rig, "dora")
    dora.enabled = False
    var newbie = _stored_user(rig, "newbie")
    newbie.must_change = True
    newbie.initial_expires_at = Optional[UInt64](START + HOUR)
    newbie.initial_id = Optional[String]("file-1")
    var late = _stored_user(rig, "late")
    late.must_change = True
    late.initial_expires_at = Optional[UInt64](START - 1)
    var held = Accounts()
    held = with_user(held, _stored_user(rig, "alice"))
    held = with_user(held, _stored_user(rig, "bob"))
    held = with_user(held, dora^)
    held = with_user(held, newbie^)
    held = with_user(held, late^)
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), held^)
    var file = List[Token]()
    file.append(Token("operator", _digest(String(OPERATOR_TOKEN))))
    rig.api.tokens = OperatorTokens(file^, None)
    return rig^


def _at(mut rig: ApiRig, secs_after_start: Int):
    rig.at(1000 + secs_after_start)


def _signs_in(mut rig: ApiRig, name: String, password: String) -> Bool:
    """What the login decides of a name and a password at the rig's wall clock: the user is enabled, the stored hash verifies, and an initial password
    is not past its second."""
    var user = rig.api.accounts.user(name)
    if not user:
        return False
    var u = user.value().copy()
    if not u.enabled:
        return False
    if u.initial_expires_at and rig.api.unix_now() >= u.initial_expires_at.value():
        return False
    return rig.api.passwords.verify(password, StoredHash(u.hash)).kind == Verdict.RIGHT


def _status(code: UInt8, token: String) -> GrpcStatus:
    return GrpcStatus(code, token)


def _users(mut rig: ApiRig, method: String, caller: Caller, message: List[UInt8]) -> GrpcAnswer:
    return users_call(rig.api, method, caller, Span(message))


def _create(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _users(rig, "Create", caller, encode_proto(CreateUserRequest(name)))


def _disable(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _users(rig, "Disable", caller, encode_proto(DisableUserRequest(name)))


def _enable(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _users(rig, "Enable", caller, encode_proto(EnableUserRequest(name)))


def _reset(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _users(rig, "ResetPassword", caller, encode_proto(ResetPasswordRequest(name)))


def _delete(mut rig: ApiRig, caller: Caller, name: String) raises -> GrpcAnswer:
    return _users(rig, "Delete", caller, encode_proto(DeleteUserRequest(name)))


def _list(mut rig: ApiRig, caller: Caller) raises -> GrpcAnswer:
    return _users(rig, "List", caller, encode_proto(ListUsersRequest()))


@fieldwise_init
struct _Said(Copyable, Movable):
    """An audit entry's `(by, action, subject, api_token, reason)`."""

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


# --- the random source the temporary password is drawn from, scripted ---------------------------------------------------------------------


struct _Ascending(RandomSource):
    """Every buffer holds 0, 1, 2, ... (what the Rust test's `ascending` fills)."""

    def __init__(out self):
        pass

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        for i in range(len(dst)):
            dst[i] = UInt8(i % 256)
        return True


struct _HighThenZero(RandomSource):
    """The first buffer is all 255 (every byte dropped), the later ones all 0."""

    var drawn: Bool

    def __init__(out self):
        self.drawn = False

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        var value = UInt8(0) if self.drawn else UInt8(255)
        self.drawn = True
        for i in range(len(dst)):
            dst[i] = value
        return True


struct _Dead(RandomSource):
    """Gives no bytes."""

    def __init__(out self):
        pass

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        return False


struct _SomeThenNone(RandomSource):
    """The first buffer is 255 with its first ten bytes 0; the next draw fails."""

    var drawn: Bool

    def __init__(out self):
        self.drawn = False

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        if self.drawn:
            return False
        self.drawn = True
        for i in range(len(dst)):
            dst[i] = UInt8(255) if i >= 10 else UInt8(0)
        return True


# Proves: the temporary password is 24 characters of an alphabet of 57 without look-alikes, each equally likely: an ascending source gives the alphabet's
# first 24, a byte at or above 228 is dropped and another drawn (a source of such bytes only is asked again), and a source that gives no bytes gives no
# password, at the first draw or after some.
# Catches: a modulo bias that favours a character, an alphabet with `0 1 I O l`, a loop that never ends on a source of high bytes, a password of fewer
# than 24 characters.
def test_a_temporary_password_is_drawn_without_favouring_a_character() raises:
    assert_equal(String(ALPHABET).byte_length(), 57)
    var look_alikes = String("01IOl")
    for i in range(look_alikes.byte_length()):
        assert_equal(String(ALPHABET).find(String(look_alikes[byte=i : i + 1])).or_else(-1), -1)
    assert_equal(PASSWORD_CHARS, 24)
    var ascending = _Ascending()
    assert_equal(random_password(ascending).value(), "ABCDEFGHJKLMNPQRSTUVWXYZ")
    var high = _HighThenZero()
    assert_equal(random_password(high).value(), String("A") * PASSWORD_CHARS)
    var dead = _Dead()
    assert_false(Bool(random_password(dead)))
    var some = _SomeThenNone()
    assert_false(Bool(random_password(some)))


# Proves: a created user is told its temporary password once, in the answer; the store holds the hash alone; the user signs in up to the second before its
# hour is out and not after; the audit holds exactly the creation.
# Catches: a password stored in the clear or kept in the audit, an hour that is a second too long or short, a user made with no must-change mark.
def test_a_created_user_has_a_temporary_password_good_for_an_hour() raises:
    var rig = _world()
    _at(rig, 10)
    var answer = _create(rig, _op("ops"), "carol")
    assert_equal(answer.status, GrpcStatus.ok())
    var made = decode_proto[CreateUserResponse](answer.body.copy())
    assert_equal(made.password.byte_length(), PASSWORD_CHARS)
    for i in range(made.password.byte_length()):
        assert_true(String(ALPHABET).find(String(made.password[byte=i : i + 1])).or_else(-1) >= 0)
    var info = made.user.value().copy()
    assert_equal(info.name, "carol")
    assert_true(info.enabled)
    assert_true(info.must_change)
    assert_equal(info.created_by, "ops")
    assert_equal(info.created_unix, START + 10)
    assert_false(Bool(info.last_login_unix))
    assert_equal(info.password_valid_until_unix.value(), START + 10 + HOUR)
    var stored = rig.api.accounts.user("carol").value().copy()
    assert_true(stored.hash.startswith("$argon2id$"))
    assert_equal(stored.hash.find(made.password).or_else(-1), -1)
    var said = _audit(rig)
    assert_equal(len(said), 1)
    assert_true(_is(said[0], "ops", "user_create", "carol"))
    assert_true(rig.fake.accounts().user("carol").value() == stored)
    _at(rig, 10 + Int(HOUR))
    assert_false(_signs_in(rig, "carol", made.password), "the second the hour is out")
    _at(rig, 10 + Int(HOUR) - 1)
    assert_true(_signs_in(rig, "carol", made.password))
    assert_true(rig.api.accounts.user("carol").value().must_change)


# Proves: a name that is not a name, is one the audit uses for something else, or is already a user's, a stored token's or the tokens file's is refused
# (`invalid_request` or `name_taken`) and nothing is written: not the accounts and not the audit beyond the token that made one name taken.
# Catches: a user made under a name another actor answers to.
def test_a_user_cannot_be_made_under_a_name_that_is_not_free() raises:
    var rig = _world()
    var made = api_tokens_call(rig.api, "Create", _op("ops"), Span(encode_proto(CreateApiTokenRequest("robot", Optional[String]("alice")))))
    assert_equal(made.status, GrpcStatus.ok())
    var before = rig.api.accounts.snapshot()
    var invalid = _status(GRPC_INVALID_ARGUMENT, "invalid_request")
    var taken = _status(GRPC_ALREADY_EXISTS, "name_taken")
    var names: List[String] = ["", "Bad Name", String("a") * 33, "coordinator", "ci", "alice", "robot", "operator"]
    for i in range(len(names)):
        var want = invalid.copy() if i < 5 else taken.copy()
        assert_equal(_create(rig, _op("ops"), names[i]).status, want, names[i])
    assert_true(rig.api.accounts.snapshot() == before)
    var said = _audit(rig)
    assert_equal(len(said), 1)
    assert_true(_is(said[0], "ops", "api_token_create", "robot"))


# Proves: a caller who is no operator is refused every Users call before the request is looked at: no credential is `unauthorized`, a CI token
# `forbidden`, and nothing is changed or audited.
# Catches: a call served before the caller is checked, or a message decoded for a caller who may not make it.
def test_no_call_is_served_to_a_caller_who_is_not_an_operator() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    var callers: List[Caller] = [Caller.anonymous(), Caller.ci()]
    var wants: List[GrpcStatus] = [_status(GRPC_UNAUTHENTICATED, "unauthorized"), _status(GRPC_PERMISSION_DENIED, "forbidden")]
    for i in range(2):
        assert_equal(_list(rig, callers[i]).status, wants[i])
        assert_equal(_create(rig, callers[i], "carol").status, wants[i])
        assert_equal(_disable(rig, callers[i], "alice").status, wants[i])
        assert_equal(_enable(rig, callers[i], "alice").status, wants[i])
        assert_equal(_reset(rig, callers[i], "alice").status, wants[i])
        assert_equal(_delete(rig, callers[i], "alice").status, wants[i])
        var garbage = List[UInt8](length=3, fill=0xFF)
        assert_equal(_users(rig, "Create", callers[i], garbage).status, wants[i], "before the message is read")
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: `List` tells each user's name, whether it is enabled and must change its password, who made it and when, when it last signed in, and until when
# a temporary password works, in name order.
# Catches: a list in another order, a hash or a field the page does not show, a temporary password's end shown for a user who has chosen one.
def test_the_list_of_users_says_what_the_page_shows_and_no_hash() raises:
    var rig = _world()
    _at(rig, 5)
    var held = rig.api.accounts.snapshot()
    var alice = held.user("alice").value().copy()
    alice.last_login_at = Optional[UInt64](START + 5)
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), _replace(held, alice^))
    var answer = _list(rig, _op("ops"))
    assert_equal(answer.status, GrpcStatus.ok())
    var listed = decode_proto[ListUsersResponse](answer.body.copy()).users.copy()
    var names: List[String] = ["alice", "bob", "dora", "late", "newbie"]
    var enabled: List[Bool] = [True, True, False, True, True]
    var must: List[Bool] = [False, False, False, True, True]
    assert_equal(len(listed), 5)
    for i in range(5):
        assert_equal(listed[i].name, names[i])
        assert_equal(listed[i].enabled, enabled[i], names[i])
        assert_equal(listed[i].must_change, must[i], names[i])
        assert_equal(listed[i].created_by, "coordinator")
        assert_equal(listed[i].created_unix, UInt64(1))
        assert_equal(Bool(listed[i].last_login_unix), names[i] == "alice", names[i])
    assert_equal(listed[0].last_login_unix.value(), START + 5)
    assert_false(Bool(listed[0].password_valid_until_unix))
    assert_equal(listed[3].password_valid_until_unix.value(), START - 1)
    assert_equal(listed[4].password_valid_until_unix.value(), START + HOUR)


def _replace(held: Accounts, user: User) raises -> Accounts:
    """`held` with `user` in place of the user of its name (a test seeds a record the builders would not make)."""
    var users = OrderedMap[User]()
    var all = held.users()
    for i in range(len(all)):
        if all[i].name == user.name:
            _ = users.insert(user.name, user.copy())
        else:
            _ = users.insert(all[i].name, all[i].copy())
    var tokens = OrderedMap[ApiToken]()
    var more = held.tokens()
    for i in range(len(more)):
        _ = tokens.insert(more[i].name, more[i].copy())
    return Accounts.new(users^, tokens^)


# Proves: disabling a user ends their sessions at once and keeps them out until enabled again, with the password they had; another user's session is
# untouched; the audit holds each call under the caller's name about the user; disabling a disabled user, or enabling an enabled one, audits and answers
# the user but commits no change of the accounts (two commits, both audit lines).
# Catches: a disabled user whose session lives on, an enable that does not let the user back, a no-op that writes the accounts.
def test_disabling_a_user_ends_their_sessions_and_enabling_lets_them_back() raises:
    var rig = _world()
    var now = rig.api.unix_now()
    var alice = rig.api.sessions.open("alice", False, None, now, rig.api.random)
    var bob = rig.api.sessions.open("bob", False, None, now, rig.api.random)
    var off = decode_proto[DisableUserResponse](_disable(rig, _op("bob"), "alice").body.copy()).user.value().copy()
    assert_false(off.enabled)
    assert_false(Bool(rig.api.sessions.find(alice.id, now)))
    assert_true(Bool(rig.api.sessions.find(bob.id, now)))
    assert_false(_signs_in(rig, "alice", String(PASSWORD)))
    var on = decode_proto[EnableUserResponse](_enable(rig, _op("bob"), "alice").body.copy()).user.value().copy()
    assert_true(on.enabled)
    assert_true(_signs_in(rig, "alice", String(PASSWORD)))
    var commits = rig.fake.commits()
    var again = decode_proto[EnableUserResponse](_enable(rig, _op("bob"), "alice").body.copy())
    assert_true(again.user.value().enabled)
    var dora = decode_proto[DisableUserResponse](_disable(rig, _op("bob"), "dora").body.copy())
    assert_false(dora.user.value().enabled)
    assert_equal(rig.fake.commits(), commits + 2, "the two audit lines, and no change of the accounts")
    var said = _audit(rig)
    var wants: List[String] = ["user_disable alice", "user_enable alice", "user_enable alice", "user_disable dora"]
    var got = List[String]()
    for i in range(len(said)):
        if said[i].action.startswith("user_"):
            assert_equal(said[i].by, "bob")
            got.append(said[i].action + " " + said[i].subject.value())
    assert_equal(len(got), 4)
    for i in range(4):
        assert_equal(got[i], wants[i])


# Proves: the last enabled user can be neither disabled nor deleted (`last_enabled`), nothing is written or audited by the refusal, and a disabled user
# is deleted without that rule.
# Catches: a farm locked out of its own UI by its own admin.
def test_the_last_enabled_user_can_be_neither_disabled_nor_deleted() raises:
    var rig = _world()
    var each_name: List[String] = ["bob", "newbie", "late"]
    for name in each_name:
        assert_equal(_disable(rig, _op("alice"), name).status, GrpcStatus.ok())
    var written = len(_audit(rig))
    var last = _status(GRPC_FAILED_PRECONDITION, "last_enabled")
    assert_equal(_disable(rig, _op("ops"), "alice").status, last)
    assert_equal(_delete(rig, _op("ops"), "alice").status, last)
    assert_true(rig.api.accounts.user("alice").value().enabled)
    assert_equal(len(_audit(rig)), written, "a refused call is not audited")
    assert_equal(_delete(rig, _op("ops"), "dora").status, GrpcStatus.ok())


# Proves: a name that is no user's is `unknown_user` whatever it looks like for every call that takes a user, nothing is written or audited.
# Catches: a refusal that depends on the shape of the name, or a call that audits what it did not do.
def test_an_unknown_name_is_refused_and_nothing_is_written() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    var unknown = _status(GRPC_NOT_FOUND, "unknown_user")
    var each_name: List[String] = ["ghost", "Not A Name", ""]
    for name in each_name:
        assert_equal(_disable(rig, _op("ops"), name).status, unknown, name)
        assert_equal(_enable(rig, _op("ops"), name).status, unknown, name)
        assert_equal(_reset(rig, _op("ops"), name).status, unknown, name)
        assert_equal(_delete(rig, _op("ops"), name).status, unknown, name)
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: a reset gives the user a new temporary password, shown once, that works until the hour is out (up to the second before) and makes them choose
# another; the old password stops working; the user's sessions end; a user whose credential was voided can sign in with the new one; the audit holds the
# reset under the admin's name about the user.
# Catches: a reset that leaves a session alive, a password good for more than the hour, a voided credential that stays void.
def test_a_reset_gives_a_temporary_password_and_ends_the_sessions() raises:
    var rig = _world()
    var alice_session = rig.api.sessions.open("alice", False, None, rig.api.unix_now(), rig.api.random)
    var voided = rig.api.accounts.user("alice").value().copy()
    voided.initial_void = True
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), _replace(rig.api.accounts.snapshot(), voided^))
    _at(rig, 100)
    var answer = _reset(rig, _op("bob"), "alice")
    assert_equal(answer.status, GrpcStatus.ok())
    var made = decode_proto[ResetPasswordResponse](answer.body.copy())
    assert_equal(made.password.byte_length(), PASSWORD_CHARS)
    var info = made.user.value().copy()
    assert_true(info.must_change)
    assert_equal(info.password_valid_until_unix.value(), START + 100 + HOUR)
    assert_false(Bool(rig.api.sessions.find(alice_session.id, rig.api.unix_now())))
    assert_false(_signs_in(rig, "alice", String(PASSWORD)))
    _at(rig, 100 + Int(HOUR))
    assert_false(_signs_in(rig, "alice", made.password), "the second the hour is out")
    _at(rig, 100 + Int(HOUR) - 1)
    assert_true(_signs_in(rig, "alice", made.password))
    assert_true(rig.api.accounts.user("alice").value().must_change)
    assert_false(rig.api.accounts.user("alice").value().initial_void)
    var found = False
    for entry in _audit(rig):
        if entry.action == "password_reset":
            found = _is(entry, "bob", "password_reset", "alice")
    assert_true(found)


# Proves: a caller cannot reset their own password: `own_password`, nothing changes and nothing is audited.
# Catches: an admin who resets themselves into a password they never saw.
def test_a_reset_of_the_callers_own_password_is_refused() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    assert_equal(_reset(rig, _op("alice"), "alice").status, _status(GRPC_FAILED_PRECONDITION, "own_password"))
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)


# Proves: a deleted user is gone: their sessions end, they cannot sign in, and the audit holds the deletion under the caller about the user.
# Catches: a deleted user whose cookie still works.
def test_a_deleted_user_is_gone_and_the_audit_that_names_them_stays() raises:
    var rig = _world()
    var session = rig.api.sessions.open("alice", False, None, rig.api.unix_now(), rig.api.random)
    assert_equal(_delete(rig, _op("bob"), "alice").status, GrpcStatus.ok())
    assert_false(Bool(rig.api.accounts.user("alice")))
    assert_false(Bool(rig.api.sessions.find(session.id, rig.api.unix_now())))
    assert_false(_signs_in(rig, "alice", String(PASSWORD)))
    var said = _audit(rig)
    assert_equal(len(said), 1)
    assert_true(_is(said[0], "bob", "user_delete", "alice"))


# --- the initial-admin file a reset deletes -------------------------------------------------------------------------------------------------


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/" + name
    if exists(dir):
        if exists(dir + "/initial-admin.toml"):
            remove(dir + "/initial-admin.toml")
    else:
        mkdir(dir)
    return dir^


def _put_file(dir: String, id: String, user: String, valid_until: UInt64, mode: Int) raises:
    var path = dir + "/initial-admin.toml"
    if exists(path):
        remove(path)
    with open(path, "w") as file:
        file.write(String("id = \"", id, "\"\nuser = \"", user, "\"\npassword = \"", PASSWORD, "\"\nvalid_until = ", valid_until, "\n"))
    fchmodat(at_cwd(), path, mode)


struct _Filed(Movable):
    """A world whose coordinator looks at an initial-admin file in a scratch directory."""

    var rig: ApiRig
    var dir: String

    def __init__(out self, var rig: ApiRig, var dir: String):
        self.rig = rig^
        self.dir = dir^


def _with_file(name: String) raises -> _Filed:
    var rig = _world()
    var dir = _scratch(name)
    rig.api.initial_admin = Optional[InitialAdmin](InitialAdmin(dir + "/initial-admin.toml", HOUR))
    return _Filed(rig^, dir^)


def _clean(dir: String) raises:
    if exists(dir + "/initial-admin.toml"):
        remove(dir + "/initial-admin.toml")
    rmdir(dir)


# Proves: resetting the password of a user whose password came from the initial-admin file deletes that file, so its expiry cannot void the new password,
# and the file is not adopted again: the reset password signs in after the second the file's hour is out.
# Catches: a reset password that the file's expiry voids an hour later.
def test_a_reset_deletes_the_file_that_made_the_old_password() raises:
    var world = _with_file("users_reset_file")
    ref rig = world.rig
    var dir = world.dir.copy()
    _put_file(dir, "first", "admin", START + HOUR, 0o400)
    assert_equal(adopt_initial_admin(rig.api).kind, Outcome.ADOPTED)
    assert_true(exists(dir + "/initial-admin.toml"))
    _at(rig, 30)
    var answer = _reset(rig, _op("ops"), "admin")
    assert_equal(answer.status, GrpcStatus.ok())
    assert_false(exists(dir + "/initial-admin.toml"), "the file is deleted by the reset")
    _at(rig, Int(HOUR) + 5)
    assert_equal(adopt_initial_admin(rig.api).kind, Outcome.ABSENT)
    var password = decode_proto[ResetPasswordResponse](answer.body.copy()).password
    assert_true(rig.api.accounts.user("admin").value().must_change)
    assert_false(rig.api.accounts.user("admin").value().initial_void)
    assert_true(rig.api.passwords.verify(password, StoredHash(rig.api.accounts.user("admin").value().hash)).kind == Verdict.RIGHT)
    _clean(dir)


# Proves: a file the reset did not come from (another id) stays, and so does one that does not read (mode 0644); the reset is made all the same.
# Catches: a reset that deletes a file for another deployment, or that fails because a file cannot be read.
def test_a_reset_leaves_a_file_it_did_not_come_from_and_one_that_does_not_read() raises:
    var first = _with_file("users_reset_other_file")
    ref rig = first.rig
    var dir = first.dir.copy()
    _put_file(dir, "first", "admin", START + HOUR, 0o400)
    assert_equal(adopt_initial_admin(rig.api).kind, Outcome.ADOPTED)
    _put_file(dir, "second", "admin", START + HOUR, 0o400)
    assert_equal(_reset(rig, _op("ops"), "admin").status, GrpcStatus.ok())
    assert_true(exists(dir + "/initial-admin.toml"), "another id's file stays")
    _clean(dir)

    var second = _with_file("users_reset_bad_file")
    ref again = second.rig
    var dir2 = second.dir.copy()
    _put_file(dir2, "first", "admin", START + HOUR, 0o400)
    assert_equal(adopt_initial_admin(again.api).kind, Outcome.ADOPTED)
    _put_file(dir2, "first", "admin", START + HOUR, 0o644)
    assert_equal(_reset(again, _op("ops"), "admin").status, GrpcStatus.ok())
    assert_true(exists(dir2 + "/initial-admin.toml"), "a file that does not read stays")
    _clean(dir2)


# Proves: a user whose password came from an initial-admin file is reset all the same by a coordinator that holds no such file (started without the flag
# since): there is no file to delete and the reset is made.
# Catches: a reset that needs the flag it was started with.
def test_a_reset_is_made_without_a_file_to_look_at() raises:
    var rig = _world()
    var adopted = rig.api.accounts.user("alice").value().copy()
    adopted.initial_id = Optional[String]("first")
    rig.api.accounts = AccountStore[Fake](rig.fake.copy(), _replace(rig.api.accounts.snapshot(), adopted^))
    var answer = _reset(rig, _op("bob"), "alice")
    assert_equal(answer.status, GrpcStatus.ok())
    var password = decode_proto[ResetPasswordResponse](answer.body.copy()).password
    assert_true(_signs_in(rig, "alice", password))


# Proves: a store that cannot write the accounts refuses create and reset `store_failed` and leaves them as they were; an audit that cannot be written
# refuses create `audit_unavailable` before the accounts are touched; and once the store takes writes again the same call is made.
# Catches: a user the page was told of whose row was never written.
def test_a_store_or_an_audit_that_cannot_write_refuses_the_change() raises:
    var rig = _world()
    var before = rig.api.accounts.snapshot()
    rig.fake.refuse_accounts(store_failure())
    var failed = _status(GRPC_INTERNAL, "store_failed")
    assert_equal(_create(rig, _op("ops"), "carol").status, failed)
    assert_equal(_reset(rig, _op("ops"), "alice").status, failed)
    assert_true(rig.api.accounts.snapshot() == before)
    rig.fake.heal()
    rig.fake.refuse_lines(audit_failure())
    assert_equal(_create(rig, _op("ops"), "carol").status, _status(GRPC_UNAVAILABLE, "audit_unavailable"))
    assert_true(rig.api.accounts.snapshot() == before)
    rig.fake.heal()
    assert_equal(_create(rig, _op("ops"), "carol").status, GrpcStatus.ok(), "made once the store writes")


# Proves: random bytes that cannot be had make no password: create and reset are `store_failed`, nothing is changed or audited, and disable and delete
# are still served.
# Catches: a user made with a password nobody was told, or a call that audits a creation that did not happen.
def test_no_random_bytes_make_no_password_and_no_token() raises:
    var setup = RigSetup()
    setup.random = ApiRandom.failing()
    var rig = _world(setup^)
    var before = rig.api.accounts.snapshot()
    var failed = _status(GRPC_INTERNAL, "store_failed")
    assert_equal(_create(rig, _op("ops"), "carol").status, failed)
    assert_equal(_reset(rig, _op("ops"), "alice").status, failed)
    assert_true(rig.api.accounts.snapshot() == before)
    assert_equal(len(_audit(rig)), 0)
    assert_equal(_disable(rig, _op("ops"), "bob").status, GrpcStatus.ok())
    assert_equal(_delete(rig, _op("ops"), "bob").status, GrpcStatus.ok())


# Proves: a call made with an API token is checked as the token's owner: resetting the owner's own password is `own_password`, and the entries a token's
# call makes name the owner as `by` and the token as `api_token`, while a call made with a token of the tokens file carries none.
# Catches: an audit that names the token as the actor, one that drops the token, and a check that reads the token's name in place of the owner's.
def test_a_call_made_with_a_token_is_audited_by_its_owner_with_the_token_named() raises:
    var rig = _world()
    var made = api_tokens_call(rig.api, "Create", _op("alice"), Span(encode_proto(CreateApiTokenRequest("alice-bot", None))))
    var secret = decode_proto[CreateApiTokenResponse](made.body.copy()).secret
    var with_token = Caller.of_operator(operator_of(rig.api, Optional[String](secret)))
    assert_equal(_create(rig, with_token, "carol").status, GrpcStatus.ok())
    assert_equal(_reset(rig, with_token, "alice").status, _status(GRPC_FAILED_PRECONDITION, "own_password"))
    var file = Caller.of_operator(operator_of(rig.api, Optional[String](String(OPERATOR_TOKEN))))
    assert_equal(_disable(rig, file, "carol").status, GrpcStatus.ok())
    var said = _audit(rig)
    assert_equal(len(said), 3)
    assert_true(_is(said[1], "alice", "user_create", "carol"))
    assert_true(_is(said[2], "operator", "user_disable", "carol"))
    assert_false(Bool(said[0].api_token))
    assert_equal(said[1].api_token.value(), "alice-bot")
    assert_false(Bool(said[2].api_token))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
