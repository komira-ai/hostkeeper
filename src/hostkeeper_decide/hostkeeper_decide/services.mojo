# =============================================================================
# services.mojo -- services as data: what the coordinator updates and the roles each service runs on.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/services.rs: `ServiceDef`, `Services` and the
# rollout file's TOML, read by `Services.parse` with komira's `toml`. The rollout file has one
# `[[service]]` table for each service. Every table refuses a key it does not know, naming it, so a
# key an earlier build read and this one does not (`after`, `require_min_up`, the tables of a role)
# is refused, never ignored; `install_when_absent = true` is refused the same way, `false` is read
# and changes nothing.
#
# `Services.parse` reads as the Rust code does in two passes: every table is first read as serde
# reads `RawFile` (the keys and the types of the values: the first refusal in document order is a
# `ServicesError.PARSE`), then each service is checked in the order of `service_def` (a refusal is
# a `ServicesError.INVALID`). Where serde and the `toml` crate make the text of a refusal (an unknown
# field, a value of the wrong type, a number out of range), the words are serde's, the way
# hostkeeper_wire writes them, without the frame the Rust crate puts around them (`TOML parse error at
# line L, column C`, the source line and a caret): komira's `toml` keeps no span for a value, so a
# `ServicesError.PARSE` text is not byte for byte the Rust one, and the kind and the words of serde's
# message are what a caller can rely on. A text of komira's own `toml` (the file is not TOML) is its
# own. The first refusal is the first in document order: komira's `TomlValue.keys()` lists a table's
# keys in the order each was first defined. Reading the file (`from_file`) is not here.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_wire import RoleName, Version
from hostkeeper_wire.wire_report import MAX_SERVICES, MAX_SERVICE_NAME, is_service_name

from hostkeeper_decide._text import debug_str, is_name
from hostkeeper_decide.consts import (
    DEFAULT_REPOSITORY,
    FORMAT_ROLES,
    MAX_BAKE_BEATS,
    MAX_COUNT,
    MAX_REPOSITORY_BYTES,
)
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.plan import Advance, Plan, PlanError, RawStage
from hostkeeper_decide.selector import RawSelector, Selector, SelectorError
from hostkeeper_decide.settings import (
    Canary,
    DeferBackoff,
    FailThreshold,
    GroupName,
    GroupScope,
    Rollback,
    VersionScheme,
)

comptime MAX_FILE_BYTES: Int = 1 << 20
"""The most bytes of a rollout file."""


struct ServicesError(Copyable, Equatable, Movable, Writable):
    """Why a rollout file is refused: `READ` (the file cannot be read), `PARSE` (the text is not TOML of the shape) or
    `INVALID` (a value is unusable)."""

    comptime READ: Int = 0
    """The file cannot be read."""
    comptime PARSE: Int = 1
    """The text is not TOML of the shape."""
    comptime INVALID: Int = 2
    """A value is unusable."""

    var kind: Int
    """`READ`, `PARSE` or `INVALID`."""
    var text: String
    """What is wrong, after the `services: ` a `PARSE` and an `INVALID` text start with."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `#[error]` texts: `read {0}` and `services: {0}`."""
        if self.kind == Self.READ:
            writer.write("read ", self.text)
        else:
            writer.write("services: ", self.text)


def _parse_error(text: String) -> ServicesError:
    return ServicesError(ServicesError.PARSE, text)


