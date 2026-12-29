# =============================================================================
# test_types_accounts.mojo -- the accounts: the records, the rules `Accounts`'s `new` judges, and `of_records`.
# =============================================================================
#
# Ports accounts_tests.rs and accounts_owner_tests.rs where they test what is ported: a_name_is_one_name_of_the_token_
# grammar_for_a_user_or_a_token, a_hash_that_is_not_a_phc_string_is_refused, a_token_digest_is_64_lowercase_hex_digits_and_
# belongs_to_one_token, accounts_made_with_a_token_whose_name_is_not_a_name_are_refused (all through `Accounts`'s `new`, whose
# rules `with_user` and `with_token` run), the_file_holds_exactly_the_records_below_and_reads_back (the records' JSON, the
# compact text of the accounts), a_key_this_build_does_not_know_is_skipped_and_an_optional_one_may_be_absent,
# a_file_that_breaks_a_rule_is_refused_naming_the_file_and_the_reason (through `of_records`),
# records_are_read_under_their_keys_and_refused_by_the_place_that_held_them, a_password_hash_is_not_in_the_debug_text_or_
# the_error_of_a_record, a_token_record_that_does_not_read_is_refused_naming_the_record,
# a_record_without_an_owner_reads_as_owned_by_its_maker_and_is_written_with_one.
# Not ported, because they test logic that is not ported (the mutations, `acting_owner`, the file and the `AccountStore`):
# the_last_enabled_user_cannot_be_disabled_or_deleted, an_edit_changes_the_record_and_never_the_name,
# a_change_is_durable_before_memory_holds_it_and_a_refused_one_changes_nothing,
# the_file_store_writes_a_private_file_beside_the_state_file_and_reads_it_at_start,
# a_file_that_cannot_be_written_leaves_the_accounts_as_they_were, an_edit_that_disables_the_last_enabled_user_is_refused,
# a_token_acts_as_its_owner_only_while_the_owner_is_an_enabled_user, a_token_is_added_only_for_an_owner_who_is_a_user,
# deleting_a_user_removes_the_tokens_they_own_and_no_other, a_user_made_under_a_gone_makers_name_does_not_inherit_the_old_token,
# a_record_rewritten_without_an_owner_is_owned_by_its_maker_again.
# Differences: the file's JSON is the compact text (the Rust file is pretty-printed, which is not ported); a refusal has no
# ` at line L column C`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, Record, User
from hostkeeper_coordinator_store.errors_accounts import AccountsError, MAX_HASH_BYTES, TokenNameError
from hostkeeper_coordinator_store.ordered import OrderedMap

comptime HASH = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"
comptime ADVICE = "; the coordinator does not guess which users and tokens exist, so fix or remove the file to start"


def _user(name: String) -> User:
    var u = User()
    u.name = name.copy()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1_800_000_000
    return u^


def _token(name: String, fill: String) -> ApiToken:
    var t = ApiToken()
    t.name = name.copy()
    t.sha256 = fill * 64
    t.owner = "alice"
    t.created_by = "alice"
    t.created_at = 1_800_000_100
    return t^


def _token_with(name: String, digest: String) -> ApiToken:
    var t = _token(name, "a")
    t.sha256 = digest.copy()
    return t^


def _users(*names: String) -> OrderedMap[User]:
    var out = OrderedMap[User]()
    for name in names:
        _ = out.insert(name, _user(name))
    return out^


def _at(why: String) -> String:
    """The refusal text of the records of `/srv/hk/accounts`."""
    return String("/srv/hk/accounts: ") + why + ADVICE


def _user_record(name: String, hash: String = String(HASH)) raises -> Record:
    return Record(
        name,
        parse_document(
            String('{"hash": "') + hash + '", "enabled": true, "created_by": "x", "created_at": 1}'
        ),
    )


def _token_record(name: String, digest: String) raises -> Record:
    return Record(name, parse_document(String('{"sha256": "') + digest + '", "created_by": "x", "created_at": 1}'))


def _new_refusal(var users: OrderedMap[User], var tokens: OrderedMap[ApiToken]) raises -> AccountsError:
    """The refusal of `Accounts`'s `new` (the test fails when it accepts)."""
    try:
        _ = Accounts.new(users^, tokens^)
    except e:
        return e^
    raise Error("the accounts were accepted")


