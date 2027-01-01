# =============================================================================
# operator_users.mojo -- `Users` of `hostkeeper.operator.v1`: the six calls that list, make, disable, enable, reset and delete users.
# =============================================================================
#
# The port of the `users_*` handlers of crates/hostkeeper-coordinator/src/operator_accounts.rs and of the adapter
# crates/hostkeeper-coordinator/src/grpc/operator_accounts.rs. Every call that changes the accounts is audited first (account_change.mojo);
# a password the call makes is in its answer and nowhere else, and the audit and the log never hold it.
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential, judges it before it reads the bytes, and
# answers `invalid_request` for bytes that are no message (operator_support); a method `Users` lacks is UNIMPLEMENTED with no message. Ending the
# sessions of a user cannot fail here (the sessions are in memory), so the Rust's `store_failed` after a change that was made has no counterpart.
# The Postgres accounts adapter is not ported in this step.
# =============================================================================

from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_proto.accounts import (
    CreateUserRequest,
    CreateUserResponse,
    DeleteUserRequest,
    DeleteUserResponse,
    DisableUserRequest,
    DisableUserResponse,
    EnableUserRequest,
    EnableUserResponse,
    ListUsersRequest,
    ListUsersResponse,
    ResetPasswordRequest,
    ResetPasswordResponse,
    UserInfo,
    UsersRefusal,
)

from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import (
    API_TOKEN_REVOKE,
    PASSWORD_RESET,
    USER_CREATE,
    USER_DELETE,
    USER_DISABLE,
    USER_ENABLE,
    about,
)
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName

from hostkeeper_coordinator_api.account_builders import (
    UserEdit,
    tokens_of,
    with_enabled,
    with_user,
    with_user_edited,
    without_user,
)
from hostkeeper_coordinator_api.account_change import Stopped, change_accounts
from hostkeeper_coordinator_api.account_store import AccountsEdit
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.initial_admin import delete_if_adopted
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_USERS

comptime ALPHABET: StaticString = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
"""The characters of a temporary password: letters and digits without the ones that look alike (`I`, `O`, `l`, `0`, `1`)."""
comptime PASSWORD_CHARS: Int = 24
"""The characters of a temporary password."""
comptime FIRST_UNUSED_BYTE: Int = 228
"""The first byte value that is not drawn from: 228 is the largest multiple of the alphabet's 57 characters up to 256."""


def random_password[R: RandomSource](mut random: R) -> Optional[String]:
    """A temporary password of `PASSWORD_CHARS` characters from the bytes `random` gives; none if it gives none. A byte that would favour a
    character (`FIRST_UNUSED_BYTE` and above) is dropped and another drawn."""
    var letters = ALPHABET.as_bytes()
    var password = String()
    var taken = 0
    while taken < PASSWORD_CHARS:
        var bytes = List[UInt8](length=2 * PASSWORD_CHARS, fill=0)
        if not random.fill(bytes):
            return Optional[String]()
        for i in range(len(bytes)):
            var b = Int(bytes[i])
            if b < FIRST_UNUSED_BYTE and taken < PASSWORD_CHARS:
                password += chr(Int(letters[b % len(letters)]))
                taken += 1
    return Optional[String](password^)


def user_info(user: User) -> UserInfo:
    """A user as the answer says it: never the hash."""
    var until = Optional[UInt64]()
    if user.must_change:
        until = user.initial_expires_at
    return UserInfo(
        user.name.copy(), user.enabled, user.must_change, user.created_by.copy(), user.created_at, user.last_login_at, until^
    )


def _users_refusal(why: Stopped) -> Int:
    """The value of `UsersRefusal` that says why a change did not happen."""
    if why.kind == Stopped.AUDIT:
        error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_api.operator_users"](
            Field("why", ArgStr(String(why.audit)))
        )
        if why.audit.kind == OpsError.AUDIT_UNAVAILABLE:
            return UsersRefusal.USERS_REFUSAL_AUDIT_UNAVAILABLE
        return UsersRefusal.USERS_REFUSAL_STORE_FAILED
    var kind = why.accounts.kind
    if kind == AccountsError.TAKEN:
        return UsersRefusal.USERS_REFUSAL_NAME_TAKEN
    if kind == AccountsError.NO_USER:
        return UsersRefusal.USERS_REFUSAL_UNKNOWN_USER
    if kind == AccountsError.LAST_ENABLED:
        return UsersRefusal.USERS_REFUSAL_LAST_ENABLED
    error["a change of the users was not written: nothing changed", "hostkeeper_coordinator_api.operator_users"](
        Field("why", ArgStr(String(why.accounts)))
    )
    return UsersRefusal.USERS_REFUSAL_STORE_FAILED


# ---- the edits ----------------------------------------------------------------------------------


