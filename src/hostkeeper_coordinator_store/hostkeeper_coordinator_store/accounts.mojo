# =============================================================================
# accounts.mojo -- the operator users and API tokens the store keeps.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/accounts.rs: `User`, `ApiToken` and `Accounts` with their
# serde form (the record each holds in the `users` and `api_tokens` tables, without its name), the rules `Accounts::new`
# judges (a name of the token grammar, one namespace for users and tokens, a PHC password hash, a 64 hex digit digest
# no two tokens share) and `of_records`, the reader of the stored records. `MAX_HASH_BYTES` is in errors_accounts.mojo.
#
# Not ported: the mutation methods (`with_user`, `with_token`, `without_token`, `with_user_edited`, `with_enabled`,
# `without_user`), `acting_owner`, `tokens_of`, `enabled_users`, the file's reader and writer (`parse_file`,
# `encode_file`: the store is Postgres only), `AccountStore`, and `accounts_path`.
#
# Differences: `Debug` is the `Writable` of each type (the user's hash is `<redacted>`, the accounts print counts); an
# error's text carries no line and column (the foundation's `JsonError` has none).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    json_string,
    opt_string,
    opt_u64,
    req_bool,
    req_string,
    req_u64,
    string_or,
    struct_object,
)
from hostkeeper_coordinator_store.errors_accounts import AccountsError, MAX_HASH_BYTES, TokenNameError
from hostkeeper_coordinator_store.ordered import OrderedMap


def _some_u64(value: Optional[UInt64]) -> String:
    """A `{:?}` of an `Option<u64>`."""
    if value:
        return "Some(" + String(value.value()) + ")"
    return "None"


def _some_string(value: Optional[String]) -> String:
    """A `{:?}` of an `Option<String>`."""
    if value:
        return "Some(" + debug_str(value.value()) + ")"
    return "None"


def _text(flag: Bool) -> String:
    """A `{:?}` of a `bool`: `true` or `false`."""
    if flag:
        return "true"
    return "false"