def _records_refusal(users: List[Record], tokens: List[Record]) raises -> String:
    """The text of the refusal of `Accounts.of_records` at `/srv/hk/accounts` (the test fails when it accepts)."""
    try:
        _ = Accounts.of_records("/srv/hk/accounts", users, tokens)
    except e:
        assert_true(e.kind == AccountsError.INVALID)
        return String(e)
    raise Error("the records were accepted")


# Proves a user or a token is accepted only under a name of the token grammar (1 to 32 bytes of a-z, 0-9 and -) that the
# audit does not use for its own changes, and users and tokens share one namespace. Catches a user and a token that both
# answer to `alice`, so the audit's `by` means two things.
def test_a_name_is_one_name_of_the_token_grammar_for_a_user_or_a_token() raises:
    var bad_names: List[String] = ["", "Alice", "al_ice", String("a") * 33]
    for bad in bad_names:
        var refused = _new_refusal(_users(bad), OrderedMap[ApiToken]())
        assert_true(refused.kind == AccountsError.NAME)
        assert_true(refused.token_name.kind == TokenNameError.GRAMMAR)
        assert_equal(String(refused), bad + ": a token name is 1 to 32 bytes of a-z, 0-9 and -")
    var reserved_names: List[String] = ["coordinator", "ci", "mdm-nonce", "inventory", "mdm-gate"]
    for reserved in reserved_names:
        var refused = _new_refusal(_users(reserved), OrderedMap[ApiToken]())
        assert_true(refused.kind == AccountsError.NAME)
        assert_true(refused.token_name.kind == TokenNameError.RESERVED)
        assert_equal(
            String(refused),
            reserved + ": a token may not be named " + reserved
            + ": the audit uses that name for changes that are not an operator's",
        )
        var tokens = OrderedMap[ApiToken]()
        _ = tokens.insert(reserved, _token(reserved, "b"))
        assert_true(_new_refusal(_users("alice"), tokens^).kind == AccountsError.NAME)
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("alice", _token("alice", "b"))
    var taken = _new_refusal(_users("alice"), tokens^)
    assert_true(taken.kind == AccountsError.TAKEN)
    assert_equal(String(taken), "the name alice is already a user's or a token's")
    var fine = OrderedMap[ApiToken]()
    _ = fine.insert("ci-ops", _token("ci-ops", "a"))
    var accounts = Accounts.new(_users("alice", "bob-2", String("a") * 32), fine^)
    assert_equal(len(accounts.users()), 3)
    assert_equal(len(accounts.tokens()), 1)


# Proves a user record holds a PHC string and nothing else in the hash's place: text that is not `$argon2id$v=..` with its
# parameters, salt and hash (a plaintext password, another algorithm, too few parts, a character outside PHC) and a string
# over 512 bytes are refused. Catches a plaintext password written into the store.
def test_a_hash_that_is_not_a_phc_string_is_refused() raises:
    assert_equal(MAX_HASH_BYTES, 512)
    var bad: List[String] = [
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
    ]
    for hash in bad:
        var users = OrderedMap[User]()
        var user = _user("bob")
        user.hash = hash
        _ = users.insert("bob", user^)
        var refused = _new_refusal(users^, OrderedMap[ApiToken]())
        assert_true(refused.kind == AccountsError.HASH)
        assert_equal(
            String(refused), "the password hash of bob is not an Argon2id PHC string of at most 512 bytes"
        )
    # The longest hash that still reads: 512 bytes of PHC characters.
    var edge = OrderedMap[User]()
    var user = _user("bob")
    user.hash = String(HASH) + String("a") * (512 - String(HASH).byte_length())
    _ = edge.insert("bob", user^)
    _ = Accounts.new(edge^, OrderedMap[ApiToken]())