struct _AddUser(AccountsEdit):
    var user: User

    def __init__(out self, var user: User):
        self.user = user^

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user(held, self.user.copy())


struct _SetEnabled(AccountsEdit):
    var name: String
    var enabled: Bool

    def __init__(out self, name: String, enabled: Bool):
        self.name = name.copy()
        self.enabled = enabled

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_enabled(held, self.name, self.enabled)


struct _NewPassword(UserEdit):
    """A reset: the new hash, which must be changed at the next sign-in, within the second `until`."""

    var hash: String
    var until: UInt64

    def __init__(out self, hash: String, until: UInt64):
        self.hash = hash.copy()
        self.until = until

    def apply(mut self, mut user: User):
        user.hash = self.hash.copy()
        user.must_change = True
        user.initial_expires_at = Optional[UInt64](self.until)
        user.initial_void = False


struct _Reset(AccountsEdit):
    var name: String
    var hash: String
    var until: UInt64

    def __init__(out self, name: String, hash: String, until: UInt64):
        self.name = name.copy()
        self.hash = hash.copy()
        self.until = until

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user_edited(held, self.name, _NewPassword(self.hash, self.until))


struct _Remove(AccountsEdit):
    var name: String

    def __init__(out self, name: String):
        self.name = name.copy()

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return without_user(held, self.name)


# ---- the calls ----------------------------------------------------------------------------------


def _operator(caller: Caller) raises -> Operator:
    """The operator of a caller already judged to be one."""
    return caller.operator()


def _refuse(number: Int) -> GrpcAnswer:
    return refused(SVC_USERS, number)


def _user_now[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], name: String) -> Optional[UserInfo]:
    """The user `name` as the answer says it: none if a call that removed them came between."""
    var user = api.accounts.user(name)
    if not user:
        return Optional[UserInfo]()
    return Optional[UserInfo](user_info(user.value()))


def _temporary[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C]) -> Optional[Tuple[String, String]]:
    """A temporary password and its hash, drawn and made under the coordinator's sign-in; none if there are no random bytes or the hash
    could not be made."""
    var password = random_password(api.random)
    if not password:
        return Optional[Tuple[String, String]]()
    try:
        var hash = api.passwords.hash(password.value())
        return Optional[Tuple[String, String]]((password.take(), hash.as_str()))
    except:
        return Optional[Tuple[String, String]]()


def _list[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) -> GrpcAnswer:
    """`Users.List`: every user, by name. Changes nothing."""
    var users = List[UserInfo]()
    var all = api.accounts.snapshot().users()
    for i in range(len(all)):
        users.append(user_info(all[i]))
    return answered(ListUsersResponse(users^))


def _create[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: CreateUserRequest) -> GrpcAnswer:
    """`Users.Create`: a user with a temporary password, which is in the answer and nowhere else. Audited as `user_create`."""
    try:
        var by = _operator(caller)
        var name: TokenName
        try:
            name = TokenName.parse(request.name)
        except:
            return _refuse(UsersRefusal.USERS_REFUSAL_INVALID_REQUEST)
        if api.tokens.has_name(name.as_str()):
            return _refuse(UsersRefusal.USERS_REFUSAL_NAME_TAKEN)
        var made = _temporary(api)
        if not made:
            return _refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED)
        var password = made.value()[0].copy()
        var now = api.unix_now()
        var user = User()
        user.name = name.as_str()
        user.hash = made.value()[1].copy()
        user.enabled = True
        user.must_change = True
        user.initial_expires_at = Optional[UInt64](now + api.config.temporary_secs)
        user.created_by = by.name()
        user.created_at = now
        var entries = List[AuditEntry]()
        entries.append(about(by, String(USER_CREATE), name.as_str()))
        var edit = _AddUser(user.copy())
        try:
            change_accounts(api, entries^, edit)
        except why:
            return _refuse(_users_refusal(why))
        return answered(CreateUserResponse(Optional[UserInfo](user_info(user)), password^))
    except:
        return _refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED)


def _set_enabled[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, name: String, enabled: Bool, action: String) -> Optional[GrpcAnswer]:
    """Enables or disables the user `name`, audited as `action`: none when it was done."""
    try:
        var by = _operator(caller)
        var entries = List[AuditEntry]()
        entries.append(about(by, action, name))
        var edit = _SetEnabled(name, enabled)
        try:
            change_accounts(api, entries^, edit)
        except why:
            return Optional[GrpcAnswer](_refuse(_users_refusal(why)))
    except:
        return Optional[GrpcAnswer](_refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED))
    return Optional[GrpcAnswer]()


