# =============================================================================
# test_tokens.mojo -- the operator's tokens file: its rules, the secret-file rule, reload, and how a bearer is resolved.
# =============================================================================
#
# Proves that `OperatorTokens` (tokens.mojo) keeps what crates/hostkeeper-coordinator/src/tokens_tests.rs pins.
#
# Ports, under their Rust names: `the_tokens_file_names_each_token_and_holds_only_hashes`,
# `a_tokens_file_that_breaks_a_rule_is_refused_naming_the_flag`, `a_tokens_file_is_read_under_the_rule_of_a_secret_file`,
# `a_revoked_token_is_refused_without_restart` (at the token level: the names a bearer resolves to; that the operator is then
# refused is test_bearer's), `a_tokens_file_that_cannot_be_read_again_leaves_the_tokens_in_use`,
# `two_tokens_with_one_sha256_are_refused_at_start_and_on_reload`, `a_single_token_is_named_operator_and_never_read_again`,
# `a_near_miss_of_a_token_is_not_a_token`, `a_bearer_is_resolved_over_the_tokens_file_and_the_store` and
# `the_tokens_file_says_which_names_and_digests_it_holds`.
# Not here: `a_token_name_is_1_to_32_bytes_of_a_z_0_9_and_hyphen` and `no_token_may_take_a_name_the_audit_uses_for_other_actors` are
# `TokenName`'s, ported in hostkeeper_coordinator_fleet's test_caller; `every_action_is_audited_under_the_token_name` needs the legacy
# `operate` route and is test_plain_routes' and test_operator_users' (here: `a_token_names_the_operator_the_audit_records`).
# Differences: the text of a file that is not TOML (and of a shape error) is komira's parser's and this package's words, without the
# line and column frame of the Rust `toml` crate, so those refusals are asserted to start with the flag and to contain the word the Rust
# test looks for; the logger has no capture here, so the lines a reload logs are not read: `Reload` alone is asserted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat

from hostkeeper_coordinator_fleet.caller import Operator, TokenName
from hostkeeper_coordinator_fleet.releases import sha256_hex
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch

from hostkeeper_coordinator_api.tokens import Bearer, OperatorTokens, parse_tokens

comptime ALICE = "alice-token-0123456789abcdef0123456789"
comptime BOB = "bob-token-0123456789abcdef0123456789abc"
comptime ALICE2 = "alice-token-v2-0123456789abcdef012345"
comptime _FLAG = "--tokens-file: "


def _digest(token: String) -> String:
    return sha256_hex(List[UInt8](token.as_bytes()))


def _entry(name: String, sha256: String) -> String:
    return String('[[token]]\nname = "', name, '"\nsha256 = "', sha256, '"\n')


def _text(names: List[String], tokens: List[String]) -> String:
    """The file of the tokens `tokens`, each under its name, holding only their digests."""
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += "\n"
        out += _entry(names[i], _digest(tokens[i]))
    return out^


def _one(name: String, token: String) -> String:
    var names = List[String]()
    names.append(name)
    var tokens = List[String]()
    tokens.append(token)
    return _text(names, tokens)


def _two(first: String, a: String, second: String, b: String) -> String:
    var names = List[String]()
    names.append(first)
    names.append(second)
    var tokens = List[String]()
    tokens.append(a)
    tokens.append(b)
    return _text(names, tokens)


def _put(mut dir: Scratch, text: String, mode: Int = 0o600) raises -> String:
    var path = dir.write("tokens.toml", text)
    fchmodat(at_cwd(), path, mode)
    return path^


def _no_stored() -> List[Tuple[String, String]]:
    return List[Tuple[String, String]]()


def _name_of(tokens: OperatorTokens, presented: String) -> String:
    """The name the file's token `presented` has, or `<none>`: only an answer of the file counts (the Rust `name_of`)."""
    var found = tokens.name_of_among(presented, _no_stored())
    if found and found.value().kind == Bearer.FILE:
        return found.value().name.copy()
    return String("<none>")


def _refusal(text: String) -> String:
    """What `parse_tokens` of `text` refuses with, or `ok`."""
    try:
        _ = parse_tokens(text)
    except why:
        return String(why)
    return String("ok")


def _refusal_of_file(mut dir: Scratch, path: String) -> String:
    try:
        _ = OperatorTokens.from_file(path)
    except why:
        return String(why)
    return String("ok")