# Proves a token's digest is 64 lowercase hex digits and no two tokens share one: each other spelling (63 digits, an
# upper-case letter, a letter past `f`, none) is refused naming the token, and a second token with a taken digest is
# refused naming both, the name that sorts first first. Catches one secret that answers to two names, or a digest no
# bearer can match.
def test_a_token_digest_is_64_lowercase_hex_digits_and_belongs_to_one_token() raises:
    var bad_digests: List[String] = [String("a") * 63, String("A") * 64, String("g") * 64, String("")]
    for bad in bad_digests:
        var tokens = OrderedMap[ApiToken]()
        var token = _token("backup", "b")
        token.sha256 = bad
        _ = tokens.insert("backup", token^)
        var refused = _new_refusal(_users("alice"), tokens^)
        assert_true(refused.kind == AccountsError.DIGEST)
        assert_equal(String(refused), "the sha256 of the token backup is not 64 lowercase hex digits")
    var shared = OrderedMap[ApiToken]()
    _ = shared.insert("ci-ops", _token("ci-ops", "a"))
    _ = shared.insert("backup", _token("backup", "a"))
    var refused = _new_refusal(_users("alice"), shared^)
    assert_true(refused.kind == AccountsError.SHARED_DIGEST)
    assert_equal(String(refused), "the tokens backup and ci-ops have the same sha256")
    var apart = OrderedMap[ApiToken]()
    _ = apart.insert("ci-ops", _token("ci-ops", "a"))
    _ = apart.insert("backup", _token_with("backup", String("0123456789abcdef") * 4))
    var edge = _token("edge", "f")
    _ = apart.insert("edge", edge^)
    _ = Accounts.new(_users("alice"), apart^)


# Proves accounts made from maps are refused when a token's name, and not only a user's, is not a name of the token
# grammar, naming that name and why. Catches a token stored under `Ci Ops`, which no audit line could name.
def test_a_token_whose_name_is_not_a_name_is_refused() raises:
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("Ci Ops", _token("Ci Ops", "a"))
    var refused = _new_refusal(OrderedMap[User](), tokens^)
    assert_equal(String(refused), "Ci Ops: a token name is 1 to 32 bytes of a-z, 0-9 and -")


# Proves each record gets its name from its key and a token with no owner is owned by its maker, while a token with an
# owner keeps it, whoever made it. Catches a record that reads with an empty name, and a token made before tokens had
# owners that stops acting as its maker.
def test_new_sets_each_name_and_a_token_without_an_owner_is_its_makers() raises:
    var tokens = OrderedMap[ApiToken]()
    var devbox = _token("", "a")
    devbox.owner = ""
    devbox.created_by = "erin"
    _ = tokens.insert("devbox", devbox^)
    var robot = _token("", "b")
    robot.owner = "dana"
    robot.created_by = "erin"
    _ = tokens.insert("robot", robot^)
    var users = OrderedMap[User]()
    var unnamed = _user("")
    _ = users.insert("erin", unnamed^)
    var accounts = Accounts.new(users^, tokens^)
    assert_equal(accounts.user("erin").value().name, "erin")
    assert_equal(accounts.token("devbox").value().name, "devbox")
    assert_equal(accounts.token("devbox").value().owner, "erin")
    assert_equal(accounts.token("devbox").value().created_by, "erin")
    assert_equal(accounts.token("robot").value().owner, "dana")
    assert_equal(accounts.token("robot").value().created_by, "erin")
    assert_false(accounts.user("nobody"))
    assert_false(accounts.token("nobody"))
    assert_false(accounts.is_empty())
    assert_true(Accounts().is_empty())
    var owned = write_text(accounts.token("devbox").value().to_json())
    assert_equal(owned, String('{"sha256":"') + String("a") * 64 + '","owner":"erin","created_by":"erin","created_at":1800000100}')
    assert_true(accounts != Accounts())
    assert_true(accounts == accounts.copy())


