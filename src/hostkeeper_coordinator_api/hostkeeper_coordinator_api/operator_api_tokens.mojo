# =============================================================================
# operator_api_tokens.mojo -- `ApiTokens` of `hostkeeper.operator.v1`: the three calls that list, make and revoke API tokens.
# =============================================================================
#
# The port of the `api_tokens_*` handlers of crates/hostkeeper-coordinator/src/operator_accounts.rs and of the adapter
# crates/hostkeeper-coordinator/src/grpc/operator_accounts.rs. A token is `hkt_` and 43 base64url characters of 32 random bytes, shown once, in
# the answer of the call that made it; the store keeps its SHA-256 only, and the audit and the log never hold it. Every call that changes
# the accounts is audited first (account_change.mojo).
#
# Differences from the Rust: the adapter takes the `Caller` that `operator_admit` made of the credential, judges it before it reads the bytes, and
# answers `invalid_request` for bytes that are no message (operator_support); a method `ApiTokens` lacks is UNIMPLEMENTED with no message. The
# SHA-256 and the base64url text are komira's. The Postgres accounts adapter is not ported in this step.
# =============================================================================

from crypto import hex_lower_array_32, sha256_string
from encoding import base64_url_encode_nopad
from log import ArgStr, Field, error

from hostkeeper_proto.accounts import (
    ApiTokenInfo,
    ApiTokenSource,
    ApiTokensRefusal,
    CreateApiTokenRequest,
    CreateApiTokenResponse,
    ListApiTokensRequest,
    ListApiTokensResponse,
    RevokeApiTokenRequest,
    RevokeApiTokenResponse,
)

from hostkeeper_coordinator_store.accounts import Accounts, ApiToken
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import API_TOKEN_CREATE, API_TOKEN_REVOKE, about
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, TokenName

from hostkeeper_coordinator_api.account_builders import with_token, without_token
from hostkeeper_coordinator_api.account_change import Stopped, change_accounts
from hostkeeper_coordinator_api.account_store import AccountsEdit
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_API_TOKENS

comptime TOKEN_BYTES: Int = 32
"""How many random bytes a token has."""
comptime TOKEN_PREFIX: StaticString = "hkt_"
"""The prefix of every token made here, which lets a secret scanner find a leaked one."""


def stored_info(token: ApiToken) -> ApiTokenInfo:
    """A token of the store as the answer says it: never the digest."""
    return ApiTokenInfo(
        token.name.copy(),
        ApiTokenSource(ApiTokenSource.API_TOKEN_SOURCE_STORE),
        token.created_by.copy(),
        token.created_at,
        token.owner.copy(),
    )


def _tokens_refusal(why: Stopped) -> Int:
    """The value of `ApiTokensRefusal` that says why a change did not happen."""
    if why.kind == Stopped.AUDIT:
        error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_api.operator_api_tokens"](
            Field("why", ArgStr(String(why.audit)))
        )
        if why.audit.kind == OpsError.AUDIT_UNAVAILABLE:
            return ApiTokensRefusal.API_TOKENS_REFUSAL_AUDIT_UNAVAILABLE
        return ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED
    var kind = why.accounts.kind
    if kind == AccountsError.TAKEN:
        return ApiTokensRefusal.API_TOKENS_REFUSAL_NAME_TAKEN
    if kind == AccountsError.NO_TOKEN:
        return ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_TOKEN
    if kind == AccountsError.NO_USER:
        return ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_OWNER
    error["a change of the API tokens was not written: nothing changed", "hostkeeper_coordinator_api.operator_api_tokens"](
        Field("why", ArgStr(String(why.accounts)))
    )
    return ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED


struct _AddToken(AccountsEdit):
    var token: ApiToken

    def __init__(out self, var token: ApiToken):
        self.token = token^

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_token(held, self.token.copy())


struct _RemoveToken(AccountsEdit):
    var name: String

    def __init__(out self, name: String):
        self.name = name.copy()

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return without_token(held, self.name)


def _refuse(number: Int) -> GrpcAnswer:
    return refused(SVC_API_TOKENS, number)