struct ServiceDef(Copyable, Equatable, Movable):
    """A service."""

    var name: String
    """Its name."""
    var version_scheme: VersionScheme
    """How its versions are ordered."""
    var roles: SSet
    """The roles it runs on: the base of its assignment. A host of any other role is ordered for it only when an
    operator assigned it there."""
    var priority: Int
    """Which service a host is offered first when more than one is behind: the higher number first."""
    var selector: Optional[Selector]
    """Which hosts should run the service (none: the hosts that announce it)."""
    var bake_beats: Int
    """How many healthy beats a host at the desired version must send before it has baked."""
    var canary: Optional[Canary]
    """The hosts that go alone first, if the service has a canary: the first stage of its plan."""
    var plan: Plan
    """Its update plan: the stages it rolls out by, the canary's first."""
    var rollback: Rollback
    """Whether the coordinator rolls the service back by itself."""
    var rollback_after_failed: FailThreshold
    """How many hosts must fail before it does."""
    var min_version: Optional[Version]
    """The first version that has update hooks: no rollback goes below it."""
    var defer_backoff: DeferBackoff
    """How long a host that deferred an update is left alone."""
    var repository: String
    """The package repository of the registry the service's hosts install it from."""
    var scope: Optional[GroupScope]
    """The host group whose policy this definition stands for, when it was made for a decision by group; none for a
    service of the rollout file."""

    def __init__(out self, name: String, roles: List[String]):
        """A service named `name` that runs on the roles `roles`, with every other setting at its default."""
        self.name = name.copy()
        self.version_scheme = VersionScheme.SEMVER
        self.roles = SSet()
        for i in range(len(roles)):
            _ = self.roles.add(roles[i])
        self.priority = 0
        self.selector = Optional[Selector]()
        self.bake_beats = 0
        self.canary = Optional[Canary]()
        self.plan = Plan()
        self.rollback = Rollback.MANUAL
        self.rollback_after_failed = FailThreshold.default()
        self.min_version = Optional[Version]()
        self.defer_backoff = DeferBackoff.default()
        self.repository = String(DEFAULT_REPOSITORY)
        self.scope = Optional[GroupScope]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.version_scheme == other.version_scheme
            and self.roles == other.roles
            and self.priority == other.priority
            and self.selector == other.selector
            and self.bake_beats == other.bake_beats
            and self.canary == other.canary
            and self.plan == other.plan
            and self.rollback == other.rollback
            and self.rollback_after_failed == other.rollback_after_failed
            and self.min_version == other.min_version
            and self.defer_backoff == other.defer_backoff
            and self.repository == other.repository
            and self.scope == other.scope
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def role_names(self) -> List[String]:
        """The names of its roles: the desired-state format's four roles first, in their order (frontend, storage,
        daemon, mac-daemon), then any other by name."""
        var out = List[String]()
        var legacy = FORMAT_ROLES()
        for i in range(len(legacy)):
            if self.roles.contains(legacy[i]):
                out.append(legacy[i])
        for i in range(len(self.roles)):
            var role = self.roles.key_at(i)
            var is_legacy = False
            for j in range(len(legacy)):
                if legacy[j] == role:
                    is_legacy = True
            if not is_legacy:
                out.append(role^)
        return out^

    def group(self) -> Optional[GroupName]:
        """The group the definition was made for, if it was made for one."""
        if not self.scope:
            return Optional[GroupName]()
        return Optional[GroupName](self.scope.value().group.copy())


struct Services(Copyable, Equatable, Movable, Sized):
    """Every service the coordinator manages. The default is no service: the services are the ones a rollout file
    defines."""

    var _defs: SMap[ServiceDef]

    def __init__(out self):
        """No service."""
        self._defs = SMap[ServiceDef]()

    @staticmethod
    def from_defs(defs: List[ServiceDef]) -> Self:
        """The services `defs` and nothing else; a later definition of a name replaces an earlier."""
        var out = Self()
        for i in range(len(defs)):
            out._defs.put(defs[i].name, defs[i].copy())
        return out^

    def put(mut self, var def_: ServiceDef):
        """Adds `def_`, replacing a service of its name: for a test that needs a role the loader refuses."""
        var name = def_.name.copy()
        self._defs.put(name, def_^)

    def group(self) -> Optional[GroupName]:
        """The host group these services were made for: none for the services of a rollout file and for no services
        at all."""
        for i in range(len(self._defs)):
            var def_ = self._defs.value_at(i)
            if def_.scope:
                return Optional[GroupName](def_.scope.value().group.copy())
        return Optional[GroupName]()

    def __eq__(self, other: Self) -> Bool:
        if len(self._defs) != len(other._defs):
            return False
        for i in range(len(self._defs)):
            if self._defs.key_at(i) != other._defs.key_at(i):
                return False
            if self._defs.value_at(i) != other._defs.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __len__(self) -> Int:
        """How many services."""
        return len(self._defs)

    def def_at(self, index: Int) -> ServiceDef:
        """The service at `index` in name order."""
        return self._defs.value_at(index)

    def defs(self) -> List[ServiceDef]:
        """Every service the coordinator manages, by name."""
        var out = List[ServiceDef]()
        for i in range(len(self._defs)):
            out.append(self._defs.value_at(i))
        return out^

    def names(self) -> List[String]:
        """The names of every service the coordinator manages, in order."""
        return self._defs.keys()

    def has(self, name: String) -> Bool:
        """Whether the coordinator manages the service `name`."""
        return self._defs.contains(name)

    def get(self, name: String) -> Optional[ServiceDef]:
        """The service `name`, if the coordinator manages it."""
        return self._defs.get(name)

    @staticmethod
    def parse(text: String) raises ServicesError -> Self:
        """The services of the file text `text`, exactly the ones it defines. Raises `ServicesError`: the text is not
        TOML of the shape, a key is unknown (a key an earlier build read included), a name is bad or repeated, a
        service has no roles or lists one twice, there are more than `MAX_SERVICES` services, a role name, a count or
        the `version_scheme` is unusable, or a selector or the backoff is refused."""
        var doc: TomlValue
        try:
            doc = parse_toml(text.as_bytes())
        except e:
            raise _parse_error(String(e))
        var raws = _read_file(doc)
        if len(raws) > MAX_SERVICES:
            raise ServicesError(ServicesError.INVALID, String("more than ", MAX_SERVICES, " services"))
        var services = Self()
        for i in range(len(raws)):
            var def_ = _service_def(raws[i], services)
            var name = def_.name.copy()
            services._defs.put(name, def_^)
        return services^