# Proves the records are written as serde writes them and read back: a user's keys in the struct's order with the optional
# ones only when set, a token's with its owner, the accounts' compact text with the users and the tokens in name order and
# each map skipped when empty. Catches a key order that is not the struct's, an optional written as null, or an empty map
# written.
def test_the_records_are_written_exactly_and_read_back() raises:
    var user = _user("alice")
    user.last_login_at = Optional[UInt64](1_800_000_500)
    var plain = write_text(user.to_json())
    assert_equal(
        plain,
        String('{"hash":"') + HASH
        + '","enabled":true,"must_change":false,"initial_void":false,"created_by":"coordinator",'
        '"created_at":1800000000,"last_login_at":1800000500}',
    )
    var rich = _user("zed")
    rich.must_change = True
    rich.initial_expires_at = Optional[UInt64](1_800_000_900)
    rich.initial_id = Optional[String]("initial-1")
    rich.initial_void = True
    assert_equal(
        write_text(rich.to_json()),
        String('{"hash":"') + HASH
        + '","enabled":true,"must_change":true,"initial_expires_at":1800000900,"initial_id":"initial-1",'
        '"initial_void":true,"created_by":"coordinator","created_at":1800000000}',
    )
    var back = User.from_json(parse_document(write_text(rich.to_json())))
    rich.name = ""
    assert_true(back == rich)
    var users = OrderedMap[User]()
    _ = users.insert("zed", rich.copy())
    _ = users.insert("alice", user.copy())
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("ci-ops", _token("", "c"))
    var accounts = Accounts.new(users^, tokens^)
    var text = write_text(accounts.to_json())
    assert_equal(
        text,
        String('{"users":{"alice":') + plain + ',"zed":' + write_text(rich.to_json()) + '},"tokens":{"ci-ops":'
        '{"sha256":"' + String("c") * 64 + '","owner":"alice","created_by":"alice","created_at":1800000100}}}',
    )
    assert_equal(write_text(Accounts().to_json()), "{}")
    var records = parse_document(text)
    var user_records = List[Record]()
    var users_value = records.get("users")
    for i in range(users_value.num_members()):
        user_records.append(Record(users_value.key_at(i), users_value.value_at(i)))
    var token_records = List[Record]()
    var tokens_value = records.get("tokens")
    for i in range(tokens_value.num_members()):
        token_records.append(Record(tokens_value.key_at(i), tokens_value.value_at(i)))
    assert_true(Accounts.of_records("accounts", user_records, token_records) == accounts)
    assert_equal(len(accounts.users()), 2)
    assert_equal(accounts.users()[0].name, "alice")
    assert_equal(accounts.users()[1].name, "zed")
    assert_equal(accounts.tokens()[0].name, "ci-ops")


# Proves a record that has keys this build does not know is read as it knows them (a user's `mfa`, a token's `expires`),
# and one that leaves out every optional key reads with each at its default. Catches a start refused on a record a later
# release wrote, which backing out to this release would not survive.
def test_a_key_this_build_does_not_know_is_skipped_and_an_optional_one_may_be_absent() raises:
    var users = List[Record]()
    users.append(
        Record(
            "alice",
            parse_document(
                String('{"hash": "') + HASH
                + '", "enabled": false, "created_by": "x", "created_at": 5, "mfa": "totp"}'
            ),
        )
    )
    var tokens = List[Record]()
    tokens.append(
        Record(
            "ci-ops",
            parse_document(
                String('{"sha256": "') + String("d") * 64 + '", "created_by": "alice", "created_at": 6, "expires": 7}'
            ),
        )
    )
    var held = Accounts.of_records("accounts", users, tokens)
    var alice = held.user("alice").value().copy()
    assert_equal(alice.name, "alice")
    assert_equal(alice.hash, String(HASH))
    assert_false(alice.enabled)
    assert_false(alice.must_change)
    assert_false(alice.initial_expires_at)
    assert_false(alice.initial_id)
    assert_false(alice.initial_void)
    assert_equal(alice.created_by, "x")
    assert_equal(alice.created_at, UInt64(5))
    assert_false(alice.last_login_at)
    assert_equal(held.token("ci-ops").value().created_at, UInt64(6))
    assert_equal(held.token("ci-ops").value().owner, "alice")


# Proves records that break a rule are refused with the place and the reason, and the start is told what to do: a record
# that misses a key, one whose value has the wrong type (without quoting the value), a plaintext hash, a name that is not
# a name, one name for a user and a token, a digest used twice. Catches a bad record read as no users, which the next
# change would overwrite, locking everyone out without a word.
def test_records_that_break_a_rule_are_refused_naming_the_place_and_the_reason() raises:
    var digest = String("e") * 64
    var none = List[Record]()
    var one = List[Record]()
    one.append(Record("alice", parse_document('{"hash": "x"}')))
    assert_equal(
        _records_refusal(one, none), _at("the record alice: missing field `enabled`")
    )
    var typed = List[Record]()
    typed.append(
        Record(
            "alice",
            parse_document(
                '{"hash": "x", "enabled": true, "created_by": "x", "created_at": "$argon2id$secret"}'
            ),
        )
    )
    assert_equal(
        _records_refusal(typed, none),
        _at("the record alice: a field has a value of the wrong type or form"),
    )
    assert_false("secret" in _records_refusal(typed, none))
    var plain = List[Record]()
    plain.append(_user_record("alice", "hunter2"))
    assert_equal(
        _records_refusal(plain, none),
        _at("the password hash of alice is not an Argon2id PHC string of at most 512 bytes"),
    )
    var named = List[Record]()
    named.append(_user_record("Alice"))
    assert_equal(
        _records_refusal(named, none),
        _at("Alice: a token name is 1 to 32 bytes of a-z, 0-9 and -"),
    )
    var users = List[Record]()
    users.append(_user_record("alice"))
    var clash = List[Record]()
    clash.append(_token_record("alice", digest))
    assert_equal(
        _records_refusal(users, clash), _at("the name alice is already a user's or a token's")
    )
    var twice = List[Record]()
    twice.append(_token_record("a", digest))
    twice.append(_token_record("b", digest))
    assert_equal(_records_refusal(none, twice), _at("the tokens a and b have the same sha256"))
    var bad_token = List[Record]()
    bad_token.append(Record("ci-ops", parse_document('{"sha256": 7, "created_by": "x", "created_at": 1}')))
    assert_equal(
        _records_refusal(none, bad_token),
        _at("the record ci-ops: a field has a value of the wrong type or form"),
    )
    var missing_token = List[Record]()
    missing_token.append(Record("ci-ops", parse_document('{"created_by": "x", "created_at": 1}')))
    assert_equal(
        _records_refusal(none, missing_token),
        _at("the record ci-ops: missing field `sha256`"),
    )


