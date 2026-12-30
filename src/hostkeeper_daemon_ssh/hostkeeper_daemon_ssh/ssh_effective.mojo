# =============================================================================
# ssh_effective.mojo -- what sshd's effective configuration says (`sshd -T -C user=...`), and the judgments the lockout-safety rule
# makes of it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_effective.rs (docs/design/ssh-through-coordinator.md section 6, rules 3 and 8).
# `sshd -T` prints one lowercase keyword and its value per line, a keyword with several values on several lines (`allowusers`,
# `port`) or one line with the values separated by spaces (`authenticationmethods`). `Effective.parse` keeps each line's words
# under its keyword. The functions here only read that: they judge, they change nothing.
#
# Deviations from the Rust:
#   * The Rust `BTreeMap`s are lists of (keyword, lines) entries here (`Effective` keeps them sorted by keyword, as the map
#     does); `==` of `Effective` and of `Settings` does not depend on the order of the entries.
#   * `Settings` is the type of the Rust `BTreeMap<&str, Vec<Vec<String>>>` that `auth_settings` returns; it has the `get` and
#     `remove` the tests and the setup need, and no more.
#   * `cert_login` raises `Failing` where the Rust returns `Result<(), Failing>`; `excluded` and `first` answer an `Optional`
#     `String` where the Rust answers an `Option<&str>`; `Failing` owns its keyword.
#   * A line is split at ASCII white space (space, tab, line feed, vertical tab, form feed, carriage return) where Rust's
#     `split_whitespace` splits at Unicode white space; sshd prints ASCII, and a keyword is lowercased by ASCII rules as in Rust.
#   * `glob` is the iterative two-pointer form of the recursive Rust one (the same answers, no recursion bounded by the text).
#   * A port is a `u16` as Rust's `str::parse::<u16>` reads it: an optional `+`, then decimal digits only, at most 65535.
# =============================================================================


def AUTH_KEYWORDS() -> List[String]:
    """The settings that decide whether an account can log in, which the daemon records before it changes anything and holds
    against what is there after (rule 3), in order."""
    return [
        "pubkeyauthentication",
        "authenticationmethods",
        "permitrootlogin",
        "allowusers",
        "allowgroups",
        "denyusers",
        "denygroups",
        "passwordauthentication",
        "kbdinteractiveauthentication",
        "usepam",
    ]


def PASSWORD_KEYWORDS() -> List[String]:
    """The two keywords the drop-in sets only when passwords are turned off (rule 5)."""
    return ["passwordauthentication", "kbdinteractiveauthentication"]


struct _Entry(Copyable, Movable):
    """A keyword and the words of each of its lines."""

    var keyword: String
    var lines: List[List[String]]

    def __init__(out self, var keyword: String, var lines: List[List[String]]):
        self.keyword = keyword^
        self.lines = lines^


def _same_entries(a: List[_Entry], b: List[_Entry]) -> Bool:
    """Whether `a` and `b` hold the same keywords with the same lines, whatever the order of the entries."""
    if len(a) != len(b):
        return False
    for entry in a:
        var found = False
        for other in b:
            if other.keyword == entry.keyword:
                if other.lines != entry.lines:
                    return False
                found = True
                break
        if not found:
            return False
    return True


def _lines_of(entries: List[_Entry], keyword: String) -> List[List[String]]:
    """The lines of `keyword`, none when it has no entry."""
    for entry in entries:
        if entry.keyword == keyword:
            return entry.lines.copy()
    return List[List[String]]()


def _write_entries(entries: List[_Entry], mut writer: Some[Writer]):
    """Writes `entries` as `keyword: [[word, ...], ...]` pieces."""
    writer.write("{")
    var first = True
    for entry in entries:
        if not first:
            writer.write(", ")
        first = False
        writer.write(entry.keyword, ": ")
        writer.write("[")
        for i in range(len(entry.lines)):
            if i > 0:
                writer.write(", ")
            writer.write("[")
            for j in range(len(entry.lines[i])):
                if j > 0:
                    writer.write(", ")
                writer.write(entry.lines[i][j])
            writer.write("]")
        writer.write("]")
    writer.write("}")


