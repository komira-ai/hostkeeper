# =============================================================================
# tokens.mojo -- the operator's tokens: the file's, as digests.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/tokens.rs. `--tokens-file` is TOML, one `[[token]]` table (`name`, `sha256`) per token,
# read under the rule of a secret file and again on the tick that looks at the TLS files: a token removed from the file is refused from
# the next look and one added is accepted; a file that cannot be read again or is refused leaves the tokens in use. A bearer is hashed
# and compared with the hash of each token (and of each stored API token) in constant time by one pass over both lists, and the first
# that matches names the operator. A copy of `OperatorTokens` shares the tokens (the Rust `Arc`).
#
# Differences from the Rust:
#   * the text of a file that is not TOML, and of a shape error, is komira's parser's and this package's words (`missing field
#     `sha256``, `unknown field `colour`, expected `name` or `sha256``), without the line and column frame of the `toml` crate;
#   * a name is judged by `TokenName` of hostkeeper_coordinator_fleet.caller, and `Reload` is that of hostkeeper_coordinator_groups.prerequisites;
#   * `Bearer` holds the name as text (it is a `TokenName` already: a stored name that is none is answered with none).
# =============================================================================

from std.memory import ArcPointer

from crypto import constant_time_eq_n
from log import ArgStr, ArgU64, Field, info, warn
from sync import SpinMutex
from toml import TomlError, TomlKind, TomlValue, parse_toml

from hostkeeper_coordinator_fleet.caller import TokenName
from hostkeeper_coordinator_fleet.releases import sha256_hex
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_wire.secret import _is_utf8, read_secret

comptime LEGACY_NAME: StaticString = "operator"
"""The name `--operator-token-file` gives its one token."""
comptime FLAG: StaticString = "--tokens-file"
"""The flag that names the tokens file, which the texts of its errors name instead of its path."""
comptime MAX_FILE_BYTES: Int = 1 << 16
"""The most bytes of a tokens file."""

comptime _PREFIX = "--tokens-file: "


struct Token(Copyable, Movable):
    """One token of the file: its name, and the SHA-256 of the token as 64 lower hex digits."""

    var name: String
    var sha256: String

    def __init__(out self, name: String, sha256: String):
        self.name = name.copy()
        self.sha256 = sha256.copy()


struct TokensCell(Movable):
    """What the copies of an `OperatorTokens` share."""

    var mutex: SpinMutex
    var tokens: List[Token]
    var source: Optional[String]
    """The path the tokens were read from, read again by `reload`; none for tokens given on the command line."""

    def __init__(out self, var tokens: List[Token], var source: Optional[String]):
        self.mutex = SpinMutex()
        self.tokens = tokens^
        self.source = source^


struct TokensError(Copyable, Equatable, Movable, Writable):
    """Why the tokens file is refused. The text names the flag, never the path."""

    comptime READ = 0
    """The file cannot be read, or breaks the rule of a secret file."""
    comptime TOO_LONG = 1
    """The file is longer than `MAX_FILE_BYTES`."""
    comptime NOT_TEXT = 2
    """The file is not UTF-8."""
    comptime PARSE = 3
    """The text is not TOML of the shape."""
    comptime NAME = 4
    """The name of a token is refused."""
    comptime DIGEST = 5
    """The `sha256` of a token is not 64 lowercase hex digits."""
    comptime REPEATED = 6
    """Two tokens have the same name."""
    comptime SHARED_DIGEST = 7
    """Two tokens have the same `sha256`."""
    comptime EMPTY = 8
    """The file names no token."""

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Bearer(Copyable, Equatable, Movable):
    """Which list a bearer's token is in (`OperatorTokens.name_of_among`)."""

    comptime FILE: UInt8 = 0
    """A token of the tokens file (or `--operator-token-file`): it acts as the operator it is named for."""
    comptime STORED: UInt8 = 1
    """An API token of the store: it acts as its owner, if the owner may."""

    var kind: UInt8
    var name: String

    def __init__(out self, kind: UInt8, var name: String):
        self.kind = kind
        self.name = name^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _quoted(text: String) -> String:
    return String("`", text, "`")


def _parse_failure(text: String) -> TokensError:
    return TokensError(TokensError.PARSE, String(_PREFIX, text))


def _sorted(var keys: List[String]) -> List[String]:
    """`keys` in the order of their bytes, as the Rust's table visits them."""
    for i in range(1, len(keys)):
        var held = keys[i].copy()
        var j = i
        while j > 0 and keys[j - 1] > held:
            keys[j] = keys[j - 1].copy()
            j -= 1
        keys[j] = held^
    return keys^


def _is_lower_hex(text: String) -> Bool:
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if not ((b >= 48 and b <= 57) or (b >= 97 and b <= 102)):
            return False
    return True


struct _Raw(Copyable, Movable):
    """A `[[token]]` table as the file says it."""

    var name: String
    var sha256: String

    def __init__(out self, var name: String, var sha256: String):
        self.name = name^
        self.sha256 = sha256^


