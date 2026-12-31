# =============================================================================
# host_groups.mojo -- the host groups the coordinator holds.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/host_groups.rs (to `HostGroups::read`): a group's name
# (`GroupName`, the grammar of a role name), the list of its packages and its rules (`check_packages`, `ListError`,
# `GroupError`), its desired version of each package (`GroupDesired`), the group (`HostGroup`, with `check`) and the
# groups by name (`HostGroups`, with `read`, which checks each group and names the one it refuses). The policy of a group
# is in policy.mojo (`MAX_LIVE_ROLLOUTS` and `GROUP_DEFAULT_STAGES` are there too: `Policy.check` needs them).
#
# `GroupsMarks`/`GroupMarks` (the ops state's marks of a group) are not here. `WriteId::parse` (write_record.rs) is
# `_is_write_id`, private: the check of a desired version's write id is all this module needs of it. `HostGroups` keeps
# its groups in an `OrderedMap` keyed by the group's name (names are bytes of `a-z0-9-`, so the order is `BTreeMap`'s).
# =============================================================================

from json import JsonValue

from hostkeeper_wire.names import RoleName
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    expect_object,
    field_names,
    json_string,
    member,
    opt_string,
    present,
    read_string,
    read_string_list,
    req_string,
    req_u64,
    required,
    struct_object,
)
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.policy import Policy, PolicyError

comptime MAX_PACKAGES: Int = 64
"""The most packages a group lists."""

comptime MAX_PACKAGE_BYTES: Int = 255
"""The most bytes of a package's name."""

comptime MAX_WRITE_ID: Int = 128
"""The most bytes of a write id (`write_record::MAX_WRITE_ID`)."""

comptime _SELF_SERVICE: StaticString = "hostkeeper"
"""`force::SELF_SERVICE`: the package every group lists."""


struct BadGroupName(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Text that is no group name."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter")


struct GroupName(Copyable, Equatable, Movable, Writable):
    """The name of a host group: the grammar of a role name, 1 to 32 bytes of `a-z`, `0-9` and `-`, a letter first, no
    `--`, not ending in `-`. Made from text only by `parse` and `from_json`."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the grammar."""
        self._name = _checked.copy()

    @staticmethod
    def parse(name: String) raises BadGroupName -> Self:
        """The group named `name`, or `BadGroupName`."""
        try:
            _ = RoleName.parse(name)
        except:
            raise BadGroupName()
        return Self(_checked=name)

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The group a JSON string names; text that is no group name is refused with `BadGroupName`'s text."""
        var text = read_string(value)
        try:
            return Self.parse(text)
        except e:
            raise JsonError(String(e))

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return json_string(self._name)

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


def is_package_name(name: String) -> Bool:
    """Whether `name` is a package's name as a group lists it: 1 to `MAX_PACKAGE_BYTES` bytes of `A-Z`, `a-z`, `0-9`,
    `.`, `_` and `-`."""
    var bytes = name.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_PACKAGE_BYTES:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        var alnum = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not (alnum or b == 46 or b == 95 or b == 45):
            return False
    return True