struct Settings(Copyable, Equatable, Movable, Writable):
    """The auth-relevant settings, as recorded for the comparison of rule 3: each keyword of `AUTH_KEYWORDS` with its lines (an
    unset one with none)."""

    var entries: List[_Entry]

    def __init__(out self):
        self.entries = List[_Entry]()

    def get(self, keyword: String) -> List[List[String]]:
        """The lines of `keyword`: one list of words per line; none when the keyword is not in the settings or is unset."""
        return _lines_of(self.entries, keyword)

    def remove(mut self, keyword: String):
        """Takes `keyword` out of the settings, as `BTreeMap::remove`; one that is not there is left."""
        var kept = List[_Entry]()
        for entry in self.entries:
            if entry.keyword != keyword:
                kept.append(entry.copy())
        self.entries = kept^

    def __eq__(self, other: Self) -> Bool:
        return _same_entries(self.entries, other.entries)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        _write_entries(self.entries, writer)


struct Listen(Copyable, Equatable, Movable, Writable):
    """The address and port a connection to this sshd goes to."""

    var host: String
    var port: UInt16

    def __init__(out self, host: String, port: UInt16):
        self.host = host.copy()
        self.port = port

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.port == other.port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.host, ":", Int(self.port))


struct Ours(Copyable, Movable):
    """The paths the drop-in names, which the effective configuration must carry for the certificate login to be ours."""

    var ca_keys: String
    """The CA keys file."""
    var principals: String
    """The principals file with its `%u`, as the drop-in writes it."""
    var principals_expanded: String
    """The same path with the login user in place of `%u`."""
    var revoked: String
    """The revoked keys file."""

    def __init__(out self, ca_keys: String, principals: String, principals_expanded: String, revoked: String):
        self.ca_keys = ca_keys.copy()
        self.principals = principals.copy()
        self.principals_expanded = principals_expanded.copy()
        self.revoked = revoked.copy()


struct Failing(Copyable, Equatable, Movable, Writable):
    """Why a login is not possible by certificate, as the `detail` of the report: the keyword that fails (one of the three trust
    keywords when the stock configuration shadows the drop-in's)."""

    var keyword: String

    def __init__(out self, keyword: String):
        self.keyword = keyword.copy()

    def is_shadowed(self) -> Bool:
        """Whether the failing keyword is one the drop-in sets: the stock file wins over it."""
        return (
            self.keyword == "trustedusercakeys"
            or self.keyword == "authorizedprincipalsfile"
            or self.keyword == "revokedkeys"
        )

    def __eq__(self, other: Self) -> Bool:
        return self.keyword == other.keyword

    def __ne__(self, other: Self) -> Bool:
        return self.keyword != other.keyword

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.keyword)


def _is_space(b: UInt8) -> Bool:
    """Whether `b` is ASCII white space."""
    return b == 32 or (b >= 9 and b <= 13)


def split_whitespace(line: String) -> List[String]:
    """The words of `line`, split at ASCII white space."""
    var words = List[String]()
    var bytes = line.as_bytes()
    var at = 0
    var n = len(bytes)
    while at < n:
        while at < n and _is_space(bytes[at]):
            at += 1
        if at >= n:
            break
        var start = at
        while at < n and not _is_space(bytes[at]):
            at += 1
        words.append(String(line[byte=start:at]))
    return words^


