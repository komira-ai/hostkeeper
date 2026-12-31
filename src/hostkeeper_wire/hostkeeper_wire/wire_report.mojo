# =============================================================================
# wire_report.mojo -- the optional facts a heartbeat carries, and the names and
# bounds the wire's other modules share.
# =============================================================================
#
# The port of the types of crates/hostkeeper-wire/src/wire_report.rs, and of the
# shared helpers of crates/hostkeeper-wire/src/wire.rs (`cut_marked`, the detail
# and log-tail readers, `is_service_name`, `is_drift_version`, the service
# constants).
#
# Every type here is read strictly, and every field that uses one is optional on
# the wire, so the heartbeat reader can drop a field that is bad. A field the
# Rust crate reads with `lenient` is read by `lenient_token`, `lenient_u64` or
# the `from_json` of its struct, with `strict = False` (serde reading a
# `serde_json::Value` keeps the last of a key named twice); a duplicate key of
# the field itself is still refused when the outer read is strict.
# =============================================================================

from json import JsonValue

from hostkeeper_wire._json_read import (
    WireError,
    expect_object,
    invalid_type,
    member,
    read_string,
    read_u32,
    read_u64,
    required,
    struct_object,
    unknown_variant,
    variant_name,
)
from hostkeeper_wire.version import Version

comptime MAX_TOKEN: Int = 64
"""The most bytes of a `Token`."""
comptime MAX_FEATURES: Int = 32
"""The most feature names an agent announces, and a reply names. A reader of an earlier release took at most
`MAX_FEATURES_BEFORE_SSH`, and one before that at most 8, each dropping a longer list whole."""
comptime MAX_FEATURES_BEFORE_SSH: Int = 16
"""The most feature names a coordinator of a release before `ssh-v1` reads; it drops a longer list whole."""
comptime MAX_FEATURE_NAME: Int = 32
"""The most bytes of a feature name."""
comptime MAX_STEP_SECS: Int = 8
"""The most steps whose duration a beat reports."""
comptime MAX_STEP_NAME: Int = 16
"""The most bytes of a `StepName`."""
comptime MAX_ORDER_ID: Int = 64
"""The most bytes of an `OrderId`."""
comptime ORDER_FEATURE: StaticString = "order-v1"
"""The feature an agent announces to say it reads the order terms of an update answer and that its heartbeat's top
level is the agent itself, never the legacy service."""
comptime VERDICT_ACKS_FEATURE: StaticString = "verdict-acks-v1"
"""The feature an agent announces to be acknowledged its verdicts."""
comptime MAX_LOG_TAIL_LINES: Int = 20
"""The most lines of a log tail a reader keeps."""
comptime MAX_LOG_TAIL_LINE: Int = 200
"""The most bytes of a line of a log tail a reader keeps."""
comptime MAX_DETAIL_BYTES: Int = 256
"""The most bytes of a detail a reader keeps."""
comptime CUT_MARK: StaticString = "…"
"""The mark a text cut to its bound ends with (`cut_marked`): one character, three bytes."""
comptime MAX_SERVICE_NAME: Int = 64
"""The most bytes of a service name."""
comptime MAX_SERVICES: Int = 16
"""The most services a heartbeat lists, and a services file defines."""
comptime MAX_DRIFT_VERSION: Int = 128
"""The most bytes of a version in a drift report."""

comptime _PACKAGE_DIGEST_LEN: Int = 64
comptime _TOKEN_REFUSAL: StaticString = "not a token: [a-z0-9_], 1 to 64 bytes"
comptime _ORDER_ID_REFUSAL: StaticString = "not an order id: [A-Za-z0-9._-], 1 to 64 bytes"
comptime _DIGEST_REFUSAL: StaticString = "not a package digest: 64 lowercase hex characters"
comptime _STEP_NAME_REFUSAL: StaticString = "not a step name: [a-z0-9_], 1 to 16 bytes"


# --- Byte classes and cutting ---


def _is_lower(byte: Int) -> Bool:
    return byte >= 97 and byte <= 122


def _is_digit(byte: Int) -> Bool:
    return byte >= 48 and byte <= 57


def _is_alnum(byte: Int) -> Bool:
    return _is_lower(byte) or _is_digit(byte) or (byte >= 65 and byte <= 90)


def _is_word(text: String, max: Int) -> Bool:
    """Whether `text` is 1 to `max` bytes of lowercase letters, digits and `_`."""
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > max:
        return False
    for i in range(count):
        var byte = Int(bytes[i])
        if not (_is_lower(byte) or _is_digit(byte) or byte == 95):
            return False
    return True