def _new_secret[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C]) -> Optional[String]:
    """A token of `TOKEN_BYTES` random bytes with its prefix; none if there are none."""
    var bytes = List[UInt8](length=TOKEN_BYTES, fill=0)
    if not api.random.fill(bytes):
        return Optional[String]()
    return Optional[String](String(TOKEN_PREFIX) + base64_url_encode_nopad(Span(bytes)))


def _list[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) -> GrpcAnswer:
    """`ApiTokens.List`: the tokens of the tokens file, which are read-only, then those of the store, each by name."""
    var out = List[ApiTokenInfo]()
    var names = api.tokens.names()
    for i in range(len(names)):
        out.append(
            ApiTokenInfo(
                names[i].copy(), ApiTokenSource(ApiTokenSource.API_TOKEN_SOURCE_TOKENS_FILE), String(), UInt64(0), String()
            )
        )
    var stored = api.accounts.snapshot().tokens()
    for i in range(len(stored)):
        out.append(stored_info(stored[i]))
    return answered(ListApiTokensResponse(out^))


def _create[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: CreateApiTokenRequest) -> GrpcAnswer:
    """`ApiTokens.Create`: a token, which is in the answer and nowhere else, owned by the user the request names or else by the caller.
    Audited as `api_token_create`, with the owner in the reason."""
    try:
        var by = caller.operator()
        var name: TokenName
        try:
            name = TokenName.parse(request.name)
        except:
            return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_INVALID_REQUEST)
        if api.tokens.has_name(name.as_str()):
            return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_NAME_TAKEN)
        var owner = by.name()
        if request.owner:
            owner = request.owner.value().copy()
        if not api.accounts.user(owner):
            return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_OWNER)
        var made = _new_secret(api)
        if not made:
            return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED)
        var secret = made.take()
        var sha256 = hex_lower_array_32(sha256_string(secret))
        if api.tokens.has_digest(sha256):
            error["a token made here is one of the tokens file's: none was made", "hostkeeper_coordinator_api.operator_api_tokens"]()
            return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED)
        var token = ApiToken()
        token.name = name.as_str()
        token.sha256 = sha256^
        token.owner = owner.copy()
        token.created_by = by.name()
        token.created_at = api.unix_now()
        var entry = about(by, String(API_TOKEN_CREATE), name.as_str())
        entry.reason = Optional[String]("owner " + owner)
        var entries = List[AuditEntry]()
        entries.append(entry^)
        var edit = _AddToken(token.copy())
        try:
            change_accounts(api, entries^, edit)
        except why:
            return _refuse(_tokens_refusal(why))
        return answered(CreateApiTokenResponse(Optional[ApiTokenInfo](stored_info(token)), secret^))
    except:
        return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED)


def _revoke[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], caller: Caller, request: RevokeApiTokenRequest) -> GrpcAnswer:
    """`ApiTokens.Revoke`: the token is refused from now on. Audited as `api_token_revoke`."""
    try:
        var by = caller.operator()
        var entries = List[AuditEntry]()
        entries.append(about(by, String(API_TOKEN_REVOKE), request.name))
        var edit = _RemoveToken(request.name)
        try:
            change_accounts(api, entries^, edit)
        except why:
            return _refuse(_tokens_refusal(why))
        return answered(RevokeApiTokenResponse())
    except:
        return _refuse(ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED)


def api_tokens_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`ApiTokens.<method>` of the encoded request `message` as `caller`: the encoded response of the handler, or the status of its
    refusal. A method `ApiTokens` lacks is UNIMPLEMENTED with no message; the caller is judged before the bytes are read, and bytes that are no
    message are `invalid_request`."""
    if method != "List" and method != "Create" and method != "Revoke":
        return unimplemented()
    var denied = judge_caller(SVC_API_TOKENS, caller)
    if denied:
        return denied.take()
    var invalid = ApiTokensRefusal.API_TOKENS_REFUSAL_INVALID_REQUEST
    if method == "List":
        var request = read_message[ListApiTokensRequest](message)
        if not request:
            return _refuse(invalid)
        return _list(api)
    if method == "Create":
        var request = read_message[CreateApiTokenRequest](message)
        if not request:
            return _refuse(invalid)
        return _create(api, caller, request.take())
    var request = read_message[RevokeApiTokenRequest](message)
    if not request:
        return _refuse(invalid)
    return _revoke(api, caller, request.take())