def _is_write_id(text: String) -> Bool:
    """`WriteId::parse` succeeds: 1 to `MAX_WRITE_ID` visible ASCII characters (`!` to `~`)."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_WRITE_ID:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b < 33 or b > 126:
            return False
    return True


struct GroupError(Copyable, Equatable, Movable, Writable):
    """Why a group is refused; `String(e)` is Rust's text."""

    comptime PACKAGES: UInt8 = 0
    """The list is empty or longer than `MAX_PACKAGES`: `lists {count} packages, not 1 to 64`."""
    comptime PACKAGE: UInt8 = 1
    """A package's name breaks its rule: `{name:?} is not a package name`."""
    comptime TWICE: UInt8 = 2
    """A package is listed twice: `lists {name} twice`."""
    comptime HOSTKEEPER_NOT_LISTED: UInt8 = 3
    """`does not list hostkeeper`."""
    comptime POLICY: UInt8 = 4
    """A policy key is out of its range: `policy {policy}`."""
    comptime GENERATION: UInt8 = 5
    """A generation is 0: `{name} has generation 0`."""
    comptime DESIRED: UInt8 = 6
    """A desired version's package or write id breaks its rule: `the desired version of {name:?}: {why}`."""
    comptime BY: UInt8 = 7
    """Who made the last change is not said: `names nobody who changed it`."""

    var kind: UInt8
    var count: Int
    var name: String
    var why: String
    var policy: PolicyError

    def __init__(out self, kind: UInt8, count: Int, var name: String, var why: String, var policy: PolicyError):
        self.kind = kind
        self.count = count
        self.name = name^
        self.why = why^
        self.policy = policy^

    @staticmethod
    def packages(count: Int) -> Self:
        return Self(Self.PACKAGES, count, String(), String(), PolicyError("", ""))

    @staticmethod
    def package(name: String) -> Self:
        return Self(Self.PACKAGE, 0, name.copy(), String(), PolicyError("", ""))

    @staticmethod
    def twice(name: String) -> Self:
        return Self(Self.TWICE, 0, name.copy(), String(), PolicyError("", ""))

    @staticmethod
    def hostkeeper_not_listed() -> Self:
        return Self(Self.HOSTKEEPER_NOT_LISTED, 0, String(), String(), PolicyError("", ""))

    @staticmethod
    def of_policy(var policy: PolicyError) -> Self:
        return Self(Self.POLICY, 0, String(), String(), policy^)

    @staticmethod
    def generation(what: String) -> Self:
        """`what` is `the group` or `a desired version`."""
        return Self(Self.GENERATION, 0, what.copy(), String(), PolicyError("", ""))

    @staticmethod
    def desired(package: String, why: String) -> Self:
        return Self(Self.DESIRED, 0, package.copy(), why.copy(), PolicyError("", ""))

    @staticmethod
    def by() -> Self:
        return Self(Self.BY, 0, String(), String(), PolicyError("", ""))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.count == other.count
            and self.name == other.name
            and self.why == other.why
            and self.policy == other.policy
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PACKAGES:
            writer.write("lists ", self.count, " packages, not 1 to ", MAX_PACKAGES)
        elif self.kind == Self.PACKAGE:
            writer.write(debug_str(self.name), " is not a package name")
        elif self.kind == Self.TWICE:
            writer.write("lists ", self.name, " twice")
        elif self.kind == Self.HOSTKEEPER_NOT_LISTED:
            writer.write("does not list ", String(_SELF_SERVICE))
        elif self.kind == Self.POLICY:
            writer.write("policy ", self.policy)
        elif self.kind == Self.GENERATION:
            writer.write(self.name, " has generation 0")
        elif self.kind == Self.DESIRED:
            writer.write("the desired version of ", debug_str(self.name), ": ", self.why)
        else:
            writer.write("names nobody who changed it")


struct ListError(Copyable, Equatable, Movable):
    """Why a list of packages is refused (`ListError`)."""

    comptime COUNT: UInt8 = 0
    """The list is empty or longer than `MAX_PACKAGES`; `count` is its length."""
    comptime PACKAGE: UInt8 = 1
    """A package's name breaks its rule; `name` is it."""
    comptime TWICE: UInt8 = 2
    """A package is listed twice; `name` is it."""
    comptime HOSTKEEPER_NOT_LISTED: UInt8 = 3
    """`hostkeeper` is not listed."""

    var kind: UInt8
    var count: Int
    var name: String

    def __init__(out self, kind: UInt8, count: Int, var name: String):
        self.kind = kind
        self.count = count
        self.name = name^

    def into_group_error(self) -> GroupError:
        """The `GroupError` of the same refusal (`From<ListError> for GroupError`)."""
        if self.kind == Self.COUNT:
            return GroupError.packages(self.count)
        if self.kind == Self.PACKAGE:
            return GroupError.package(self.name)
        if self.kind == Self.TWICE:
            return GroupError.twice(self.name)
        return GroupError.hostkeeper_not_listed()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_packages(packages: List[String]) raises ListError:
    """Whether `packages` is a group's list: 1 to `MAX_PACKAGES` package names, none twice, `hostkeeper` among them. An
    empty list is refused for its count; the first rule it breaks, in that order, is the refusal."""
    if len(packages) < 1 or len(packages) > MAX_PACKAGES:
        raise ListError(ListError.COUNT, len(packages), String())
    var seen = OrderedSet()
    for i in range(len(packages)):
        if not is_package_name(packages[i]):
            raise ListError(ListError.PACKAGE, 0, packages[i].copy())
        if not seen.insert(packages[i]):
            raise ListError(ListError.TWICE, 0, packages[i].copy())
    if not seen.contains(String(_SELF_SERVICE)):
        raise ListError(ListError.HOSTKEEPER_NOT_LISTED, 0, String())