def cut_text(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes, at a character boundary."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    if end > max:
        end = max
    # A byte of the form 10xxxxxx continues a character: the cut falls before the character it belongs to.
    while end > 0 and end < len(bytes) and (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end])


def cut_marked(text: String, max: Int) -> String:
    """`text` as it is when it is at most `max` bytes; else cut at a character boundary to leave room for `CUT_MARK`,
    which it then ends with, at most `max` bytes in all, so that a reader can tell a cut text from a whole one. A `max`
    smaller than the mark keeps nothing of a longer text.
    """
    if text.byte_length() <= max:
        return text.copy()
    if max < CUT_MARK.byte_length():
        return String()
    return cut_text(text, max - CUT_MARK.byte_length()) + String(CUT_MARK)


def is_service_name(name: String) -> Bool:
    """Whether `name` is a service name: lowercase letters, digits and `-`, not empty, and at most `MAX_SERVICE_NAME`
    bytes.
    """
    var bytes = name.as_bytes()
    var count = len(bytes)
    if count == 0 or count > MAX_SERVICE_NAME:
        return False
    for i in range(count):
        var byte = Int(bytes[i])
        if not (_is_lower(byte) or _is_digit(byte) or byte == 45):
            return False
    return True


def is_drift_version(text: String) -> Bool:
    """Whether `text` may be a version in a drift report: 1 to `MAX_DRIFT_VERSION` bytes of `[A-Za-z0-9.+~:_-]`, the
    characters of a package version.
    """
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_DRIFT_VERSION:
        return False
    for i in range(count):
        var byte = Int(bytes[i])
        # `.`, `+`, `~`, `:`, `_` and `-`.
        var extra = byte == 46 or byte == 43 or byte == 126 or byte == 58 or byte == 95 or byte == 45
        if not (_is_alnum(byte) or extra):
            return False
    return True


def is_feature_name(name: String) -> Bool:
    """Whether `name` is a feature name: lowercase letters, digits and `-`, 1 to `MAX_FEATURE_NAME` bytes."""
    var bytes = name.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_FEATURE_NAME:
        return False
    for i in range(count):
        var byte = Int(bytes[i])
        if not (_is_lower(byte) or _is_digit(byte) or byte == 45):
            return False
    return True


# --- Writing helpers, shared by the modules that write JSON ---


def put_member(mut obj: JsonValue, key: String, var value: JsonValue):
    """Appends the member `key` to `obj`, an object from `empty_object()` (komira refuses only a non-object)."""
    try:
        obj.set_member(key.copy(), value^)
    except:
        pass


def put_element(mut array: JsonValue, var value: JsonValue):
    """Appends `value` to `array`, an array from `empty_array()` (komira refuses only a non-array)."""
    try:
        array.push(value^)
    except:
        pass


# --- Reading lists and details ---


def read_string_list(value: JsonValue) raises WireError -> List[String]:
    """`value` as a `Vec<String>`: an array of strings (else serde's `invalid type`)."""
    if not value.is_array():
        raise invalid_type(value, "a sequence")
    var out = List[String]()
    for i in range(value.array_len()):
        var element = JsonValue()
        try:
            element = value.element_at(i)
        except:
            continue
        out.append(read_string(element))
    return out^


def check_features(names: List[String]) raises WireError:
    """A list of feature names: at most `MAX_FEATURES`, each a name, none twice."""
    if len(names) > MAX_FEATURES:
        raise WireError("too many features")
    for i in range(len(names)):
        if not is_feature_name(names[i]):
            raise WireError("not a feature name")
        for j in range(i):
            if names[j] == names[i]:
                raise WireError("a feature is listed twice")


def read_features(value: Optional[JsonValue], strict: Bool) raises WireError -> List[String]:
    """A list of feature names as a heartbeat reads it: absent or `null` is empty, else an array of strings that
    `check_features` accepts.
    """
    if not value or value.value().is_null():
        return List[String]()
    var names = read_string_list(value.value())
    check_features(names)
    return names^


def read_detail(value: Optional[JsonValue]) -> Optional[String]:
    """A detail as a verdict reads it: a string cut to `MAX_DETAIL_BYTES` with the mark (`cut_marked`), and none for
    anything else, or when absent.
    """
    if not value or not value.value().is_string():
        return Optional[String]()
    return Optional[String](cut_marked(value.value().text, MAX_DETAIL_BYTES))