# =============================================================================
# Reading the tables as serde reads them.
# =============================================================================


def _what(value: TomlValue) -> String:
    """What `value` is, as serde says an unexpected value."""
    var kind = value.kind()
    try:
        if kind == TomlKind.STRING:
            return String("string ") + debug_str(value.as_string())
        if kind == TomlKind.INTEGER:
            return String("integer `") + String(value.as_int()) + "`"
        if kind == TomlKind.FLOAT:
            return String("floating point `") + String(value.as_float()) + "`"
        if kind == TomlKind.BOOLEAN:
            if value.as_bool():
                return String("boolean `true`")
            return String("boolean `false`")
    except:
        pass
    if kind == TomlKind.ARRAY:
        return String("sequence")
    # A table, and a datetime too: the `toml` crate gives a datetime to serde as a map (`de/deserializer/value.rs`,
    # `DeValue::Datetime(v) => visitor.visit_map(..)`).
    return String("map")


def _type_str(value: TomlValue) -> String:
    """The type name `toml::Value::type_str` gives."""
    var kind = value.kind()
    if kind == TomlKind.STRING:
        return String("string")
    if kind == TomlKind.INTEGER:
        return String("integer")
    if kind == TomlKind.FLOAT:
        return String("float")
    if kind == TomlKind.BOOLEAN:
        return String("boolean")
    if kind == TomlKind.ARRAY:
        return String("array")
    if kind == TomlKind.TABLE:
        return String("table")
    return String("datetime")


def _invalid_type(value: TomlValue, expected: String) -> ServicesError:
    return _parse_error(String("invalid type: ", _what(value), ", expected ", expected))


def _expected_names(allowed: List[String]) -> String:
    """serde's list of the fields a type knows: ```a` ``, ```a` or `b` ``, ``one of `a`, `b`, `c` ``."""
    if len(allowed) == 1:
        return String("`") + allowed[0] + "`"
    if len(allowed) == 2:
        return String("`") + allowed[0] + "` or `" + allowed[1] + "`"
    var out = String("one of ")
    for i in range(len(allowed)):
        if i > 0:
            out += ", "
        out += String("`") + allowed[i] + "`"
    return out^


def _unknown_field(name: String, allowed: List[String]) -> ServicesError:
    return _parse_error(String("unknown field `", name, "`, expected ", _expected_names(allowed)))


def _keys_of(table: TomlValue) raises ServicesError -> List[String]:
    var keys: List[String]
    try:
        keys = table.keys()
    except e:
        raise _parse_error(String(e))
    return keys^


def _value_of(table: TomlValue, key: String) raises ServicesError -> TomlValue:
    try:
        return table.get(key).copy()
    except e:
        raise _parse_error(String(e))


def _at(value: TomlValue, index: Int) raises ServicesError -> TomlValue:
    try:
        return value.at(index).copy()
    except e:
        raise _parse_error(String(e))


def _text_of(value: TomlValue) raises ServicesError -> String:
    """A string value, or serde's ``invalid type ..., expected a string``."""
    if value.kind() != TomlKind.STRING:
        raise _invalid_type(value, "a string")
    try:
        return value.as_string()
    except e:
        raise _parse_error(String(e))