struct _Outcome(Movable):
    """What reading the shape of a document found: the tables, or the first rule they break."""

    var tokens: List[_Raw]
    var error: Optional[TokensError]

    def __init__(out self):
        self.tokens = List[_Raw]()
        self.error = Optional[TokensError]()

    def refuse(mut self, text: String):
        if not self.error:
            self.error = Optional[TokensError](_parse_failure(text))


def _shape(document: TomlValue, mut out: _Outcome) raises TomlError:
    """Reads the `[[token]]` tables of a parsed document into `out`, or the first rule of the shape they break (before any name is
    judged)."""
    var top = _sorted(document.keys())
    for i in range(len(top)):
        if top[i] != "token":
            out.refuse(String("unknown field ", _quoted(top[i]), ", expected ", _quoted("token")))
            return
    if not document.has("token"):
        return
    ref listed = document.get("token")
    if listed.kind() != TomlKind.ARRAY:
        out.refuse("invalid type: expected a sequence")
        return
    for index in range(len(listed)):
        ref entry = listed.at(index)
        if entry.kind() != TomlKind.TABLE:
            out.refuse("invalid type: expected a table")
            return
        var keys = _sorted(entry.keys())
        for k in range(len(keys)):
            if keys[k] != "name" and keys[k] != "sha256":
                out.refuse(
                    String("unknown field ", _quoted(keys[k]), ", expected ", _quoted("name"), " or ", _quoted("sha256"))
                )
                return
            if entry.get(keys[k]).kind() != TomlKind.STRING:
                out.refuse(String("invalid type: expected a string for ", _quoted(keys[k])))
                return
        if not entry.has("name"):
            out.refuse(String("missing field ", _quoted("name")))
            return
        if not entry.has("sha256"):
            out.refuse(String("missing field ", _quoted("sha256")))
            return
        out.tokens.append(_Raw(entry.get("name").as_string(), entry.get("sha256").as_string()))


def parse_tokens(text: String) raises TokensError -> List[Token]:
    """The tokens `text` names, in the file's order. Checks in the order of the Rust: the shape of the whole file, then that it names
    a token, then for each token its name, its digest, its name against the earlier ones, its digest against the earlier ones."""
    var found = _Outcome()
    try:
        var document = parse_toml(text.as_bytes())
        _shape(document, found)
    except e:
        found.refuse(e.message)
    if found.error:
        raise found.error.take()
    var raw = found.tokens.copy()
    if len(raw) == 0:
        raise TokensError(TokensError.EMPTY, String(_PREFIX, "it names no token"))
    var tokens = List[Token]()
    for n in range(len(raw)):
        var name = raw[n].name.copy()
        var rejected = Optional[String]()
        try:
            _ = TokenName.parse(name)
        except why:
            rejected = Optional[String](String(why))
        if rejected:
            raise TokensError(TokensError.NAME, String(_PREFIX, "token ", n + 1, ": ", rejected.value()))
        if not _is_lower_hex(raw[n].sha256):
            raise TokensError(TokensError.DIGEST, String(_PREFIX, "token ", name, ": sha256 is not 64 lowercase hex digits"))
        for t in range(len(tokens)):
            if tokens[t].name == name:
                raise TokensError(TokensError.REPEATED, String(_PREFIX, "the name ", name, " is used twice"))
        for t in range(len(tokens)):
            if tokens[t].sha256 == raw[n].sha256:
                raise TokensError(
                    TokensError.SHARED_DIGEST,
                    String(_PREFIX, "tokens ", tokens[t].name, " and ", name, " have the same sha256"),
                )
        tokens.append(Token(name, raw[n].sha256))
    return tokens^


def read_tokens(path: String) raises TokensError -> List[Token]:
    """The tokens of the file at `path`, read under the rule of a secret file."""
    var bytes = List[UInt8]()
    var failure = Optional[TokensError]()
    try:
        bytes = read_secret(path, String(FLAG), UInt64(MAX_FILE_BYTES))
    except why:
        failure = Optional[TokensError](TokensError(TokensError.READ, String(why)))
    if failure:
        raise failure.take()
    if len(bytes) > MAX_FILE_BYTES:
        raise TokensError(TokensError.TOO_LONG, String(_PREFIX, "it is over ", MAX_FILE_BYTES, " bytes"))
    if not _is_utf8(bytes):
        raise TokensError(TokensError.NOT_TEXT, String(_PREFIX, "it is not UTF-8"))
    return parse_tokens(String(unsafe_from_utf8=Span(bytes)))


def _same_tokens(a: List[Token], b: List[Token]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].name != b[i].name or a[i].sha256 != b[i].sha256:
            return False
    return True


def _digest(text: String) -> String:
    return sha256_hex(List[UInt8](text.as_bytes()))


def _same_hash(a: String, b: String) -> Bool:
    return constant_time_eq_n(a.as_bytes(), b.as_bytes())


