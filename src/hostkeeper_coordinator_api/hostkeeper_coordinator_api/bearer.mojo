# =============================================================================
# bearer.mojo -- who a bearer token is: an operator of the tokens file, an API token acting as its enabled owner, or nobody.
# =============================================================================
#
# The port of `Coordinator::operator` and `Coordinator::caller` of crates/hostkeeper-coordinator/src/operator_accounts.rs. The token the
# bearer presents is looked up among the tokens file's and the stored API tokens (`OperatorTokens.name_of_among`, which compares digests
# in constant time and lets the file win); a file token is the operator it is named for, a stored one acts as its owner, with the token
# named, while the token is stored and the owner is an enabled user.
#
# Differences from the Rust: `caller_of_bearer` is the Rust `Coordinator::caller` without CI's token (the router's `admit_via` checks
# that), so it answers an operator or anonymous.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.caller import Caller, Denied, Operator, TokenName

from hostkeeper_coordinator_api.account_builders import acting_owner
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.tokens import Bearer


def _unauthorized() -> Denied:
    return Denied(Denied.UNAUTHORIZED)


def _name(text: String) raises Denied -> TokenName:
    """`text` as an operator's name; a name that is not one is unauthorized."""
    try:
        return TokenName.parse(text)
    except:
        raise _unauthorized()


def operator_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], bearer: Optional[String]) raises Denied -> Operator:
    """The operator `bearer` is: the operator a tokens-file token is named for, or the enabled owner of a stored API token, with the token
    named. Raises `Denied.UNAUTHORIZED` for no bearer, a token nobody holds, a stored token whose owner is gone or disabled, and a name
    that is not an operator's."""
    if not bearer:
        raise _unauthorized()
    var held = api.accounts.snapshot()
    var stored = List[Tuple[String, String]]()
    var tokens = held.tokens()
    for i in range(len(tokens)):
        stored.append((tokens[i].name.copy(), tokens[i].sha256.copy()))
    var found = api.tokens.name_of_among(bearer.value(), stored)
    if not found:
        raise _unauthorized()
    var who = found.take()
    if who.kind == Bearer.FILE:
        return Operator.named(_name(who.name))
    var owner = acting_owner(held, who.name)
    if not owner:
        raise _unauthorized()
    return Operator.with_token(_name(owner.value().name), _name(who.name))


def caller_of_bearer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], bearer: Optional[String]) -> Caller:
    """The caller `bearer` is: an operator, or anonymous."""
    try:
        return Caller.of_operator(operator_of(api, bearer))
    except:
        return Caller.anonymous()