def _same[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether two options are both none or hold equal values."""
    if a:
        if b:
            return a.value() == b.value()
        return False
    return not b


struct User(Copyable, Equatable, Movable, Writable):
    """A user as the store keeps it. `name` is the key of the record and is not in its JSON."""

    var name: String
    """The name, which the audit's `by` is."""
    var hash: String
    """The password's hash, a PHC string."""
    var enabled: Bool
    """Whether the user may sign in."""
    var must_change: Bool
    """Whether the user must choose a new password before anything else."""
    var initial_expires_at: Optional[UInt64]
    """The second until which the password may log in, for an initial or a reset password."""
    var initial_id: Optional[String]
    """The id of the initial-admin file this record adopted."""
    var initial_void: Bool
    """Whether the initial credential was voided."""
    var created_by: String
    """Who made the user."""
    var created_at: UInt64
    """When, in Unix seconds."""
    var last_login_at: Optional[UInt64]
    """When the user last signed in."""

    def __init__(out self):
        """The default user (`User::default()`): empty texts, false, 0 and none."""
        self.name = String()
        self.hash = String()
        self.enabled = False
        self.must_change = False
        self.initial_expires_at = Optional[UInt64]()
        self.initial_id = Optional[String]()
        self.initial_void = False
        self.created_by = String()
        self.created_at = 0
        self.last_login_at = Optional[UInt64]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The record of a user (its name is not in it): `hash`, `enabled`, `created_by` and `created_at` are required, the
        others default; a key it does not know is skipped. The name is left empty (`Accounts`'s `new` sets it)."""
        var value = struct_object(
            raw,
            "struct User",
            "hash enabled must_change? initial_expires_at? initial_id? initial_void? created_by created_at"
            " last_login_at?",
            strict,
        )
        var out = Self()
        out.hash = req_string(value, "hash", strict)
        out.enabled = req_bool(value, "enabled", strict)
        out.must_change = bool_or(value, "must_change", False, strict)
        out.initial_expires_at = opt_u64(value, "initial_expires_at", strict)
        out.initial_id = opt_string(value, "initial_id", strict)
        out.initial_void = bool_or(value, "initial_void", False, strict)
        out.created_by = req_string(value, "created_by", strict)
        out.created_at = req_u64(value, "created_at", strict)
        out.last_login_at = opt_u64(value, "last_login_at", strict)
        return out^

    def to_json(self) -> JsonValue:
        """The record as serde writes it (without the name): `hash`, `enabled`, `must_change`, `initial_expires_at` and
        `initial_id` when set, `initial_void`, `created_by`, `created_at`, `last_login_at` when set."""
        var w = ObjectWriter(False)
        w.put_string("hash", self.hash)
        w.put_bool("enabled", self.enabled)
        w.put_bool("must_change", self.must_change)
        if self.initial_expires_at:
            w.put_u64("initial_expires_at", self.initial_expires_at.value())
        if self.initial_id:
            w.put("initial_id", json_string(self.initial_id.value()))
        w.put_bool("initial_void", self.initial_void)
        w.put_string("created_by", self.created_by)
        w.put_u64("created_at", self.created_at)
        if self.last_login_at:
            w.put_u64("last_login_at", self.last_login_at.value())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.hash == other.hash
            and self.enabled == other.enabled
            and self.must_change == other.must_change
            and _same(self.initial_expires_at, other.initial_expires_at)
            and _same(self.initial_id, other.initial_id)
            and self.initial_void == other.initial_void
            and self.created_by == other.created_by
            and self.created_at == other.created_at
            and _same(self.last_login_at, other.last_login_at)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `{:?}`: every field but the hash, which a log must not hold."""
        writer.write(
            "User { name: ", debug_str(self.name), ", hash: \"<redacted>\", enabled: ", _text(self.enabled),
            ", must_change: ", _text(self.must_change),
            ", initial_expires_at: ", _some_u64(self.initial_expires_at),
            ", initial_id: ", _some_string(self.initial_id),
            ", initial_void: ", _text(self.initial_void),
            ", created_by: ", debug_str(self.created_by),
            ", created_at: ", self.created_at,
            ", last_login_at: ", _some_u64(self.last_login_at), " }",
        )


struct ApiToken(Copyable, Equatable, Movable, Writable):
    """An API token as the store keeps it. `name` is the key of the record and is not in its JSON."""

    var name: String
    """The name, which the audit's `api_token` is."""
    var sha256: String
    """The SHA-256 of the token as 64 lowercase hex digits."""
    var owner: String
    """The user the token belongs to and acts as. A record with none reads as owned by `created_by`."""
    var created_by: String
    """Who made the token."""
    var created_at: UInt64
    """When, in Unix seconds."""

    def __init__(out self):
        """The default token (`ApiToken::default()`): empty texts and 0."""
        self.name = String()
        self.sha256 = String()
        self.owner = String()
        self.created_by = String()
        self.created_at = 0

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The record of a token (its name is not in it): `sha256`, `created_by` and `created_at` are required, `owner`
        defaults to empty; a key it does not know is skipped."""
        var value = struct_object(raw, "struct ApiToken", "sha256 owner? created_by created_at", strict)
        var out = Self()
        out.sha256 = req_string(value, "sha256", strict)
        out.owner = string_or(value, "owner", String(), strict)
        out.created_by = req_string(value, "created_by", strict)
        out.created_at = req_u64(value, "created_at", strict)
        return out^

    def to_json(self) -> JsonValue:
        """The record as serde writes it (without the name): `sha256`, `owner`, `created_by`, `created_at`."""
        var w = ObjectWriter(False)
        w.put_string("sha256", self.sha256)
        w.put_string("owner", self.owner)
        w.put_string("created_by", self.created_by)
        w.put_u64("created_at", self.created_at)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.sha256 == other.sha256
            and self.owner == other.owner
            and self.created_by == other.created_by
            and self.created_at == other.created_at
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's derived `{:?}`."""
        writer.write(
            "ApiToken { name: ", debug_str(self.name), ", sha256: ", debug_str(self.sha256),
            ", owner: ", debug_str(self.owner), ", created_by: ", debug_str(self.created_by),
            ", created_at: ", self.created_at, " }",
        )


struct Record(Copyable, Movable):
    """A stored record: the key it is stored under and the JSON it holds (`(String, serde_json::Value)`)."""

    var name: String
    var value: JsonValue

    def __init__(out self, var name: String, var value: JsonValue):
        self.name = name^
        self.value = value^


def _read_why(error: JsonError) -> String:
    """Why a stored value does not read, without the value (`read_why`): the reader's text for a missing field, and
    otherwise a text that does not quote the value (in a field of a user that is the password hash)."""
    if error.text.startswith("missing field"):
        return error.text.copy()
    return "a field has a value of the wrong type or form"


def _is_label(text: String) -> Bool:
    """Whether `text` is 1 to 32 bytes of `a-z`, `0-9` and `-` (`operate::label`, `MAX_LABEL_BYTES`)."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 32:
        return False
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        var lower = c >= 97 and c <= 122
        var digit = c >= 48 and c <= 57
        if not (lower or digit or c == 45):
            return False
    return True


def _named(name: String) raises AccountsError:
    """The name `name` as a name of a user or a token: the token grammar, and not one the audit uses for changes that are
    not an operator's (`coordinator`, `ci`, `mdm-nonce`, `inventory`, `mdm-gate`)."""
    if not _is_label(name):
        raise AccountsError.of_name(name, TokenNameError.grammar())
    if name == "coordinator" or name == "ci" or name == "mdm-nonce" or name == "inventory" or name == "mdm-gate":
        raise AccountsError.of_name(name, TokenNameError.reserved(name))


def _is_phc_argon2id(hash: String) -> Bool:
    """Whether `hash` is an Argon2id PHC string of a sensible length: `$argon2id$v=..$params$salt$hash` of PHC characters
    only."""
    var bytes = hash.as_bytes()
    if len(bytes) > MAX_HASH_BYTES or not hash.startswith("$argon2id$v="):
        return False
    var dollars = 0
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        var alnum = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
        # `$ = , + / . -`
        var punct = c == 36 or c == 61 or c == 44 or c == 43 or c == 47 or c == 46 or c == 45
        if not (alnum or punct):
            return False
        if c == 36:
            dollars += 1
    return dollars >= 5


def _is_digest(text: String) -> Bool:
    """Whether `text` is 64 lowercase hex digits."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            return False
    return True


struct Accounts(Copyable, Equatable, Movable, Writable):
    """Everything the store holds of the operator's users and API tokens, by name. Made by `new` (or `of_records`), which
    judges the rules and sets each record's name; the empty accounts are `Accounts()`."""

    var _users: OrderedMap[User]
    var _tokens: OrderedMap[ApiToken]

    def __init__(out self):
        """No user and no token."""
        self._users = OrderedMap[User]()
        self._tokens = OrderedMap[ApiToken]()

    @staticmethod
    def new(var users: OrderedMap[User], var tokens: OrderedMap[ApiToken]) raises AccountsError -> Self:
        """The accounts of `users` and `tokens`, each judged: a name that is not a name, a name that is a user's and a
        token's, a hash that is not a PHC string, a digest that is not 64 lowercase hex digits, or one digest on two
        tokens is refused (the first rule broken, users first, each in name order). Each record then holds its name, and
        a token with no owner is owned by its maker."""
        for i in range(len(users)):
            var name = users.key_at(i)
            _named(name)
            if tokens.contains(name):
                raise AccountsError.taken(name)
            if not _is_phc_argon2id(users.value_at(i).hash):
                raise AccountsError.hash(name)
        var seen = OrderedMap[String]()
        for i in range(len(tokens)):
            var name = tokens.key_at(i)
            _named(name)
            var sha256 = tokens.value_at(i).sha256
            if not _is_digest(sha256):
                raise AccountsError.digest(name)
            var first = seen.insert(sha256, name)
            if first:
                raise AccountsError.shared_digest(first.value(), name)
        for i in range(len(users)):
            var user = users.value_at(i)
            user.name = users.key_at(i)
            users.set_value_at(i, user^)
        for i in range(len(tokens)):
            var token = tokens.value_at(i)
            token.name = tokens.key_at(i)
            if token.owner.byte_length() == 0:
                token.owner = token.created_by.copy()
            tokens.set_value_at(i, token^)
        var out = Self()
        out._users = users^
        out._tokens = tokens^
        return out^

    @staticmethod
    def of_records(
        place: String, users: List[Record], tokens: List[Record]
    ) raises AccountsError -> Self:
        """The accounts the stored records `users` and `tokens` hold, each by its name. `AccountsError.invalid(place, why)`
        when a record does not read (`the record <name>: <why>`; a later record of a name replaces an earlier) or the
        accounts break a rule of `new` (`why` is that error's text)."""
        var kept_users = OrderedMap[User]()
        for i in range(len(users)):
            try:
                _ = kept_users.insert(users[i].name, User.from_json(users[i].value, False))
            except e:
                raise AccountsError.invalid(place, "the record " + users[i].name + ": " + _read_why(e))
        var kept_tokens = OrderedMap[ApiToken]()
        for i in range(len(tokens)):
            try:
                _ = kept_tokens.insert(tokens[i].name, ApiToken.from_json(tokens[i].value, False))
            except e:
                raise AccountsError.invalid(place, "the record " + tokens[i].name + ": " + _read_why(e))
        try:
            return Self.new(kept_users^, kept_tokens^)
        except why:
            raise AccountsError.invalid(place, String(why))

    def is_empty(self) -> Bool:
        """Whether the accounts hold no user and no token."""
        return self._users.is_empty() and self._tokens.is_empty()

    def user(self, name: String) -> Optional[User]:
        """The user named `name`."""
        return self._users.get(name)

    def users(self) -> List[User]:
        """Every user, by name."""
        var out = List[User]()
        for i in range(len(self._users)):
            out.append(self._users.value_at(i))
        return out^

    def token(self, name: String) -> Optional[ApiToken]:
        """The API token named `name`."""
        return self._tokens.get(name)

    def tokens(self) -> List[ApiToken]:
        """Every API token, by name."""
        var out = List[ApiToken]()
        for i in range(len(self._tokens)):
            out.append(self._tokens.value_at(i))
        return out^

    def to_json(self) -> JsonValue:
        """The accounts as the file form writes them (compact): `users` and `tokens`, each a map by name of the records,
        each skipped when empty."""
        var w = ObjectWriter(False)
        var users = ObjectWriter(True)
        for i in range(len(self._users)):
            users.put(self._users.key_at(i), self._users.value_at(i).to_json())
        w.put_unless_empty("users", users^.build())
        var tokens = ObjectWriter(True)
        for i in range(len(self._tokens)):
            tokens.put(self._tokens.key_at(i), self._tokens.value_at(i).to_json())
        w.put_unless_empty("tokens", tokens^.build())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self._users == other._users and self._tokens == other._tokens

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `{:?}`: the counts alone."""
        writer.write("Accounts { users: ", len(self._users), ", tokens: ", len(self._tokens), " }")