def _disable[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: DisableUserRequest) -> GrpcAnswer:
    """`Users.Disable`: the user cannot sign in, and their sessions end at once. Audited as `user_disable`."""
    var stopped = _set_enabled(api, caller, request.name, False, String(USER_DISABLE))
    if stopped:
        return stopped.take()
    _ = api.sessions.close_user(request.name, Optional[String]())
    return answered(DisableUserResponse(_user_now(api, request.name)))


def _enable[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: EnableUserRequest) -> GrpcAnswer:
    """`Users.Enable`: the user may sign in again. Audited as `user_enable`."""
    var stopped = _set_enabled(api, caller, request.name, True, String(USER_ENABLE))
    if stopped:
        return stopped.take()
    return answered(EnableUserResponse(_user_now(api, request.name)))


def _reset[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: ResetPasswordRequest) -> GrpcAnswer:
    """`Users.ResetPassword`: a new temporary password, in the answer and nowhere else; the user must change it at the next sign-in, within
    the hour, and their sessions end. Audited as `password_reset`, by the caller, about the user."""
    try:
        var by = _operator(caller)
        var name = request.name.copy()
        if by.name() == name:
            return _refuse(UsersRefusal.USERS_REFUSAL_OWN_PASSWORD)
        var made = _temporary(api)
        if not made:
            return _refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED)
        var password = made.value()[0].copy()
        var hash = made.value()[1].copy()
        var until = api.unix_now() + api.config.temporary_secs
        var adopted = Optional[String]()
        var before = api.accounts.user(name)
        if before:
            adopted = before.value().initial_id.copy()
        var entries = List[AuditEntry]()
        entries.append(about(by, String(PASSWORD_RESET), name))
        var edit = _Reset(name, hash, until)
        try:
            change_accounts(api, entries^, edit)
        except why:
            return _refuse(_users_refusal(why))
        _ = api.sessions.close_user(name, Optional[String]())
        if adopted and api.initial_admin:
            try:
                delete_if_adopted(api, name, adopted.value())
            except why:
                warn["the initial-admin file was not deleted", "hostkeeper_coordinator_api.operator_users"](
                    Field("why", ArgStr(String(why)))
                )
        return answered(ResetPasswordResponse(_user_now(api, name), password^))
    except:
        return _refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED)


def _delete[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: DeleteUserRequest) -> GrpcAnswer:
    """`Users.Delete`: the user is removed with the API tokens they own, and their sessions end. Audited as `user_delete`, then
    `api_token_revoke` for each of their tokens, with the reason `owner deleted`."""
    try:
        var by = _operator(caller)
        var name = request.name.copy()
        var entries = List[AuditEntry]()
        entries.append(about(by, String(USER_DELETE), name))
        var owned = tokens_of(api.accounts.snapshot(), name)
        for i in range(len(owned)):
            var entry = about(by, String(API_TOKEN_REVOKE), owned[i].name)
            entry.reason = Optional[String](String("owner deleted"))
            entries.append(entry^)
        var edit = _Remove(name)
        try:
            change_accounts(api, entries^, edit)
        except why:
            return _refuse(_users_refusal(why))
        _ = api.sessions.close_user(name, Optional[String]())
        return answered(DeleteUserResponse())
    except:
        return _refuse(UsersRefusal.USERS_REFUSAL_STORE_FAILED)


def _has(method: String) -> Bool:
    """Whether `Users` has a method called `method`."""
    return (
        method == "List"
        or method == "Create"
        or method == "Disable"
        or method == "Enable"
        or method == "ResetPassword"
        or method == "Delete"
    )


def users_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Users.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its refusal.
    A method `Users` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes that are no message are
    `invalid_request`."""
    if not _has(method):
        return unimplemented()
    var denied = judge_caller(SVC_USERS, caller)
    if denied:
        return denied.take()
    var invalid = UsersRefusal.USERS_REFUSAL_INVALID_REQUEST

    if method == "List":
        var request = read_message[ListUsersRequest](message)
        if not request:
            return _refuse(invalid)
        return _list(api)
    if method == "Create":
        var request = read_message[CreateUserRequest](message)
        if not request:
            return _refuse(invalid)
        return _create(api, caller, request.take())
    if method == "Disable":
        var request = read_message[DisableUserRequest](message)
        if not request:
            return _refuse(invalid)
        return _disable(api, caller, request.take())
    if method == "Enable":
        var request = read_message[EnableUserRequest](message)
        if not request:
            return _refuse(invalid)
        return _enable(api, caller, request.take())
    if method == "ResetPassword":
        var request = read_message[ResetPasswordRequest](message)
        if not request:
            return _refuse(invalid)
        return _reset(api, caller, request.take())
    var request = read_message[DeleteUserRequest](message)
    if not request:
        return _refuse(invalid)
    return _delete(api, caller, request.take())