# Catches: a tokens file that holds a token's text, or a lookup that matches by anything but the digest.
def test_the_tokens_file_names_each_token_and_holds_only_hashes() raises:
    """Proves: ALICE is `alice` and BOB is `bob`; the empty text, `alice`, ALICE with a byte more or less, ALICE upper-cased and the digest of ALICE are none; the file holds neither token."""
    var text = _two("alice", ALICE, "bob", BOB)
    assert_equal(text.find(ALICE).or_else(-1), -1)
    assert_equal(text.find(BOB).or_else(-1), -1)
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, text))
    assert_equal(_name_of(tokens, ALICE), "alice")
    assert_equal(_name_of(tokens, BOB), "bob")
    var near = List[String]()
    near.append("")
    near.append("alice")
    near.append(String(ALICE) + "x")
    near.append(String(String(ALICE)[byte=1:]))
    near.append(String(ALICE).upper())
    near.append(_digest(ALICE))
    for i in range(len(near)):
        assert_equal(_name_of(tokens, near[i]), "<none>")
    dir.finish()


# Catches: a rule of the file that is not checked, a refusal that does not name the flag and the place, a rule checked in another
# order than the Rust (the shape before any name, a name before its digest, a name twice before a digest twice).
def test_a_tokens_file_that_breaks_a_rule_is_refused_naming_the_flag() raises:
    """Proves: every refusal of the file is exact: no token (empty and comment-only), a bad name at token 2, the reserved name `ci`, a digest of 63, `g`+63 and 64 `A`, a name twice, and the shape errors name the flag and the field."""
    var good = _digest("x")
    var other = _digest("y")
    assert_equal(_refusal(""), String(_FLAG, "it names no token"))
    assert_equal(_refusal("# nothing\n"), String(_FLAG, "it names no token"))
    assert_equal(
        _refusal(_entry("a", good) + _entry("Alice", other)),
        String(_FLAG, "token 2: a token name is 1 to 32 bytes of a-z, 0-9 and -"),
    )
    assert_equal(
        _refusal(_entry("ci", good)),
        String(
            _FLAG, "token 1: a token may not be named ci: the audit uses that name for changes that are not an operator's"
        ),
    )
    var digest_why = String(_FLAG, "token a: sha256 is not 64 lowercase hex digits")
    assert_equal(_refusal(_entry("a", String("0") * 63)), digest_why)
    assert_equal(_refusal(_entry("a", "g" + String("0") * 63)), digest_why)
    assert_equal(_refusal(_entry("a", String("A") * 64)), digest_why)
    assert_equal(_refusal(_entry("a", good) + _entry("a", other)), String(_FLAG, "the name a is used twice"))
    assert_equal(_refusal(_entry("a", good) + _entry("a", good)), String(_FLAG, "the name a is used twice"))
    var shape = _refusal('[[token]]\nname = "a"\n')
    assert_true(shape.startswith(_FLAG))
    assert_true("sha256" in shape)
    var colour = _refusal(_entry("a", good) + "colour = 1\n")
    assert_true(colour.startswith(_FLAG))
    assert_true("unknown field `colour`" in colour)
    assert_true(_refusal("not toml [").startswith(_FLAG))
    assert_equal(len(parse_tokens(_entry("a", good) + _entry("b", other))), 2)


# Catches: a tokens file read by a rule laxer than a secret file's (a mode of 0644, a symlink), a size bound off by one, and a refusal
# that shows the path.
def test_a_tokens_file_is_read_under_the_rule_of_a_secret_file() raises:
    """Proves: a 0644 file is refused `--tokens-file: its mode must be 0600 or 0400`; a missing file is refused naming the flag; 65537 bytes are `it is over 65536 bytes`; bytes ff fe are `it is not UTF-8`; a symlink to a good file is refused; a 0400 file is read; no refusal names the path."""
    var dir = Scratch()
    var loose = _put(dir, _one("alice", ALICE), 0o644)
    assert_equal(_refusal_of_file(dir, loose), String(_FLAG, "its mode must be 0600 or 0400"))
    var missing = dir.path("absent.toml")
    var missing_why = _refusal_of_file(dir, missing)
    assert_true(missing_why.startswith(_FLAG))
    assert_equal(missing_why.find(dir.dir).or_else(-1), -1)
    var long = _put(dir, String("#") * 65537)
    assert_equal(_refusal_of_file(dir, long), String(_FLAG, "it is over 65536 bytes"))
    var edge = _put(dir, String("#") * 65536)
    assert_equal(_refusal_of_file(dir, edge), String(_FLAG, "it names no token"))
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    var binary = dir.write_bytes("tokens.toml", bytes)
    fchmodat(at_cwd(), binary, 0o600)
    assert_equal(_refusal_of_file(dir, binary), String(_FLAG, "it is not UTF-8"))
    var real = _put(dir, _one("alice", ALICE))
    var link = dir.path("link.toml")
    symlinkat(real, at_cwd(), link)
    dir.remember("link.toml")
    var link_why = _refusal_of_file(dir, link)
    assert_true(link_why.startswith(_FLAG))
    assert_true(link_why != "ok")
    assert_equal(link_why.find(dir.dir).or_else(-1), -1)
    var read_only = _put(dir, _one("alice", ALICE), 0o400)
    assert_equal(_name_of(OperatorTokens.from_file(read_only), ALICE), "alice")
    fchmodat(at_cwd(), read_only, 0o600)
    dir.finish()