def _bool_of(value: TomlValue) raises ServicesError -> Bool:
    if value.kind() != TomlKind.BOOLEAN:
        raise _invalid_type(value, "a boolean")
    try:
        return value.as_bool()
    except e:
        raise _parse_error(String(e))


def _int_of(value: TomlValue, low: Int, high: Int, name: String) raises ServicesError -> Int:
    """An integer value in `low` to `high`, as the integer type `name` reads it: a value of another type is
    ``invalid type ..., expected u32``, a number out of range ``invalid value: integer `n`, expected u32``."""
    if value.kind() != TomlKind.INTEGER:
        raise _invalid_type(value, name)
    var number = Int64(0)
    try:
        number = value.as_int()
    except e:
        raise _parse_error(String(e))
    if number < Int64(low) or number > Int64(high):
        raise _parse_error(String("invalid value: integer `", number, "`, expected ", name))
    return Int(number)


def _u32_of(value: TomlValue) raises ServicesError -> Int:
    return _int_of(value, 0, 4294967295, "u32")


def _u64_of(value: TomlValue) raises ServicesError -> Int:
    # A TOML integer is 64 bits signed, so a `u64` here is a non-negative `Int`.
    return _int_of(value, 0, Int.max, "u64")


def _texts_of(value: TomlValue) raises ServicesError -> List[String]:
    """An array of strings, or serde's ``invalid type ..., expected a sequence``."""
    if value.kind() != TomlKind.ARRAY:
        raise _invalid_type(value, "a sequence")
    var out = List[String]()
    for i in range(len(value)):
        out.append(_text_of(_at(value, i)))
    return out^


def _struct_table(value: TomlValue, name: String) raises ServicesError:
    """A table, or serde's ``invalid type ..., expected struct <name>``."""
    if value.kind() != TomlKind.TABLE:
        raise _invalid_type(value, String("struct ", name))


def _read_selector(value: TomlValue) raises ServicesError -> RawSelector:
    _struct_table(value, "RawSelector")
    var allowed = List[String]()
    allowed.append("roles")
    allowed.append("labels")
    var out = RawSelector()
    var keys = _keys_of(value)
    for i in range(len(keys)):
        var item = _value_of(value, keys[i])
        if keys[i] == "roles":
            out.roles = _texts_of(item)
        elif keys[i] == "labels":
            if item.kind() != TomlKind.TABLE:
                raise _invalid_type(item, "a map")
            var names = _keys_of(item)
            for j in range(len(names)):
                out.labels.put(names[j], _text_of(_value_of(item, names[j])))
        else:
            raise _unknown_field(keys[i], allowed)
    return out^


def _read_canary(value: TomlValue) raises ServicesError -> Int:
    """The `count` of a `RawCanary`."""
    _struct_table(value, "RawCanary")
    var allowed = List[String]()
    allowed.append("count")
    var count = Optional[Int]()
    var keys = _keys_of(value)
    for i in range(len(keys)):
        if keys[i] == "count":
            count = Optional[Int](_u32_of(_value_of(value, "count")))
        else:
            raise _unknown_field(keys[i], allowed)
    if not count:
        raise _parse_error(String("missing field `count`"))
    return count.value()


def _stage_of(value: TomlValue) -> RawStage:
    """The element of a `stages` key as `RawStage` reads it: a percent in `u32`, a table of `percent` (a `u32`) and
    `advance` (`"auto"` or `"manual"`) alone, and anything else is `OTHER`."""
    try:
        if value.kind() == TomlKind.INTEGER:
            var number = value.as_int()
            if number >= 0 and number <= 4294967295:
                return RawStage.of_percent(Int(number))
            return RawStage.other()
        if value.kind() != TomlKind.TABLE:
            return RawStage.other()
        var percent = Optional[Int]()
        var advance = Advance.AUTO
        var keys = value.keys()
        for i in range(len(keys)):
            var item = value.get(keys[i]).copy()
            if keys[i] == "percent":
                if item.kind() != TomlKind.INTEGER:
                    return RawStage.other()
                var number = item.as_int()
                if number < 0 or number > 4294967295:
                    return RawStage.other()
                percent = Optional[Int](Int(number))
            elif keys[i] == "advance":
                if item.kind() != TomlKind.STRING:
                    return RawStage.other()
                var word = item.as_string()
                if word == "auto":
                    advance = Advance.AUTO
                elif word == "manual":
                    advance = Advance.MANUAL
                else:
                    return RawStage.other()
            else:
                return RawStage.other()
        if not percent:
            return RawStage.other()
        return RawStage.table(percent.value(), advance)
    except:
        return RawStage.other()