def read_log_tail(value: Optional[JsonValue]) -> List[String]:
    """A log tail as a verdict reads it: its last `MAX_LOG_TAIL_LINES` lines, each cut to `MAX_LOG_TAIL_LINE` with the
    mark, and empty for anything but a list of strings.
    """
    var lines = List[String]()
    if not value:
        return lines^
    try:
        lines = read_string_list(value.value())
    except:
        return List[String]()
    var skip = 0
    if len(lines) > MAX_LOG_TAIL_LINES:
        skip = len(lines) - MAX_LOG_TAIL_LINES
    var out = List[String]()
    for i in range(skip, len(lines)):
        out.append(cut_marked(lines[i], MAX_LOG_TAIL_LINE))
    return out^


# --- The newtypes of strings ---


struct Token(Copyable, Equatable, Movable, Writable):
    """A machine-readable word: lowercase letters, digits and `_`, 1 to `MAX_TOKEN` bytes (`drain_bound`, `cutover`).
    `parse` and `from_json` are the checked ways to make one; the keyword-only initializer is theirs alone.
    """

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the grammar."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as a token, if it is one."""
        if not _is_word(text, MAX_TOKEN):
            return Optional[Self]()
        return Optional[Self](Self(_checked=text))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The token a JSON string names; else serde's refusal of a value that is not a string, or the text of a
        string that is no token."""
        var parsed = Self.parse(read_string(value))
        if not parsed:
            raise WireError(String(_TOKEN_REFUSAL))
        return parsed.take()

    def to_json(self) -> JsonValue:
        """The token as a JSON string."""
        return JsonValue.from_string(self._text.copy())

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct OrderId(Copyable, Equatable, Movable, Writable):
    """The id of the order a verdict ends, as the coordinator named it: 1 to `MAX_ORDER_ID` bytes of ASCII letters,
    digits, `.`, `_` and `-`. The coordinator counts a verdict once per host, order id and try.
    """

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the grammar."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as an order id, if it is one."""
        var bytes = text.as_bytes()
        var count = len(bytes)
        if count < 1 or count > MAX_ORDER_ID:
            return Optional[Self]()
        for i in range(count):
            var byte = Int(bytes[i])
            if not (_is_alnum(byte) or byte == 46 or byte == 95 or byte == 45):
                return Optional[Self]()
        return Optional[Self](Self(_checked=text))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The order id a JSON string names; else serde's refusal of a value that is not a string, or the text of a
        string that is no order id."""
        var parsed = Self.parse(read_string(value))
        if not parsed:
            raise WireError(String(_ORDER_ID_REFUSAL))
        return parsed.take()

    def to_json(self) -> JsonValue:
        """The order id as a JSON string."""
        return JsonValue.from_string(self._text.copy())

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct PackageDigest(Copyable, Equatable, Movable, Writable):
    """The SHA-256 of a package, as 64 lowercase hex characters."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the grammar."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as a package digest, if it is one."""
        var bytes = text.as_bytes()
        if len(bytes) != _PACKAGE_DIGEST_LEN:
            return Optional[Self]()
        for i in range(len(bytes)):
            var byte = Int(bytes[i])
            if not (_is_digit(byte) or (byte >= 97 and byte <= 102)):
                return Optional[Self]()
        return Optional[Self](Self(_checked=text))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The digest a JSON string names; else serde's refusal of a value that is not a string, or the text of a
        string that is no package digest."""
        var parsed = Self.parse(read_string(value))
        if not parsed:
            raise WireError(String(_DIGEST_REFUSAL))
        return parsed.take()

    def to_json(self) -> JsonValue:
        """The digest as a JSON string."""
        return JsonValue.from_string(self._text.copy())

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct StepName(Copyable, Equatable, Movable, Writable):
    """The name of an update step (`prepare`, `cutover`): a `Token` of at most `MAX_STEP_NAME` bytes, so a beat that
    reports every step stays small.
    """

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the grammar."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as a step name, if it is one."""
        if not _is_word(text, MAX_STEP_NAME):
            return Optional[Self]()
        return Optional[Self](Self(_checked=text))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The step name a JSON string names; else serde's refusal of a value that is not a string, or the text of a
        string that is no step name."""
        var parsed = Self.parse(read_string(value))
        if not parsed:
            raise WireError(String(_STEP_NAME_REFUSAL))
        return parsed.take()

    def to_json(self) -> JsonValue:
        """The step name as a JSON string."""
        return JsonValue.from_string(self._text.copy())

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


def lenient_token(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[Token]:
    """The member `key` of `obj` as a `Token`: none when absent or not one (serde's `lenient`). A key named twice is
    still refused when `strict`, as serde refuses it before it reads the value."""
    var found = member(obj, key, strict)
    if not found:
        return Optional[Token]()
    try:
        return Optional[Token](Token.from_json(found.value(), False))
    except:
        return Optional[Token]()


def lenient_u64(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[UInt64]:
    """The member `key` of `obj` as a `u64`: none when it is absent or is not one (serde's `lenient`)."""
    var found = member(obj, key, strict)
    if not found:
        return Optional[UInt64]()
    try:
        return Optional[UInt64](read_u64(found.value()))
    except:
        return Optional[UInt64]()


def _index_of(names: List[String], text: String) -> Int:
    """The index of `text` in `names`, -1 when it is not there."""
    for i in range(len(names)):
        if names[i] == text:
            return i
    return -1


def _variant_index(value: JsonValue, names: List[String]) raises WireError -> Int:
    """The index in `names` of the variant a JSON string names, or an object of that name alone whose value is `null`
    (`variant_name`); else the refusal serde writes."""
    var text = variant_name(value)
    var at = _index_of(names, text)
    if at < 0:
        raise unknown_variant(text, names)
    return at


@fieldwise_init
struct Class(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whom a failure is blamed on; it decides whether the fleet rolls back. Written `release` or `environment`."""

    var _index: Int

    comptime RELEASE = Class(0)
    """The new version is wrong."""
    comptime ENVIRONMENT = Class(1)
    """Something remote or shared failed; the release may be fine."""

    @staticmethod
    def _names() -> List[String]:
        var names = List[String]()
        names.append("release")
        names.append("environment")
        return names^

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The class `as_str` names `text` for; none for any other text."""
        var at = _index_of(Self._names(), text)
        if at < 0:
            return Optional[Self]()
        return Optional[Self](Self(at))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The class a JSON string names; else the refusal serde writes."""
        return Self(_variant_index(value, Self._names()))

    def to_json(self) -> JsonValue:
        """The class as a JSON string."""
        return JsonValue.from_string(String(self.as_str()))

    def as_str(self) -> StaticString:
        """The name on the wire."""
        if self._index == 0:
            return "release"
        return "environment"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Phase(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where in the update a failure happened. Written `before_commit`, `gate_release`, `gate_environment`,
    `after_commit` or `halt`.
    """

    var _index: Int

    comptime BEFORE_COMMIT = Phase(0)
    """Before the hook's commit point: nothing irreversible happened."""
    comptime GATE_RELEASE = Phase(1)
    """`verify` failed before the commit; the hook's class is `release`."""
    comptime GATE_ENVIRONMENT = Phase(2)
    """`verify` failed before the commit; the hook's class is `environment`."""
    comptime AFTER_COMMIT = Phase(3)
    """After the commit, any other failure."""
    comptime HALT = Phase(4)
    """A check whose failure no version can repair."""

    @staticmethod
    def _names() -> List[String]:
        var names = List[String]()
        names.append("before_commit")
        names.append("gate_release")
        names.append("gate_environment")
        names.append("after_commit")
        names.append("halt")
        return names^

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The phase `as_str` names `text` for; none for any other text."""
        var at = _index_of(Self._names(), text)
        if at < 0:
            return Optional[Self]()
        return Optional[Self](Self(at))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The phase a JSON string names; else the refusal serde writes."""
        return Self(_variant_index(value, Self._names()))

    def to_json(self) -> JsonValue:
        """The phase as a JSON string."""
        return JsonValue.from_string(String(self.as_str()))

    def as_str(self) -> StaticString:
        """The name on the wire."""
        if self._index == 0:
            return "before_commit"
        if self._index == 1:
            return "gate_release"
        if self._index == 2:
            return "gate_environment"
        if self._index == 3:
            return "after_commit"
        return "halt"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct CommitState(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether the update in flight has passed the hook's commit point. Written `uncommitted` or `committed`."""

    var _index: Int

    comptime UNCOMMITTED = CommitState(0)
    """It can still be undone."""
    comptime COMMITTED = CommitState(1)
    """It cannot."""

    @staticmethod
    def _names() -> List[String]:
        var names = List[String]()
        names.append("uncommitted")
        names.append("committed")
        return names^

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The state `as_str` names `text` for; none for any other text."""
        var at = _index_of(Self._names(), text)
        if at < 0:
            return Optional[Self]()
        return Optional[Self](Self(at))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises WireError -> Self:
        """The state a JSON string names; else the refusal serde writes."""
        return Self(_variant_index(value, Self._names()))

    def to_json(self) -> JsonValue:
        """The state as a JSON string."""
        return JsonValue.from_string(String(self.as_str()))

    def as_str(self) -> StaticString:
        """The name on the wire."""
        if self._index == 0:
            return "uncommitted"
        return "committed"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct StepDeferrals(Copyable, Equatable, Movable):
    """How the `verify` of a running update has deferred in its verify window: how many runs deferred, what the last
    one said, and since when."""

    var count: UInt32
    """How many runs of `verify` deferred."""
    var reason: Optional[Token]
    """The reason the last of them gave; none when it gave none, and read as none when it is no token."""
    var detail: Optional[String]
    """The detail the last of them gave, cut as a verdict's detail is; none when it gave none, and read as none when
    it is not text."""
    var since_unix: Optional[UInt64]
    """When the first of them ended, in unix seconds by the host's clock; none when the host cannot tell, and read as
    none when it is not a whole number."""

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `count` is required; `reason`, `detail` and `since_unix` are none when absent or
        not what they should be."""
        var value = struct_object(raw, "struct StepDeferrals", "count reason? detail? since_unix?", strict)
        var count = read_u32(required(value, "count", strict))
        var reason = lenient_token(value, "reason", strict)
        var detail = read_detail(member(value, "detail", strict))
        var since_unix = lenient_u64(value, "since_unix", strict)
        return Self(count, reason^, detail^, since_unix^)

    def to_json(self) -> JsonValue:
        """The object, with `reason`, `detail` and `since_unix` only when there."""
        var obj = JsonValue.empty_object()
        put_member(obj, "count", JsonValue.from_u64(UInt64(self.count)))
        if self.reason:
            put_member(obj, "reason", self.reason.value().to_json())
        if self.detail:
            put_member(obj, "detail", JsonValue.from_string(self.detail.value().copy()))
        if self.since_unix:
            put_member(obj, "since_unix", JsonValue.from_u64(self.since_unix.value()))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.count == other.count
            and self.reason == other.reason
            and self.detail == other.detail
            and self.since_unix == other.since_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct StepRun(Copyable, Equatable, Movable):
    """The step an update is in, and which try of it this is."""

    var name: StepName
    """The step's name."""
    var attempt: UInt32
    """The try, from 1."""
    var deferrals: Optional[StepDeferrals]
    """What the host waits for while the step is `verify` and it has deferred in the update's verify window. Absent
    from an agent that predates it, and read as none when it is not one."""

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `name` and `attempt` are required; `deferrals` is none when absent or bad."""
        var value = struct_object(raw, "struct StepRun", "name attempt deferrals?", strict)
        var name = StepName.from_json(required(value, "name", strict), strict)
        var attempt = read_u32(required(value, "attempt", strict))
        var deferrals = Optional[StepDeferrals]()
        var found = member(value, "deferrals", strict)
        if found:
            try:
                deferrals = Optional[StepDeferrals](StepDeferrals.from_json(found.value(), False))
            except:
                deferrals = Optional[StepDeferrals]()
        return Self(name^, attempt, deferrals^)

    def to_json(self) -> JsonValue:
        """The object, with `deferrals` only when there."""
        var obj = JsonValue.empty_object()
        put_member(obj, "name", self.name.to_json())
        put_member(obj, "attempt", JsonValue.from_u64(UInt64(self.attempt)))
        if self.deferrals:
            put_member(obj, "deferrals", self.deferrals.value().to_json())
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.attempt == other.attempt and self.deferrals == other.deferrals

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct DeferredReport(Copyable, Equatable, Movable):
    """An update the host declined for a reason about its moment, not the release."""

    var target: Version
    """The version it did not take."""
    var reason: Token
    """Why."""
    var retry_after_secs: UInt64
    """When the coordinator may order it again."""

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form; all three fields are required."""
        var value = struct_object(raw, "struct DeferredReport", "target reason retry_after_secs", strict)
        var target = Version.from_json(required(value, "target", strict), strict)
        var reason = Token.from_json(required(value, "reason", strict), strict)
        var retry_after_secs = read_u64(required(value, "retry_after_secs", strict))
        return Self(target^, reason^, retry_after_secs)

    def to_json(self) -> JsonValue:
        """The object."""
        var obj = JsonValue.empty_object()
        put_member(obj, "target", self.target.to_json())
        put_member(obj, "reason", self.reason.to_json())
        put_member(obj, "retry_after_secs", JsonValue.from_u64(self.retry_after_secs))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.target == other.target
            and self.reason == other.reason
            and self.retry_after_secs == other.retry_after_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct LocalHalt(Copyable, Equatable, Movable):
    """A halt the host holds of a service of its own: the service's step record ended in a halt, and the host refuses
    every order of it (`halted`) until a halt generation above `generation` comes."""

    var reason: Optional[Token]
    """The halt's reason; none when it has none, and read as none when it is no token."""
    var generation: UInt64
    """The halt generation the host holds; 0 when it holds none."""
    var age_secs: Optional[UInt64]
    """Seconds since the host last wrote that generation; none when it has none written."""

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `generation` is required; `reason` and `age_secs` are none when absent or bad."""
        var value = struct_object(raw, "struct LocalHalt", "reason? generation age_secs?", strict)
        var reason = lenient_token(value, "reason", strict)
        var generation = read_u64(required(value, "generation", strict))
        var age_secs = lenient_u64(value, "age_secs", strict)
        return Self(reason^, generation, age_secs^)

    def to_json(self) -> JsonValue:
        """The object, with `reason` and `age_secs` only when there."""
        var obj = JsonValue.empty_object()
        if self.reason:
            put_member(obj, "reason", self.reason.value().to_json())
        put_member(obj, "generation", JsonValue.from_u64(self.generation))
        if self.age_secs:
            put_member(obj, "age_secs", JsonValue.from_u64(self.age_secs.value()))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.reason == other.reason
            and self.generation == other.generation
            and self.age_secs == other.age_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct StepSecs(Copyable, Equatable, Movable, Sized):
    """The seconds each step of an update took: Rust's `BTreeMap<StepName, u64>`, a pair of lists ordered by the
    bytes of the name. A beat reports at most `MAX_STEP_SECS` of them."""

    var _names: List[StepName]
    var _secs: List[UInt64]

    def __init__(out self):
        """No steps."""
        self._names = List[StepName]()
        self._secs = List[UInt64]()

    @staticmethod
    def from_json(value: Optional[JsonValue], strict: Bool) raises WireError -> Self:
        """Reads the step durations of a beat: absent or `null` is empty; else an object of step names to `u64`, the
        last value of a name given twice, and at most `MAX_STEP_SECS` steps (`too many steps`)."""
        var out = Self()
        if not value or value.value().is_null():
            return out^
        var obj = value.value().copy()
        expect_object(obj, "a map")
        for i in range(obj.num_members()):
            var key = String()
            var item = JsonValue()
            try:
                key = obj.key_at(i)
                item = obj.value_at(i)
            except:
                continue
            var parsed = StepName.parse(key)
            if not parsed:
                raise WireError(String(_STEP_NAME_REFUSAL))
            out.insert(parsed.take(), read_u64(item))
        if len(out) > MAX_STEP_SECS:
            raise WireError("too many steps")
        return out^

    def insert(mut self, name: StepName, secs: UInt64):
        """Sets the seconds of `name`, replacing a present one and keeping the names in order."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                self._secs[i] = secs
                return
            if name < self._names[i]:
                self._names.insert(i, name.copy())
                self._secs.insert(i, secs)
                return
        self._names.append(name.copy())
        self._secs.append(secs)

    def get(self, name: StepName) -> Optional[UInt64]:
        """The seconds of `name`, none when it has none."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                return Optional[UInt64](self._secs[i])
        return Optional[UInt64]()

    def __len__(self) -> Int:
        return len(self._names)

    def is_empty(self) -> Bool:
        """Whether no step has a duration."""
        return len(self._names) == 0

    def name_at(self, i: Int) -> StepName:
        """The name of the `i`-th step, in name order."""
        return self._names[i].copy()

    def secs_at(self, i: Int) -> UInt64:
        """The seconds of the `i`-th step, in name order."""
        return self._secs[i]

    def clear(mut self):
        """Removes every step."""
        self._names.clear()
        self._secs.clear()

    def to_json(self) -> JsonValue:
        """The object of step names to seconds, in name order."""
        var obj = JsonValue.empty_object()
        for i in range(len(self._names)):
            put_member(obj, self._names[i].as_str(), JsonValue.from_u64(self._secs[i]))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        if len(self._names) != len(other._names):
            return False
        for i in range(len(self._names)):
            if self._names[i] != other._names[i] or self._secs[i] != other._secs[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