def _version_of(value: JsonValue) raises JsonError -> Version:
    """The version a JSON string holds, refused with the text of the version's own error."""
    try:
        return Version.from_json(value)
    except e:
        raise JsonError(String(e))


def _same_string(a: Optional[String], b: Optional[String]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    if b:
        return False
    return True


def _same_version(a: Optional[Version], b: Optional[Version]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    if b:
        return False
    return True


struct GroupDesired(Copyable, Equatable, Movable):
    """A group's desired version of one package, and how its writes are recorded. `deny_unknown_fields`."""

    var version: Version
    """The version."""
    var generation: UInt64
    """At least 1: a desired version is written once at least."""
    var write_id: Optional[String]
    """The writer's id of the last write; none when it named none."""
    var replaced_version: Optional[Version]
    """The version the last change of version replaced; none before the first change."""

    def __init__(
        out self,
        var version: Version,
        generation: UInt64,
        var write_id: Optional[String],
        var replaced_version: Optional[Version],
    ):
        self.version = version^
        self.generation = generation
        self.write_id = write_id^
        self.replaced_version = replaced_version^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The record a JSON object holds."""
        var obj = struct_object(value, "struct GroupDesired", "version generation write_id? replaced_version?", strict)
        deny_unknown(obj, field_names("version generation write_id replaced_version"))
        var version = _version_of(required(obj, "version", strict))
        var generation = req_u64(obj, "generation", strict)
        var write_id = opt_string(obj, "write_id", strict)
        var replaced = Optional[Version]()
        var found = present(obj, "replaced_version", strict)
        if found:
            replaced = Optional[Version](_version_of(found.value()))
        return Self(version^, generation, write_id^, replaced^)

    def to_json(self) -> JsonValue:
        """The record as serde writes it: a write id and a replaced version that are none are left out."""
        var w = ObjectWriter(False)
        w.put("version", self.version.to_json())
        w.put_u64("generation", self.generation)
        if self.write_id:
            w.put_string("write_id", self.write_id.value())
        if self.replaced_version:
            w.put("replaced_version", self.replaced_version.value().to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.generation == other.generation
            and _same_string(self.write_id, other.write_id)
            and _same_version(self.replaced_version, other.replaced_version)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _sorted_keys(obj: JsonValue) -> List[String]:
    """The distinct keys of an object in key order: the order serde_json's map (a `BTreeMap`) hands them to a reader."""
    var keys = OrderedSet()
    for i in range(obj.num_members()):
        try:
            _ = keys.insert(obj.key_at(i))
        except:
            continue
    return keys.keys()


struct HostGroup(Copyable, Equatable, Movable):
    """One host group. `deny_unknown_fields`."""

    var packages: List[String]
    """The packages its hosts run, in the order a host is offered them: 1 to `MAX_PACKAGES`, none twice, `hostkeeper`
    among them."""
    var policy: Policy
    """The rollout policy of every package of the group."""
    var generation: UInt64
    """Raised by every change of the group; at least 1."""
    var by: String
    """Who made the last change: the operator's name, or `migration`."""
    var at_unix: UInt64
    """When, in unix seconds."""
    var desired: OrderedMap[GroupDesired]
    """The group's desired version of each package that has one, by package."""

    def __init__(
        out self,
        var packages: List[String],
        var policy: Policy,
        generation: UInt64,
        var by: String,
        at_unix: UInt64,
        var desired: OrderedMap[GroupDesired],
    ):
        self.packages = packages^
        self.policy = policy^
        self.generation = generation
        self.by = by^
        self.at_unix = at_unix
        self.desired = desired^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The group a JSON object holds (not checked: `check` does that)."""
        var obj = struct_object(
            value, "struct HostGroup", "packages policy? generation by at_unix desired?", strict
        )
        deny_unknown(obj, field_names("packages policy generation by at_unix desired"))
        var packages = read_string_list(required(obj, "packages", strict))
        var policy = Policy()
        var found = member(obj, "policy", strict)
        if found:
            policy = Policy.from_json(found.value(), strict)
        var generation = req_u64(obj, "generation", strict)
        var by = req_string(obj, "by", strict)
        var at_unix = req_u64(obj, "at_unix", strict)
        var desired = OrderedMap[GroupDesired]()
        var map = member(obj, "desired", strict)
        if map:
            var table = map.take()
            expect_object(table, "a map")
            var keys = _sorted_keys(table)
            for i in range(len(keys)):
                var one = member(table, keys[i], False)
                _ = desired.insert(keys[i], GroupDesired.from_json(one.take(), strict))
        return Self(packages^, policy^, generation, by^, at_unix, desired^)

    def to_json(self) -> JsonValue:
        """The group as serde writes it: a default policy and an empty `desired` are left out."""
        var w = ObjectWriter(False)
        w.put_strings("packages", self.packages)
        if self.policy != Policy():
            w.put("policy", self.policy.to_json())
        w.put_u64("generation", self.generation)
        w.put_string("by", self.by)
        w.put_u64("at_unix", self.at_unix)
        var map = ObjectWriter(True)
        for i in range(len(self.desired)):
            map.put(self.desired.key_at(i), self.desired.value_at(i).to_json())
        w.put_unless_empty("desired", map^.build())
        return w^.build()

    def check(self) raises GroupError:
        """Whether the group keeps its rules: the list of packages, the policy's ranges, a generation of 1 or more,
        somebody who changed it, and each desired version's package name, generation and write id. The first rule it
        breaks is the refusal."""
        try:
            check_packages(self.packages)
        except e:
            raise e.into_group_error()
        try:
            self.policy.check()
        except e:
            raise GroupError.of_policy(e.copy())
        if self.generation == 0:
            raise GroupError.generation("the group")
        if self.by.byte_length() == 0:
            raise GroupError.by()
        for i in range(len(self.desired)):
            var package = self.desired.key_at(i)
            var desired = self.desired.value_at(i)
            if not is_package_name(package):
                raise GroupError.desired(package, "not a package name")
            if desired.generation == 0:
                raise GroupError.generation("a desired version")
            if desired.write_id and not _is_write_id(desired.write_id.value()):
                raise GroupError.desired(package, "a bad write id")

    def __eq__(self, other: Self) -> Bool:
        return (
            self.packages == other.packages
            and self.policy == other.policy
            and self.generation == other.generation
            and self.by == other.by
            and self.at_unix == other.at_unix
            and self.desired == other.desired
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct GroupsReadError(Copyable, Equatable, Movable, Writable):
    """Why the groups are refused, the group named: `host_groups: <serde's words>` or `host group <name>: <rule>`."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct HostGroups(Copyable, Equatable, Movable):
    """Every host group the coordinator holds, by name: the part of the desired state that is the groups. The key of
    `groups` is the group's name (`GroupName.as_str`)."""

    var groups: OrderedMap[HostGroup]

    def __init__(out self):
        self.groups = OrderedMap[HostGroup]()

    def __init__(out self, var groups: OrderedMap[HostGroup]):
        self.groups = groups^

    def is_empty(self) -> Bool:
        """Whether no group is held."""
        return self.groups.is_empty()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The groups a JSON object holds, a name that is no group name refused; the groups are not checked."""
        expect_object(value, "a map")
        var out = Self()
        var keys = _sorted_keys(value)
        for i in range(len(keys)):
            var name: GroupName
            try:
                name = GroupName.parse(keys[i])
            except e:
                raise JsonError(String(e))
            var one = member(value, keys[i], False)
            _ = out.groups.insert(name.as_str(), HostGroup.from_json(one.take(), strict))
        return out^

    @staticmethod
    def read(value: JsonValue) raises GroupsReadError -> Self:
        """The groups the JSON `value` holds (read as serde reads a `serde_json::Value`), each checked."""
        var groups = Self()
        try:
            groups = Self.from_json(value, False)
        except e:
            raise GroupsReadError(String("host_groups: ") + String(e))
        for i in range(len(groups.groups)):
            try:
                groups.groups.value_at(i).check()
            except e:
                raise GroupsReadError(String("host group ") + groups.groups.key_at(i) + ": " + String(e))
        return groups^

    def to_json(self) -> JsonValue:
        """The groups as a map of name to body, in the order of the names."""
        var w = ObjectWriter(True)
        for i in range(len(self.groups)):
            w.put(self.groups.key_at(i), self.groups.value_at(i).to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.groups == other.groups

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