# Proves records are read under their keys: the name of a record is its key, a later record of a name replaces an earlier
# one, and the place that held them is in a refusal. Catches a record read under the wrong key.
def test_records_are_read_under_their_keys() raises:
    var records = List[Record]()
    records.append(_user_record("alice"))
    var held = Accounts.of_records("database/accounts", records, List[Record]())
    assert_equal(held.user("alice").value().name, "alice")
    var replaced = List[Record]()
    replaced.append(_user_record("alice"))
    var changed = Record(
        "alice",
        parse_document(String('{"hash": "') + HASH + '", "enabled": false, "created_by": "y", "created_at": 2}'),
    )
    replaced.append(changed^)
    var later = Accounts.of_records("database/accounts", replaced, List[Record]())
    assert_equal(len(later.users()), 1)
    assert_equal(later.user("alice").value().created_by, "y")
    var named = List[Record]()
    named.append(_user_record("Alice"))
    var refused = False
    try:
        _ = Accounts.of_records("database/accounts", named, List[Record]())
    except e:
        refused = True
        assert_true(String(e).startswith("database/accounts: Alice: "))
    assert_true(refused)


# Proves neither the text of a user, of the accounts, nor of an error of a record shows the password hash: the user's
# prints `<redacted>`, the accounts' print counts, the token's every field. Catches a password hash in a log through an
# assert message or a startup error.
def test_a_password_hash_is_not_in_the_text_of_a_user_or_the_accounts() raises:
    var users = OrderedMap[User]()
    _ = users.insert("alice", _user("alice"))
    var held = Accounts.new(users^, OrderedMap[ApiToken]())
    var alice = held.user("alice").value().copy()
    var shown = String(alice)
    assert_false("argon2id" in shown)
    assert_true('hash: "<redacted>"' in shown)
    assert_false("argon2id" in String(held))
    assert_equal(String(held), "Accounts { users: 1, tokens: 0 }")
    assert_equal(
        shown,
        'User { name: "alice", hash: "<redacted>", enabled: true, must_change: false, initial_expires_at: None,'
        ' initial_id: None, initial_void: false, created_by: "coordinator", created_at: 1800000000,'
        " last_login_at: None }",
    )
    var more = _user("bob")
    more.initial_expires_at = Optional[UInt64](5)
    more.initial_id = Optional[String]("i\"d")
    more.last_login_at = Optional[UInt64](9)
    assert_equal(
        String(more),
        'User { name: "bob", hash: "<redacted>", enabled: true, must_change: false, initial_expires_at: Some(5),'
        ' initial_id: Some("i\\"d"), initial_void: false, created_by: "coordinator", created_at: 1800000000,'
        " last_login_at: Some(9) }",
    )
    assert_equal(
        String(_token("ci-ops", "a")),
        String('ApiToken { name: "ci-ops", sha256: "') + String("a") * 64
        + '", owner: "alice", created_by: "alice", created_at: 1800000100 }',
    )
    assert_true(alice != more)
    assert_true(_token("a", "a") != _token("a", "b"))
    assert_true(_token("a", "a") == _token("a", "a"))
    assert_true(alice == alice.copy())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