def _lower(word: String) -> String:
    """`word` with its ASCII capitals made lowercase."""
    var out = List[UInt8]()
    for b in word.as_bytes():
        if b >= 65 and b <= 90:
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def _parse_u16(text: String) -> Optional[UInt16]:
    """`text` as `str::parse::<u16>` reads it: an optional `+`, then one or more decimal digits, at most 65535."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return Optional[UInt16]()
    var value = 0
    while at < len(bytes):
        var b = bytes[at]
        if b < 48 or b > 57:
            return Optional[UInt16]()
        value = value * 10 + Int(b) - 48
        if value > 65535:
            return Optional[UInt16]()
        at += 1
    return Optional[UInt16](UInt16(value))


def _position(text: String, byte: Int, last: Bool = False) -> Int:
    """The index of the first (or `last`) occurrence of the ASCII character `byte` in `text`, -1 when there is none."""
    var bytes = text.as_bytes()
    var found = -1
    for i in range(len(bytes)):
        if Int(bytes[i]) == byte:
            found = i
            if not last:
                return found
    return found


def split_listen(value: String) -> Tuple[String, Optional[UInt16]]:
    """An address and the port a `listenaddress` value names: `host`, `host:port`, `[v6]:port`."""
    if value.startswith("["):
        var rest = String(value[byte=1:])
        var close = _position(rest, ord("]"))
        if close < 0:
            return Tuple[String, Optional[UInt16]](rest^, Optional[UInt16]())
        var host = String(rest[byte=:close])
        var tail = String(rest[byte = close + 1 :])
        var port = Optional[UInt16]()
        if tail.startswith(":"):
            port = _parse_u16(String(tail[byte=1:]))
        return Tuple[String, Optional[UInt16]](host^, port^)
    var colon = _position(value, ord(":"), True)
    if colon >= 0:
        var host = String(value[byte=:colon])
        if _position(host, ord(":")) < 0:
            return Tuple[String, Optional[UInt16]](host^, _parse_u16(String(value[byte = colon + 1 :])))
    return Tuple[String, Optional[UInt16]](value.copy(), Optional[UInt16]())


def glob(pattern: Span[UInt8, _], text: Span[UInt8, _]) -> Bool:
    """`*` and `?` matching of `text` against `pattern`."""
    var p = 0
    var t = 0
    var star = -1
    var mark = 0
    while t < len(text):
        if p < len(pattern) and pattern[p] == UInt8(ord("*")):
            star = p
            mark = t
            p += 1
        elif p < len(pattern) and (pattern[p] == UInt8(ord("?")) or pattern[p] == text[t]):
            p += 1
            t += 1
        elif star >= 0:
            p = star + 1
            mark += 1
            t = mark
        else:
            return False
    while p < len(pattern) and pattern[p] == UInt8(ord("*")):
        p += 1
    return p == len(pattern)


def matches_name(pattern: String, subject: String) -> Bool:
    """Whether the AllowUsers-style `pattern` names `subject`: `*` and `?` match, and a `user@host` pattern names the user part
    (the address part cannot be judged, so such a pattern is taken as naming the user)."""
    var at = _position(pattern, ord("@"))
    var user = pattern.copy()
    if at >= 0:
        user = String(pattern[byte=:at])
    return glob(user.as_bytes(), subject.as_bytes())


struct Effective(Copyable, Equatable, Movable):
    """What sshd would do for one login, as `sshd -T` printed it."""

    var lines: List[_Entry]
    """The keywords in byte order, each with the words of its lines."""

    def __init__(out self):
        self.lines = List[_Entry]()

    @staticmethod
    def parse(text: String) -> Self:
        """The effective configuration `text` says; a line with a keyword and no value is kept with no words."""
        var out = Self()
        for raw in text.split("\n"):
            var words = split_whitespace(String(raw))
            if len(words) == 0:
                continue
            var keyword = _lower(words[0])
            var rest = List[String]()
            for i in range(1, len(words)):
                rest.append(words[i].copy())
            var at = 0
            while at < len(out.lines) and out.lines[at].keyword < keyword:
                at += 1
            if at < len(out.lines) and out.lines[at].keyword == keyword:
                out.lines[at].lines.append(rest^)
            else:
                var fresh = List[List[String]]()
                fresh.append(rest^)
                out.lines.insert(at, _Entry(keyword^, fresh^))
        return out^

    def words(self, keyword: String) -> List[String]:
        """Every value word of `keyword`, over all its lines, in order."""
        var out = List[String]()
        for line in _lines_of(self.lines, keyword):
            for word in line:
                out.append(word.copy())
        return out^

    def first(self, keyword: String) -> Optional[String]:
        """The first word of `keyword`, if it has one."""
        var words = self.words(keyword)
        if len(words) == 0:
            return Optional[String]()
        return Optional[String](words[0].copy())

    def auth_settings(self) -> Settings:
        """The auth-relevant settings, as recorded for the comparison of rule 3."""
        var out = Settings()
        for keyword in AUTH_KEYWORDS():
            out.entries.append(_Entry(keyword.copy(), _lines_of(self.lines, keyword)))
        return out^

    def listening(self) -> Listen:
        """The address and port a connection to this sshd goes to: the first `listenaddress` (an address that is every address
        is read as the loopback), else the first `port` on the loopback, else 22."""
        var port = UInt16(22)
        var named = self.first("port")
        if named:
            var parsed = _parse_u16(named.value())
            if parsed:
                port = parsed.value()
        var listen = self.first("listenaddress")
        if not listen:
            return Listen("127.0.0.1", port)
        var split = split_listen(listen.value())
        var host = split[0].copy()
        if host == "0.0.0.0" or host == "":
            host = "127.0.0.1"
        elif host == "::":
            host = "::1"
        var chosen = split[1].copy()
        return Listen(host, chosen.value() if chosen else port)

    def _names(self, keyword: String, subject: String) -> Bool:
        """Whether a pattern of `keyword` names `subject`."""
        for pattern in self.words(keyword):
            if matches_name(pattern, subject):
                return True
        return False

    def _in_group(self, keyword: String, groups: List[String]) -> Bool:
        """Whether a pattern of `keyword` names one of `groups`."""
        for group in groups:
            if self._names(keyword, group):
                return True
        return False

    def excluded(self, user: String, groups: List[String]) -> Optional[String]:
        """The first keyword of the allow and deny lists that keeps `user`, a member of `groups`, from logging in; none when the
        lists let the user in."""
        if self._names("denyusers", user):
            return Optional[String]("denyusers")
        if len(self.words("allowusers")) > 0 and not self._names("allowusers", user):
            return Optional[String]("allowusers")
        if self._in_group("denygroups", groups):
            return Optional[String]("denygroups")
        if len(self.words("allowgroups")) > 0 and not self._in_group("allowgroups", groups):
            return Optional[String]("allowgroups")
        return Optional[String]()

    def _carried(self, keyword: String, first: String, second: String) raises Failing:
        """Fails with `keyword` unless it has exactly one word, `first` or `second`."""
        var words = self.words(keyword)
        if len(words) == 1 and (words[0] == first or words[0] == second):
            return
        raise Failing(keyword)

    def cert_login(self, user: String, ours: Optional[Ours]) raises Failing:
        """Whether a certificate alone logs `user` in under this configuration (rule 3's first set), the failing keyword if not;
        and with `ours`, whether the trust files are the drop-in's.

        Raises:
            The keyword that fails.
        """
        var pubkey = self.first("pubkeyauthentication")
        if not pubkey or pubkey.value() != "yes":
            raise Failing("pubkeyauthentication")
        var methods = self.words("authenticationmethods")
        if len(methods) > 0:
            var any_method = False
            for method in methods:
                if method == "any" or method == "publickey":
                    any_method = True
            if not any_method:
                raise Failing("authenticationmethods")
        if user == "root":
            var root = self.first("permitrootlogin")
            if not root or not (
                root.value() == "yes" or root.value() == "prohibit-password" or root.value() == "without-password"
            ):
                raise Failing("permitrootlogin")
        if ours:
            var paths = ours.value().copy()
            self._carried("trustedusercakeys", paths.ca_keys, paths.ca_keys)
            self._carried("authorizedprincipalsfile", paths.principals, paths.principals_expanded)
            self._carried("revokedkeys", paths.revoked, paths.revoked)

    def __eq__(self, other: Self) -> Bool:
        return _same_entries(self.lines, other.lines)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