def _read_threshold(value: TomlValue) raises ServicesError -> FailThreshold:
    _struct_table(value, "FailThreshold")
    var allowed = List[String]()
    allowed.append("percent")
    allowed.append("min_hosts")
    var out = FailThreshold.default()
    var keys = _keys_of(value)
    for i in range(len(keys)):
        var item = _value_of(value, keys[i])
        if keys[i] == "percent":
            out.percent = _u32_of(item)
        elif keys[i] == "min_hosts":
            out.min_hosts = _u32_of(item)
        else:
            raise _unknown_field(keys[i], allowed)
    return out^


def _read_backoff(value: TomlValue) raises ServicesError -> DeferBackoff:
    _struct_table(value, "DeferBackoff")
    var allowed = List[String]()
    allowed.append("initial_secs")
    allowed.append("factor")
    allowed.append("max_secs")
    var out = DeferBackoff.default()
    var keys = _keys_of(value)
    for i in range(len(keys)):
        var item = _value_of(value, keys[i])
        if keys[i] == "initial_secs":
            out.initial_secs = _u64_of(item)
        elif keys[i] == "factor":
            out.factor = _u32_of(item)
        elif keys[i] == "max_secs":
            out.max_secs = _u64_of(item)
        else:
            raise _unknown_field(keys[i], allowed)
    return out^


def _rollback_word(word: String) raises ServicesError -> Rollback:
    if word == "manual":
        return Rollback.MANUAL
    if word == "automatic":
        return Rollback.AUTOMATIC
    raise _parse_error(String("unknown variant `", word, "`, expected `manual` or `automatic`"))


def _read_rollback(value: TomlValue) raises ServicesError -> Rollback:
    """`Rollback` read as the `toml` crate reads an enum (`de/deserializer/value.rs` `deserialize_enum`): a string
    names the variant; a table of one entry names it by its key, with an empty table or array as its value
    (`table.rs`, `table_enum.rs` `unit_variant`); anything else is refused."""
    if value.kind() == TomlKind.STRING:
        return _rollback_word(_text_of(value))
    if value.kind() != TomlKind.TABLE:
        raise _parse_error("wanted string or table")
    var keys = _keys_of(value)
    if len(keys) == 0:
        raise _parse_error("wanted exactly 1 element, found 0 elements")
    if len(keys) != 1:
        raise _parse_error("wanted exactly 1 element, more than 1 element")
    var variant = _rollback_word(keys[0])
    var inner = _value_of(value, keys[0])
    if inner.kind() == TomlKind.ARRAY:
        if len(inner) != 0:
            raise _parse_error("expected empty array")
        return variant
    if inner.kind() == TomlKind.TABLE:
        if len(_keys_of(inner)) != 0:
            raise _parse_error("expected empty table")
        return variant
    raise _parse_error(String("expected table, found ", _type_str(inner)))


struct _RawService(Copyable, Movable):
    """A `[[service]]` table as serde reads `RawService`."""

    var name: Optional[String]
    var version_scheme: Optional[String]
    var roles_given: Bool
    var roles_names: Optional[List[String]]
    var roles_type: String
    var priority: Int
    var selector: Optional[RawSelector]
    var install_when_absent: Bool
    """`install_when_absent = true` was written; `false` is read and changes nothing."""
    var bake_beats: Int
    var canary: Optional[Int]
    var stages: Optional[List[RawStage]]
    var rollback: Rollback
    var rollback_after_failed: FailThreshold
    var min_version: Optional[Version]
    var defer_backoff: DeferBackoff
    var repository: Optional[String]

    def __init__(out self):
        self.name = Optional[String]()
        self.version_scheme = Optional[String]()
        self.roles_given = False
        self.roles_names = Optional[List[String]]()
        self.roles_type = String()
        self.priority = 0
        self.selector = Optional[RawSelector]()
        self.install_when_absent = False
        self.bake_beats = 0
        self.canary = Optional[Int]()
        self.stages = Optional[List[RawStage]]()
        self.rollback = Rollback.MANUAL
        self.rollback_after_failed = FailThreshold.default()
        self.min_version = Optional[Version]()
        self.defer_backoff = DeferBackoff.default()
        self.repository = Optional[String]()