# Catches: a revocation that waits for a restart, or one that leaves the old token of a name usable.
def test_a_revoked_token_is_refused_without_restart() raises:
    """Proves: after the file is rewritten with only `alice` under a new token and `reload` answers APPLIED, BOB and the old ALICE are none and ALICE2 is `alice`."""
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, _two("alice", ALICE, "bob", BOB)))
    assert_equal(_name_of(tokens, ALICE), "alice")
    assert_equal(_name_of(tokens, BOB), "bob")
    _ = _put(dir, _one("alice", ALICE2))
    assert_true(tokens.reload() == Reload.APPLIED)
    assert_equal(_name_of(tokens, BOB), "<none>")
    assert_equal(_name_of(tokens, ALICE), "<none>")
    assert_equal(_name_of(tokens, ALICE2), "alice")
    dir.finish()


# Catches: a bad edit, a deleted file or a damaged file that takes every operator's token away, and a reload that does not see a good one.
def test_a_tokens_file_that_cannot_be_read_again_leaves_the_tokens_in_use() raises:
    """Proves: the same file reloads UNCHANGED, `garbage [` and a deleted file reload REJECTED with ALICE still `alice`, a file naming only BOB reloads APPLIED and then ALICE is none and BOB is `bob`."""
    var dir = Scratch()
    var path = _put(dir, _one("alice", ALICE))
    var tokens = OperatorTokens.from_file(path)
    assert_true(tokens.reload() == Reload.UNCHANGED)
    _ = _put(dir, "garbage [")
    assert_true(tokens.reload() == Reload.REJECTED)
    assert_equal(_name_of(tokens, ALICE), "alice")
    dir.delete("tokens.toml")
    assert_true(tokens.reload() == Reload.REJECTED)
    assert_equal(_name_of(tokens, ALICE), "alice")
    _ = _put(dir, _one("bob", BOB))
    assert_true(tokens.reload() == Reload.APPLIED)
    assert_equal(_name_of(tokens, ALICE), "<none>")
    assert_equal(_name_of(tokens, BOB), "bob")
    dir.finish()


# Catches: two names for one token, which would make the audit's `by` depend on the order of the file.
def test_two_tokens_with_one_sha256_are_refused_at_start_and_on_reload() raises:
    """Proves: alice and bob with the digest of ALICE are refused `tokens alice and bob have the same sha256` at start, and on reload REJECTED with both old tokens kept."""
    var shared = _entry("alice", _digest(ALICE)) + _entry("bob", _digest(ALICE))
    assert_equal(_refusal(shared), String(_FLAG, "tokens alice and bob have the same sha256"))
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, _two("alice", ALICE, "bob", BOB)))
    _ = _put(dir, shared)
    assert_true(tokens.reload() == Reload.REJECTED)
    assert_equal(_name_of(tokens, ALICE), "alice")
    assert_equal(_name_of(tokens, BOB), "bob")
    dir.finish()


# Catches: a single token with a name other than `operator`, or one that tries to read a file it has none of.
def test_a_single_token_is_named_operator_and_never_read_again() raises:
    """Proves: `single(ALICE)` names ALICE `operator` and `reload` is UNCHANGED."""
    var single = OperatorTokens.single(ALICE)
    assert_equal(_name_of(single, ALICE), "operator")
    assert_true(single.reload() == Reload.UNCHANGED)
    assert_equal(_name_of(single, BOB), "<none>")


# Catches: a prefix, a suffix, a case change, an absent bearer or another credential read as a token.
def test_a_near_miss_of_a_token_is_not_a_token() raises:
    """Proves: only ALICE exactly is `alice`; the empty text, ALICE plus a space, ALICE without its first byte, upper-case, `alice` and another credential are none."""
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, _one("alice", ALICE)))
    assert_equal(_name_of(tokens, ALICE), "alice")
    var near = List[String]()
    near.append("")
    near.append(String(ALICE) + " ")
    near.append(String(String(ALICE)[byte=1:]))
    near.append(String(ALICE).upper())
    near.append("alice")
    near.append("eyJhbGciOiJSUzI1NiJ9.e30.c2ln")
    for i in range(len(near)):
        assert_false(Bool(tokens.name_of_among(near[i], _no_stored())))
    dir.finish()


