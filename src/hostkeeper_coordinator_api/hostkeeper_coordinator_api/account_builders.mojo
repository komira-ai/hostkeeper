# =============================================================================
# account_builders.mojo -- the changes made to the accounts: users and tokens added, edited and removed, and whose bearer a token is.
# =============================================================================
#
# The port of the builders of crates/hostkeeper-coordinator/src/accounts.rs (`with_user`, `with_user_edited`, `with_enabled`,
# `without_user`, `with_token`, `without_token`, `acting_owner`, `tokens_of`, `enabled_users`) over the store package's `Accounts`, which
# holds the data and the rules of `Accounts::new` (the names, the PHC hash, the digests). Each builder answers new accounts, or raises
# the `AccountsError` of the first rule the result breaks; the accounts it was given are untouched.
#
# Differences from the Rust: the closure `with_user_edited` takes is a struct of the trait `UserEdit`, whose `apply` changes the user
# it is given; the edit may set any field and the name is put back, so an edit never renames a record.
# =============================================================================

from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User, _named
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.ordered import OrderedMap


trait UserEdit(Deinitable):
    """A change of one user: what it does to the user it is given."""

    def apply(mut self, mut user: User):
        """Changes `user`. Its name is put back by the builder, whatever this does to it."""
        ...


struct _SetEnabled(UserEdit):
    """The edit that enables or disables a user."""

    var enabled: Bool

    def __init__(out self, enabled: Bool):
        self.enabled = enabled

    def apply(mut self, mut user: User):
        user.enabled = self.enabled


def _users_of(held: Accounts) -> OrderedMap[User]:
    """The users of `held`, by name."""
    var out = OrderedMap[User]()
    var all = held.users()
    for i in range(len(all)):
        _ = out.insert(all[i].name, all[i].copy())
    return out^


def _tokens_of(held: Accounts) -> OrderedMap[ApiToken]:
    """The tokens of `held`, by name."""
    var out = OrderedMap[ApiToken]()
    var all = held.tokens()
    for i in range(len(all)):
        _ = out.insert(all[i].name, all[i].copy())
    return out^


def _tokens_not_of(held: Accounts, owner: String) -> OrderedMap[ApiToken]:
    """The tokens of `held` that `owner` does not own."""
    var out = OrderedMap[ApiToken]()
    var all = held.tokens()
    for i in range(len(all)):
        if all[i].owner != owner:
            _ = out.insert(all[i].name, all[i].copy())
    return out^


def enabled_users(held: Accounts) -> Int:
    """How many users are enabled."""
    var count = 0
    var all = held.users()
    for i in range(len(all)):
        if all[i].enabled:
            count += 1
    return count


def acting_owner(held: Accounts, token_name: String) -> Optional[User]:
    """The user the token `token_name` acts as: its owner, while the token is stored and the owner is a user who is enabled. None
    otherwise: the token is refused."""
    var token = held.token(token_name)
    if not token:
        return Optional[User]()
    var owner = held.user(token.value().owner)
    if owner and owner.value().enabled:
        return owner^
    return Optional[User]()


def tokens_of(held: Accounts, name: String) -> List[ApiToken]:
    """The API tokens the user `name` owns, by name."""
    var out = List[ApiToken]()
    var all = held.tokens()
    for i in range(len(all)):
        if all[i].owner == name:
            out.append(all[i].copy())
    return out^


def with_user(held: Accounts, var user: User) raises AccountsError -> Accounts:
    """The accounts with `user` added, without any token that names the user as its owner (one stored before tokens had owners, whose
    maker was deleted then). Raises: the name is refused or taken, or the hash is not a PHC string."""
    _named(user.name)
    if held.user(user.name) or held.token(user.name):
        raise AccountsError.taken(user.name)
    var users = _users_of(held)
    _ = users.insert(user.name, user.copy())
    return Accounts.new(users^, _tokens_not_of(held, user.name))


def with_user_edited[E: UserEdit](held: Accounts, name: String, var edit: E) raises AccountsError -> Accounts:
    """The accounts with the user `name` changed by `edit`: the name is not changed. Raises `NO_USER` when there is none, `HASH` when
    `edit` left a hash that is not an Argon2id PHC string, `LAST_ENABLED` when `edit` disabled the only enabled user."""
    var found = held.user(name)
    if not found:
        raise AccountsError.no_user(name)
    var user = found.take()
    var was_enabled = user.enabled
    edit.apply(user)
    user.name = name.copy()
    var users = _users_of(held)
    _ = users.insert(name, user^)
    var edited = Accounts.new(users^, _tokens_of(held))
    if was_enabled and enabled_users(edited) == 0:
        raise AccountsError.last_enabled()
    return edited^


def with_enabled(held: Accounts, name: String, enabled: Bool) raises AccountsError -> Accounts:
    """The accounts with the user `name` enabled or disabled. Raises `NO_USER` when there is none, `LAST_ENABLED` when it is the only
    enabled user and is to be disabled."""
    var user = held.user(name)
    if not user:
        raise AccountsError.no_user(name)
    if not enabled and user.value().enabled and enabled_users(held) == 1:
        raise AccountsError.last_enabled()
    return with_user_edited(held, name, _SetEnabled(enabled))


def without_user(held: Accounts, name: String) raises AccountsError -> Accounts:
    """The accounts without the user `name` and without the API tokens they own (`tokens_of`): a user made later under the name does not
    get them. Raises `NO_USER` when there is none, `LAST_ENABLED` when it is the only enabled user."""
    var user = held.user(name)
    if not user:
        raise AccountsError.no_user(name)
    if user.value().enabled and enabled_users(held) == 1:
        raise AccountsError.last_enabled()
    var users = _users_of(held)
    _ = users.remove(name)
    return Accounts.new(users^, _tokens_not_of(held, name))


def with_token(held: Accounts, var token: ApiToken) raises AccountsError -> Accounts:
    """The accounts with `token` added. A token with no owner is owned by its maker, `created_by`, as a stored record with none is.
    Raises: the name is refused or taken, the owner is no user (`NO_USER`), or the digest is not 64 lowercase hex digits or is another
    token's."""
    _named(token.name)
    if held.user(token.name) or held.token(token.name):
        raise AccountsError.taken(token.name)
    if token.owner.byte_length() == 0:
        token.owner = token.created_by.copy()
    if not held.user(token.owner):
        raise AccountsError.no_user(token.owner)
    var tokens = _tokens_of(held)
    var key = token.name.copy()
    _ = tokens.insert(key, token^)
    return Accounts.new(_users_of(held), tokens^)


def without_token(held: Accounts, name: String) raises AccountsError -> Accounts:
    """The accounts without the token `name`. Raises `NO_TOKEN` when there is none."""
    var tokens = _tokens_of(held)
    if not tokens.remove(name):
        raise AccountsError.no_token(name)
    return Accounts.new(_users_of(held), tokens^)