def _service_keys() -> List[String]:
    var keys = List[String]()
    keys.append("name")
    keys.append("version_scheme")
    keys.append("roles")
    keys.append("priority")
    keys.append("selector")
    keys.append("install_when_absent")
    keys.append("bake_beats")
    keys.append("canary")
    keys.append("stages")
    keys.append("rollback")
    keys.append("rollback_after_failed")
    keys.append("min_version")
    keys.append("defer_backoff")
    keys.append("repository")
    return keys^


def _read_service(table: TomlValue) raises ServicesError -> _RawService:
    _struct_table(table, "RawService")
    var raw = _RawService()
    var allowed = _service_keys()
    var keys = _keys_of(table)
    for i in range(len(keys)):
        var key = keys[i]
        var item = _value_of(table, key)
        if key == "name":
            raw.name = Optional[String](_text_of(item))
        elif key == "version_scheme":
            raw.version_scheme = Optional[String](_text_of(item))
        elif key == "roles":
            raw.roles_given = True
            raw.roles_type = _type_str(item)
            if item.kind() == TomlKind.ARRAY:
                var names = List[String]()
                var all_strings = True
                for j in range(len(item)):
                    var element = _at(item, j)
                    if element.kind() == TomlKind.STRING:
                        names.append(_text_of(element))
                    else:
                        all_strings = False
                if all_strings:
                    raw.roles_names = Optional[List[String]](names^)
        elif key == "priority":
            raw.priority = _int_of(item, -2147483648, 2147483647, "i32")
        elif key == "selector":
            raw.selector = Optional[RawSelector](_read_selector(item))
        elif key == "install_when_absent":
            raw.install_when_absent = _bool_of(item)
        elif key == "bake_beats":
            raw.bake_beats = _u32_of(item)
        elif key == "canary":
            raw.canary = Optional[Int](_read_canary(item))
        elif key == "stages":
            if item.kind() != TomlKind.ARRAY:
                raise _invalid_type(item, "a sequence")
            var stages = List[RawStage]()
            for j in range(len(item)):
                stages.append(_stage_of(_at(item, j)))
            raw.stages = Optional[List[RawStage]](stages^)
        elif key == "rollback":
            raw.rollback = _read_rollback(item)
        elif key == "rollback_after_failed":
            raw.rollback_after_failed = _read_threshold(item)
        elif key == "min_version":
            var text = _text_of(item)
            try:
                raw.min_version = Optional[Version](Version.parse(text))
            except e:
                raise _parse_error(String(e))
        elif key == "defer_backoff":
            raw.defer_backoff = _read_backoff(item)
        elif key == "repository":
            raw.repository = Optional[String](_text_of(item))
        else:
            raise _unknown_field(key, allowed)
    if not raw.name:
        raise _parse_error(String("missing field `name`"))
    return raw^


def _read_file(doc: TomlValue) raises ServicesError -> List[_RawService]:
    """The `[[service]]` tables of a document as serde reads `RawFile`."""
    var allowed = List[String]()
    allowed.append("service")
    var out = List[_RawService]()
    var keys = _keys_of(doc)
    for i in range(len(keys)):
        if keys[i] != "service":
            raise _unknown_field(keys[i], allowed)
        var item = _value_of(doc, "service")
        if item.kind() != TomlKind.ARRAY:
            raise _invalid_type(item, "a sequence")
        for j in range(len(item)):
            out.append(_read_service(_at(item, j)))
    return out^


# =============================================================================
# The checks of `service_def`, in their order.
# =============================================================================


def _role_set(service: String, raw: _RawService) raises ServicesError -> SSet:
    """The roles of `service` from its `roles` key: each a role name, none listed twice. No key is no role (the
    caller refuses a service with none)."""
    var names = List[String]()
    if raw.roles_given:
        if not raw.roles_names:
            raise ServicesError(
                ServicesError.INVALID,
                String(
                    service,
                    ': roles must be a list of role names, roles = ["daemon"], not a value of type ',
                    raw.roles_type,
                    "; the [service.roles.<name>] tables, with their max_updating, min_up, never_last and after keys,",
                    " are no longer read",
                ),
            )
        names = raw.roles_names.value().copy()
    var roles = SSet()
    for i in range(len(names)):
        try:
            _ = RoleName.parse(names[i])
        except:
            raise ServicesError(ServicesError.INVALID, String(names[i], " is not a role name"))
        if not roles.add(names[i]):
            raise ServicesError(ServicesError.INVALID, String(service, ": roles lists ", names[i], " twice"))
    return roles^