struct _Found(Copyable, Movable):
    var name: String
    var file: Bool

    def __init__(out self, var name: String, file: Bool):
        self.name = name^
        self.file = file


def _hold_token(mut found: Optional[_Found], name: String, sha256: String, hash: String, file: Bool):
    """Notes the candidate when its digest is `hash` and none was found yet; the compare runs for every candidate."""
    var same = _same_hash(sha256, hash)
    if same and not found:
        found = Optional[_Found](_Found(name.copy(), file))


struct OperatorTokens(Copyable, Movable):
    """The operator's tokens, shared by the calls that check a bearer and the reload that replaces them."""

    var _cell: ArcPointer[TokensCell]

    def __init__(out self):
        """No tokens and no file (`OperatorTokens::none`: a coordinator started with an initial admin alone)."""
        self._cell = ArcPointer[TokensCell](TokensCell(List[Token](), Optional[String]()))

    def __init__(out self, var tokens: List[Token], var source: Optional[String]):
        self._cell = ArcPointer[TokensCell](TokensCell(tokens^, source^))

    @staticmethod
    def single(token: String) -> Self:
        """One token, named `LEGACY_NAME` (what `--operator-token-file` is). It is never read again."""
        var tokens = List[Token]()
        tokens.append(Token(String(LEGACY_NAME), _digest(token)))
        return Self(tokens^, Optional[String]())

    @staticmethod
    def from_file(path: String) raises TokensError -> Self:
        """The tokens of the file at `path`, which `reload` reads again. Raises the rule the file breaks."""
        return Self(read_tokens(path), Optional[String](path.copy()))

    def name_of_among(self, presented: String, stored: List[Tuple[String, String]]) -> Optional[Bearer]:
        """The token `presented`, if it is one of the tokens file's or one of `stored`, the API tokens of the store, each given as
        its name and its SHA-256: one pass over both lists, each compared in constant time. A digest the file and the store share
        answers the file's name. A winner whose name is no token name finds none."""
        var hash = _digest(presented)
        var found = Optional[_Found]()
        self._cell[].mutex.lock()
        for i in range(len(self._cell[].tokens)):
            _hold_token(found, self._cell[].tokens[i].name, self._cell[].tokens[i].sha256, hash, True)
        self._cell[].mutex.unlock()
        for i in range(len(stored)):
            _hold_token(found, stored[i][0], stored[i][1], hash, False)
        if not found:
            return Optional[Bearer]()
        var winner = found.take()
        try:
            _ = TokenName.parse(winner.name)
        except:
            return Optional[Bearer]()
        var kept = winner.name.copy()
        return Optional[Bearer](Bearer(Bearer.FILE if winner.file else Bearer.STORED, kept^))

    def names(self) -> List[String]:
        """The names of the tokens of the file in use, in the file's order."""
        var out = List[String]()
        self._cell[].mutex.lock()
        for i in range(len(self._cell[].tokens)):
            out.append(self._cell[].tokens[i].name.copy())
        self._cell[].mutex.unlock()
        return out^

    def has_name(self, name: String) -> Bool:
        """Whether the tokens file in use names a token `name`."""
        var found = False
        self._cell[].mutex.lock()
        for i in range(len(self._cell[].tokens)):
            if self._cell[].tokens[i].name == name:
                found = True
        self._cell[].mutex.unlock()
        return found

    def has_digest(self, sha256: String) -> Bool:
        """Whether the tokens file in use holds the SHA-256 `sha256`."""
        var found = False
        self._cell[].mutex.lock()
        for i in range(len(self._cell[].tokens)):
            if self._cell[].tokens[i].sha256 == sha256:
                found = True
        self._cell[].mutex.unlock()
        return found

    def reload(self) -> Reload:
        """Reads the tokens file again. Tokens that changed are in use from now on (a token that is gone is refused, one that is
        new is accepted); a file that cannot be read or is refused leaves the tokens in use and is logged as a warning."""
        var source = Optional[String]()
        self._cell[].mutex.lock()
        source = self._cell[].source.copy()
        self._cell[].mutex.unlock()
        if not source:
            return Reload.UNCHANGED
        var fresh = List[Token]()
        var failure = Optional[TokensError]()
        try:
            fresh = read_tokens(source.value())
        except e:
            failure = Optional[TokensError](e^)
        if failure:
            warn["the tokens file was not read again: the tokens in use stay", "hostkeeper_coordinator_api.tokens"](
                Field("why", ArgStr(String(failure.value())))
            )
            return Reload.REJECTED
        self._cell[].mutex.lock()
        var same = _same_tokens(self._cell[].tokens, fresh)
        var count = len(fresh)
        if not same:
            self._cell[].tokens = fresh^
        self._cell[].mutex.unlock()
        if same:
            return Reload.UNCHANGED
        info["the tokens file changed: its tokens are in use", "hostkeeper_coordinator_api.tokens"](
            Field("count", ArgU64(UInt64(count)))
        )
        return Reload.APPLIED
