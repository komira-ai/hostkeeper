# =============================================================================
# desired.mojo -- the desired state of a service: its version and the limits per role.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/desired.rs: `RoleLimits` (with its
# defaults: `max_updating` 1, and 2 for `daemon` and `mac-daemon`; `min_up` 0) and `Desired`. What
# the decision reads is the version, `max_updating_of` and `min_up_of`. The release digest and the
# release index are plain optionals here (the decision reads a build through the kept releases, not
# through them); the store of the state is not here. `Desired.parse` reads the JSON of a state as serde reads it and
# checks it (`checked`), with the texts serde and `DesiredError` give, the line and column serde appends left out as
# the wire package leaves them out; a text that is not JSON is refused with the JSON reader's own words.
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_wire import PackageDigest, RoleName, Version
from hostkeeper_wire._debug import debug_str
from hostkeeper_wire._json_read import (
    WireError,
    deny_unknown,
    expect_object,
    read_string,
    read_u32,
    required,
    struct_object,
)

from hostkeeper_decide.consts import FORMAT_ROLES, MAX_COUNT
from hostkeeper_decide.ordered import SMap


def default_max_updating(role: String) -> Int:
    """The `max_updating` of a role the state names no limit for: 2 for `daemon` and `mac-daemon`, else 1."""
    if role == "daemon" or role == "mac-daemon":
        return 2
    return 1


struct RoleLimits(Copyable, Equatable, Movable):
    """A count per role: the `max_updating` or the `min_up` of a desired state."""

    var _limits: SMap[Int]

    def __init__(out self):
        """No role named."""
        self._limits = SMap[Int]()

    @staticmethod
    def from_pairs(roles: List[String], counts: List[Int]) -> Self:
        """The limits that name `roles[i]` as `counts[i]`, as `RoleLimits::from([(role, n), ...])`."""
        var out = Self()
        for i in range(len(roles)):
            out._limits.put(roles[i], counts[i])
        return out^

    @staticmethod
    def max_updating_default() -> Self:
        """The default `max_updating`: the four roles of the format, each at its default."""
        var out = Self()
        var roles = FORMAT_ROLES()
        for i in range(len(roles)):
            out._limits.put(roles[i], default_max_updating(roles[i]))
        return out^

    def get(self, role: String) -> Optional[Int]:
        """The limit named for `role`, if one is."""
        return self._limits.get(role)

    def set(mut self, role: String, n: Int):
        """Names the limit of `role` as `n`."""
        self._limits.put(role, n)

    def roles(self) -> List[String]:
        """The roles named, in name order."""
        return self._limits.keys()

    def max_updating_of(self, role: String) -> Int:
        """The `max_updating` of `role`: the one named, else the default of the role."""
        var found = self._limits.get(role)
        if found:
            return found.value()
        return default_max_updating(role)

    def largest(self) -> Int:
        """The largest count named, 0 when none is."""
        var out = 0
        for i in range(len(self._limits)):
            if self._limits.value_at(i) > out:
                out = self._limits.value_at(i)
        return out

    def min_up_of(self, role: String) -> Int:
        """The `min_up` of `role`: the one named, else 0."""
        var found = self._limits.get(role)
        if found:
            return found.value()
        return 0

    def __eq__(self, other: Self) -> Bool:
        if len(self._limits) != len(other._limits):
            return False
        for i in range(len(self._limits)):
            if self._limits.key_at(i) != other._limits.key_at(i):
                return False
            if self._limits.value_at(i) != other._limits.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DesiredError(Copyable, Equatable, Movable, Writable):
    """Why a desired state is refused (`DesiredError`): `Malformed` with the text of what is wrong, or a count over
    `MAX_COUNT`."""

    comptime MALFORMED: Int = 0
    """The state is malformed: `text` says what is wrong."""
    comptime COUNT: Int = 1
    """A count is over `MAX_COUNT`."""

    var kind: Int
    """`MALFORMED` or `COUNT`."""
    var text: String
    """What is wrong (empty for `COUNT`)."""

    def __init__(out self, text: String):
        """A malformed state, `text` saying what is wrong."""
        self.kind = Self.MALFORMED
        self.text = text.copy()

    @staticmethod
    def count() -> Self:
        """A count over `MAX_COUNT`."""
        var out = Self(String())
        out.kind = Self.COUNT
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.COUNT:
            writer.write("a count is over ", MAX_COUNT)
        else:
            writer.write("the desired state is malformed: ", self.text)