# Catches: a file token that a stored token of the same digest can shadow, a stored name that is not a token name that falls through
# to the next candidate, and a comparison that stops at the first match.
def test_a_bearer_is_resolved_over_the_tokens_file_and_the_store() raises:
    """Proves: BOB with `[("bob-bot", digest BOB)]` is stored `bob-bot`; ALICE is file `operator` whatever the store holds (also under two stored names of her digest); BOB under two stored names is the first listed; `neither` and the empty text are none; a stored name that is not a token name (`Bad Name`) is none."""
    var tokens = OperatorTokens.single(ALICE)
    var bob = List[Tuple[String, String]]()
    bob.append(Tuple[String, String]("bob-bot", _digest(BOB)))
    var found = tokens.name_of_among(BOB, bob).value().copy()
    assert_equal(found.name, "bob-bot")
    assert_true(found.kind == Bearer.STORED)
    var alice_found = tokens.name_of_among(ALICE, bob).value().copy()
    assert_equal(alice_found.name, "operator")
    assert_true(alice_found.kind == Bearer.FILE)
    var shadow = List[Tuple[String, String]]()
    shadow.append(Tuple[String, String]("zed", _digest(ALICE)))
    shadow.append(Tuple[String, String]("abe", _digest(ALICE)))
    var shadowed = tokens.name_of_among(ALICE, shadow).value().copy()
    assert_equal(shadowed.name, "operator")
    assert_true(shadowed.kind == Bearer.FILE)
    var twice = List[Tuple[String, String]]()
    twice.append(Tuple[String, String]("zed", _digest(BOB)))
    twice.append(Tuple[String, String]("abe", _digest(BOB)))
    var first = tokens.name_of_among(BOB, twice).value().copy()
    assert_equal(first.name, "zed")
    assert_true(first.kind == Bearer.STORED)
    assert_false(Bool(tokens.name_of_among("neither", bob)))
    assert_false(Bool(tokens.name_of_among("", _no_stored())))
    var bad = List[Tuple[String, String]]()
    bad.append(Tuple[String, String]("Bad Name", _digest(BOB)))
    assert_false(Bool(tokens.name_of_among(BOB, bad)))
    assert_equal(_name_of(tokens, ALICE), "operator")
    assert_equal(_name_of(tokens, BOB), "<none>")


# Catches: names in another order than the file's, a lookup of a name or digest that is wrong, and `none()` that holds something.
def test_the_tokens_file_says_which_names_and_digests_it_holds() raises:
    """Proves: the names are `bob` then `alice` (file order); `has_name` and `has_digest` are true for them and false for others; `OperatorTokens()` holds nothing."""
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, _two("bob", BOB, "alice", ALICE)))
    var names = tokens.names()
    assert_equal(len(names), 2)
    assert_equal(names[0], "bob")
    assert_equal(names[1], "alice")
    assert_true(tokens.has_name("alice"))
    assert_true(tokens.has_name("bob"))
    assert_false(tokens.has_name("carol"))
    assert_true(tokens.has_digest(_digest(ALICE)))
    assert_true(tokens.has_digest(_digest(BOB)))
    assert_false(tokens.has_digest(_digest("carol-token")))
    assert_false(tokens.has_digest(ALICE))
    var none = OperatorTokens()
    assert_equal(len(none.names()), 0)
    assert_false(none.has_name("alice"))
    assert_false(none.has_digest(_digest(ALICE)))
    assert_true(none.reload() == Reload.UNCHANGED)
    dir.finish()


# Catches: a token whose name the audit would not take: the name a token resolves to must be one `TokenName` accepts, since it is the
# `by` of every audit line the operator makes.
def test_a_token_names_the_operator_the_audit_records() raises:
    """Proves: new. The names ALICE and BOB resolve to build `Operator`s named `alice` and `bob` through `TokenName.parse`, and the single token's is `operator`."""
    var dir = Scratch()
    var tokens = OperatorTokens.from_file(_put(dir, _two("alice", ALICE, "bob", BOB)))
    var alice = Operator.named(TokenName.parse(_name_of(tokens, ALICE)))
    var bob = Operator.named(TokenName.parse(_name_of(tokens, BOB)))
    assert_equal(alice.name(), "alice")
    assert_equal(bob.name(), "bob")
    assert_false(Bool(alice.api_token()))
    assert_true(alice != bob)
    var single = OperatorTokens.single(ALICE)
    assert_equal(Operator.named(TokenName.parse(_name_of(single, ALICE))).name(), "operator")
    dir.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