def _service_def(raw: _RawService, defined: Services) raises ServicesError -> ServiceDef:
    """The definition `raw` makes, or the first rule it breaks, in the order of the Rust `service_def`."""
    var name = raw.name.value().copy()
    if not is_service_name(name):
        raise ServicesError(
            ServicesError.INVALID,
            String(
                "service name ",
                debug_str(name),
                " is not 1 to ",
                MAX_SERVICE_NAME,
                " bytes of lowercase letters, digits and -",
            ),
        )
    if defined.has(name):
        raise ServicesError(ServicesError.INVALID, String(name, " is defined twice"))
    if raw.install_when_absent:
        raise ServicesError(
            ServicesError.INVALID,
            String(
                name,
                ": install_when_absent = true is no longer read: a host the service is assigned to that does not run",
                " it is ordered to install it; take the key out",
            ),
        )
    var why = raw.defer_backoff.check()
    if why:
        raise ServicesError(ServicesError.INVALID, String(name, ": defer_backoff: ", why.value()))
    if raw.version_scheme and raw.version_scheme.value() != "semver":
        raise ServicesError(
            ServicesError.INVALID,
            String(
                name,
                ": version_scheme is ",
                debug_str(raw.version_scheme.value()),
                ', and "semver" is the only scheme',
            ),
        )
    var roles = _role_set(name, raw)
    if roles.is_empty():
        raise ServicesError(ServicesError.INVALID, String(name, " has no roles"))
    if raw.bake_beats > MAX_BAKE_BEATS:
        raise ServicesError(ServicesError.INVALID, String(name, ": bake_beats is over ", MAX_BAKE_BEATS))
    if raw.canary:
        if raw.canary.value() == 0 or raw.canary.value() > MAX_COUNT:
            raise ServicesError(ServicesError.INVALID, String(name, ": canary count is not 1 to ", MAX_COUNT))
    var canary = Optional[Canary]()
    if raw.canary:
        canary = Optional[Canary](Canary(raw.canary.value()))
    var plan: Plan
    try:
        plan = Plan.read(raw.stages, canary)
    except e:
        raise ServicesError(ServicesError.INVALID, String(name, ": ", e))
    var threshold = raw.rollback_after_failed.copy()
    if threshold.percent < 1 or threshold.percent > 100:
        raise ServicesError(
            ServicesError.INVALID, String(name, ": rollback_after_failed percent is not 1 to 100")
        )
    if threshold.min_hosts < 1 or threshold.min_hosts > MAX_COUNT:
        raise ServicesError(
            ServicesError.INVALID,
            String(name, ": rollback_after_failed min_hosts is not 1 to ", MAX_COUNT),
        )
    var repository = String(DEFAULT_REPOSITORY)
    if raw.repository:
        repository = raw.repository.value().copy()
    if not is_name(repository, MAX_REPOSITORY_BYTES):
        raise ServicesError(
            ServicesError.INVALID,
            String(
                name,
                ": repository ",
                debug_str(repository),
                " is not 1 to 32 bytes of lowercase letters, digits and -",
            ),
        )
    var selector = Optional[Selector]()
    if raw.selector:
        try:
            selector = Optional[Selector](Selector.new(raw.selector.value().copy(), roles))
        except e:
            raise ServicesError(ServicesError.INVALID, String(name, ": selector ", e))
    var def_ = ServiceDef(name, List[String]())
    def_.version_scheme = VersionScheme.SEMVER
    def_.roles = roles^
    def_.priority = raw.priority
    def_.selector = selector^
    def_.bake_beats = raw.bake_beats
    def_.canary = canary^
    def_.plan = plan^
    def_.rollback = raw.rollback
    def_.rollback_after_failed = threshold^
    def_.min_version = raw.min_version.copy()
    def_.defer_backoff = raw.defer_backoff.copy()
    def_.repository = repository^
    return def_^