struct Desired(Copyable, Movable):
    """The desired state of one service."""

    var version: Version
    """The version every host of the service should run."""
    var max_updating: RoleLimits
    """The most hosts of a role that may update at once."""
    var min_up: RoleLimits
    """The fewest hosts of a role that must stay up."""
    var release_digest: Optional[PackageDigest]
    """The digest of the package the version was set with, if one was."""
    var release_index: Optional[String]
    """The digest of the release index the version was set with, if one was; exclusive with `release_digest`."""

    def __init__(out self, var version: Version, var max_updating: RoleLimits, var min_up: RoleLimits):
        """A desired state with no release digest and no release index."""
        self.version = version^
        self.max_updating = max_updating^
        self.min_up = min_up^
        self.release_digest = Optional[PackageDigest]()
        self.release_index = Optional[String]()

    @staticmethod
    def parse(text: String) raises DesiredError -> Self:
        """The desired state of the JSON `text`: its `version`, an optional `max_updating` (the default limits when
        absent, the format's four roles filled in) and a `min_up`, checked as `Desired::parse` checks them. Raises
        `DesiredError`."""
        var doc: JsonValue
        try:
            doc = parse_json_value(text)
        except e:
            raise DesiredError(String(e))
        var out: Self
        try:
            out = _read(doc)
        except e:
            raise DesiredError(e.text)
        out.checked()
        return out^

    def checked(self) raises DesiredError:
        """Refuses a state that is not acceptable: a package digest beside a release index, a limit key that is no
        role name, or a count over `MAX_COUNT`."""
        if self.release_digest and self.release_index:
            raise DesiredError("release_digest and release_index are exclusive")
        var roles = self.max_updating.roles()
        for i in range(len(roles)):
            if not _is_role_name(roles[i]):
                raise DesiredError(debug_str(roles[i]) + " is not a role name")
        roles = self.min_up.roles()
        for i in range(len(roles)):
            if not _is_role_name(roles[i]):
                raise DesiredError(debug_str(roles[i]) + " is not a role name")
        if self.max_updating.largest() > MAX_COUNT or self.min_up.largest() > MAX_COUNT:
            raise DesiredError.count()


def _is_role_name(name: String) -> Bool:
    """Whether `name` can name a role: the grammar of a role name."""
    try:
        _ = RoleName.parse(name)
        return True
    except:
        return False


def _read_limits(value: JsonValue, defaults: Bool) raises WireError -> RoleLimits:
    """The limits a JSON map names (a key named twice keeps its last value); with `defaults` the format's four roles
    the map does not name are filled in with their defaults."""
    expect_object(value, "a map")
    var out = RoleLimits()
    for i in range(value.num_members()):
        var key = String()
        var item: JsonValue
        try:
            key = value.key_at(i)
            item = value.value_at(i)
        except e:  # Neither raises: `i` is below the object's length.
            raise WireError(String(e))
        out.set(key, Int(read_u32(item)))
    if defaults:
        var roles = FORMAT_ROLES()
        for i in range(len(roles)):
            if not out.get(roles[i]):
                out.set(roles[i], default_max_updating(roles[i]))
    return out^


def _read_digest(value: JsonValue) raises WireError -> PackageDigest:
    """A digest as the registry reads it: a string of 64 lowercase hex characters."""
    var found = PackageDigest.parse(read_string(value))
    if not found:
        raise WireError("a digest is 64 lowercase hex characters")
    return found.take()


def _read_index(value: JsonValue) raises WireError -> String:
    """The digest of a release index record, `{"digest": ..., "packages": {platform: digest}}`: the packages are
    read and checked, and only the digest is kept."""
    var record = struct_object(value, "struct IndexRecord", "digest packages", True)
    var fields = List[String]()
    fields.append("digest")
    fields.append("packages")
    deny_unknown(record, fields)
    var digest = _read_digest(required(record, "digest", True))
    var packages = required(record, "packages", True)
    expect_object(packages, "a map")
    for i in range(packages.num_members()):
        var key = String()
        var item: JsonValue
        try:
            key = packages.key_at(i)
            item = packages.value_at(i)
        except e:  # Neither raises: `i` is below the object's length.
            raise WireError(String(e))
        if key != "linux-x86_64" and key != "linux-arm64" and key != "macos-arm64":
            raise WireError(
                debug_str(key) + " is not a platform: one of linux-x86_64, linux-arm64, macos-arm64"
            )
        _ = _read_digest(item)
    return digest.as_str()


def _read(doc: JsonValue) raises WireError -> Desired:
    """The state a parsed JSON document is, as serde's derived reader reads it: the members in the document's order,
    an unknown one refused as it is met, then a missing `version` or `min_up`."""
    var obj = struct_object(doc, "struct Desired", "version max_updating? min_up release_digest? release_index?", True)
    var known = List[String]()
    known.append("version")
    known.append("max_updating")
    known.append("min_up")
    known.append("release_digest")
    known.append("release_index")
    var version = Optional[Version]()
    var max_updating = RoleLimits.max_updating_default()
    var min_up = Optional[RoleLimits]()
    var digest = Optional[PackageDigest]()
    var index = Optional[String]()
    var seen = List[String]()
    for i in range(obj.num_members()):
        var key = String()
        var item: JsonValue
        try:
            key = obj.key_at(i)
            item = obj.value_at(i)
        except e:  # Neither raises: `i` is below the object's length.
            raise WireError(String(e))
        var probe = JsonValue.empty_object()
        try:
            probe.set_member(key.copy(), JsonValue.null())
        except e:  # Neither raises: `probe` is an object.
            raise WireError(String(e))
        deny_unknown(probe, known)
        for j in range(len(seen)):
            if seen[j] == key:
                raise WireError(String("duplicate field `") + key + "`")
        seen.append(key)
        if key == "version":
            version = Optional[Version](Version.from_json(item))
        elif key == "max_updating":
            max_updating = _read_limits(item, True)
        elif key == "min_up":
            min_up = Optional[RoleLimits](_read_limits(item, False))
        elif key == "release_digest":
            if not item.is_null():
                digest = Optional[PackageDigest](_read_digest(item))
        else:
            if not item.is_null():
                index = Optional[String](_read_index(item))
    if not version:
        raise WireError("missing field `version`")
    if not min_up:
        raise WireError("missing field `min_up`")
    var out = Desired(version.take(), max_updating^, min_up.take())
    out.release_digest = digest^
    out.release_index = index^
    return out^
