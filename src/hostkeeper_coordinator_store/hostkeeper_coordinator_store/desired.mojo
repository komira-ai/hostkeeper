# =============================================================================
# desired.mojo -- the desired state of a service, and what the store holds of the desired state.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/desired.rs: `Desired` (the version every host should run, the per-role
# limits, and the digest or index record of the release; `deny_unknown_fields`) with its serde forms, `Desired::parse`
# and `Desired::checked`, and `Held`, what the store holds (the desired state by service, the registries of digests, the
# write records, the releases, the repository registry, the host groups and the numbers each version was set under)
# with `Held::insert` and the entry of a service as the file writes it (`Held::entry`, desired_file.rs).
#
# Not ported (service logic the store does not call): `DesiredStore` and its staging (desired_edit.rs,
# desired_groups.rs), `Desired::parse_request_for` / `parse_request_noting` / `refuse_unnamed` and `index_checked` (the
# request of `POST /v1/desired`, which needs the services of the rollout file), `Desired::release` / `set_release`,
# and the state file's own error `StoreError` and its writes (the files backend is not ported).
#
# `Held::seqs` is a `BTreeMap<(Option<String>, String), i64>`: `SeqMap`, a sorted list of keys with the group none
# first, then the groups and the services by the bytes of their names, as the tuple's `Ord` does.
# =============================================================================

from json import JsonValue
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    member,
    parse_document,
    present,
    struct_object,
)
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Registry
from hostkeeper_coordinator_store.releases import Books
from hostkeeper_coordinator_store.repositories import Registry as RepositoryRegistry
from hostkeeper_coordinator_store.role_limits import RoleLimits, check_limits
from hostkeeper_coordinator_store.write_record import WriteRecord


def _version_of(value: JsonValue) raises JsonError -> Version:
    """The version a JSON string holds, refused with the text of the version's own error."""
    try:
        return Version.from_json(value)
    except e:
        raise JsonError(String(e))


def _same_digest(a: Optional[Digest], b: Optional[Digest]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    return not b


def _same_index(a: Optional[IndexRecord], b: Optional[IndexRecord]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    return not b


struct Desired(Copyable, Equatable, Movable):
    """The desired state of one service. `deny_unknown_fields`."""

    var version: Version
    """The version every host should run. An older one than the hosts run is a rollback."""
    var max_updating: RoleLimits
    """The per-role limit on hosts updating at once; the format's four roles are filled in on read."""
    var min_up: RoleLimits
    """The minimum number of hosts of a role that stay up."""
    var release_digest: Optional[Digest]
    """The digest of the package of `version`, as CI set it; none when CI sent none."""
    var release_index: Optional[IndexRecord]
    """The record of the release index of `version`; none when CI sent no index, and never with a `release_digest`."""

    def __init__(
        out self,
        var version: Version,
        var max_updating: RoleLimits,
        var min_up: RoleLimits,
        var release_digest: Optional[Digest],
        var release_index: Optional[IndexRecord],
    ):
        self.version = version^
        self.max_updating = max_updating^
        self.min_up = min_up^
        self.release_digest = release_digest^
        self.release_index = release_index^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The state a JSON object (or the array of its fields) holds, as the derived `Deserialize` reads it: an
        unknown member is refused, `max_updating` is its default when absent and has the format's four roles filled
        in, `release_digest` and `release_index` are none when absent or null. `strict` as in `_json.mojo`. The state is
        not checked (`checked`)."""
        var obj = struct_object(
            value, "struct Desired", "version max_updating? min_up release_digest? release_index?", strict
        )
        deny_unknown(obj, field_names("version max_updating min_up release_digest release_index"))
        var version_found = member(obj, "version", strict)
        var max_found = member(obj, "max_updating", strict)
        var min_found = member(obj, "min_up", strict)
        var digest_found = present(obj, "release_digest", strict)
        var index_found = present(obj, "release_index", strict)
        var version = Optional[Version]()
        if version_found:
            version = Optional[Version](_version_of(version_found.value()))
        var max_updating = RoleLimits.max_updating_default()
        if max_found:
            max_updating = RoleLimits.read_max_updating(max_found.value())
        var min_up = Optional[RoleLimits]()
        if min_found:
            min_up = Optional[RoleLimits](RoleLimits.from_json(min_found.value()))
        var release_digest = Optional[Digest]()
        if digest_found:
            release_digest = Optional[Digest](Digest.from_json(digest_found.value()))
        var release_index = Optional[IndexRecord]()
        if index_found:
            release_index = Optional[IndexRecord](IndexRecord.from_json(index_found.value(), strict))
        if not version:
            raise JsonError("missing field `version`")
        if not min_up:
            raise JsonError("missing field `min_up`")
        return Self(version.take(), max_updating^, min_up.take(), release_digest^, release_index^)

    def put_members(self, mut writer: ObjectWriter):
        """Puts the members of the state, in the order serde writes them: `version`, `max_updating` (the format's
        roles first), `min_up` (`storage` and `frontend` named), then `release_digest` and `release_index` when there
        is one."""
        writer.put("version", self.version.to_json())
        writer.put("max_updating", self.max_updating.write_max_updating())
        writer.put("min_up", self.min_up.write_min_up())
        if self.release_digest:
            writer.put("release_digest", self.release_digest.value().to_json())
        if self.release_index:
            writer.put("release_index", self.release_index.value().to_json())

    def to_json(self) -> JsonValue:
        """The state as serde writes it."""
        var writer = ObjectWriter(False)
        self.put_members(writer)
        return writer^.build()

    @staticmethod
    def parse(text: String) raises DesiredError -> Self:
        """The desired state in `text`, the single state of the state file: read as serde reads the text itself, then
        checked. A text that does not read is `Malformed` with serde's words (komira's text for a text that is no
        JSON)."""
        var desired: Self
        try:
            desired = Self.from_json(parse_document(text), True)
        except e:
            raise DesiredError.malformed(e.text)
        desired.checked()
        return desired^

    def checked(self) raises DesiredError:
        """Whether the state is acceptable: no package digest beside a release index, every limit key a role name, and
        every count within `MAX_COUNT`."""
        if self.release_digest and self.release_index:
            raise DesiredError.malformed("release_digest and release_index are exclusive")
        check_limits(self.max_updating, self.min_up)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.max_updating == other.max_updating
            and self.min_up == other.min_up
            and _same_digest(self.release_digest, other.release_digest)
            and _same_index(self.release_index, other.release_index)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SeqKey(Copyable, Equatable, Movable):
    """A key of `Held::seqs`: the group (none for an ungrouped service) and the service."""

    var group: Optional[String]
    var service: String

    def __init__(out self, var group: Optional[String], var service: String):
        self.group = group^
        self.service = service^

    def __eq__(self, other: Self) -> Bool:
        if self.service != other.service:
            return False
        if self.group:
            return Bool(other.group) and self.group.value() == other.group.value()
        return not other.group

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _compare(a: SeqKey, b: SeqKey) -> Int:
    """The order of `(Option<String>, String)`: none before some, then the bytes of the group, then of the service.
    -1, 0 or 1."""
    if a.group:
        if not b.group:
            return 1
        if key_less(a.group.value(), b.group.value()):
            return -1
        if key_less(b.group.value(), a.group.value()):
            return 1
    elif b.group:
        return -1
    if key_less(a.service, b.service):
        return -1
    if key_less(b.service, a.service):
        return 1
    return 0


struct SeqMap(Copyable, Equatable, Movable, Sized):
    """`BTreeMap<(Option<String>, String), i64>`: the number each desired version was set under, by (group, service),
    in key order."""

    var _keys: List[SeqKey]
    var _values: List[Int64]

    def __init__(out self):
        self._keys = List[SeqKey]()
        self._values = List[Int64]()

    def __len__(self) -> Int:
        return len(self._keys)

    def is_empty(self) -> Bool:
        return len(self._keys) == 0

    def _find(self, key: SeqKey) -> Int:
        """The index of the first key that is not below `key`."""
        var low = 0
        var high = len(self._keys)
        while low < high:
            var middle = (low + high) // 2
            if _compare(self._keys[middle], key) < 0:
                low = middle + 1
            else:
                high = middle
        return low

    def get(self, group: Optional[String], service: String) -> Optional[Int64]:
        """The number of (`group`, `service`), if it has one."""
        var key = SeqKey(group.copy(), service.copy())
        var at = self._find(key)
        if at < len(self._keys) and _compare(self._keys[at], key) == 0:
            return Optional[Int64](self._values[at])
        return Optional[Int64]()

    def insert(mut self, group: Optional[String], service: String, n: Int64) -> Optional[Int64]:
        """Sets the number of (`group`, `service`); returns the number it had."""
        var key = SeqKey(group.copy(), service.copy())
        var at = self._find(key)
        if at < len(self._keys) and _compare(self._keys[at], key) == 0:
            var old = self._values[at]
            self._values[at] = n
            return Optional[Int64](old)
        self._keys.insert(at, key^)
        self._values.insert(at, n)
        return Optional[Int64]()

    def remove(mut self, group: Optional[String], service: String) -> Optional[Int64]:
        """Drops the number of (`group`, `service`); returns the number it had."""
        var key = SeqKey(group.copy(), service.copy())
        var at = self._find(key)
        if at < len(self._keys) and _compare(self._keys[at], key) == 0:
            var old = self._values[at]
            _ = self._keys.pop(at)
            _ = self._values.pop(at)
            return Optional[Int64](old)
        return Optional[Int64]()

    def key_at(self, i: Int) -> SeqKey:
        """The `i`-th key, in key order."""
        return self._keys[i].copy()

    def value_at(self, i: Int) -> Int64:
        """The number of the `i`-th key."""
        return self._values[i]

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys and self._values == other._values

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Held(Copyable, Equatable, Movable):
    """What the store holds: the desired state of each service, and the registry of digests of each, and the parts that
    sit beside them."""

    var desired: OrderedMap[Desired]
    """The desired state, by service."""
    var digests: OrderedMap[Registry]
    """The registry of digests, by service; a service with none is not listed."""
    var records: OrderedMap[WriteRecord]
    """How each service's writes are recorded; a service never written is not listed."""
    var releases: Books
    """The releases each service's versions were set with; a service with none is not listed."""
    var repositories: RepositoryRegistry
    """The registry of package repositories; the default registry (generation 0, none) when none was put."""
    var host_groups: HostGroups
    """The host groups and their desired versions."""
    var seqs: SeqMap
    """The number each desired version was set under, by (group, service); a row with no number is not listed."""

    def __init__(out self):
        """Nothing held (`Held::default`)."""
        self.desired = OrderedMap[Desired]()
        self.digests = OrderedMap[Registry]()
        self.records = OrderedMap[WriteRecord]()
        self.releases = Books()
        self.repositories = RepositoryRegistry()
        self.host_groups = HostGroups()
        self.seqs = SeqMap()

    def insert(mut self, name: String, var desired: Desired, var digests: Registry):
        """Holds the state of `name`, and its registry when that holds any (`Held::insert`)."""
        _ = self.desired.insert(name, desired^)
        if not digests.is_empty():
            _ = self.digests.insert(name, digests^)

    def entry_json(self, name: String, desired: Desired) -> JsonValue:
        """The entry of `name`, whose state is `desired`, as the file writes it (`Held::entry`): the state's members,
        then `digests` when the service's registry holds any."""
        var writer = ObjectWriter(False)
        desired.put_members(writer)
        var registry = self.digests.get(name)
        if registry and not registry.value().is_empty():
            writer.put("digests", registry.value().to_json())
        return writer^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.desired == other.desired
            and self.digests == other.digests
            and self.records == other.records
            and self.releases == other.releases
            and self.repositories == other.repositories
            and self.host_groups == other.host_groups
            and self.seqs == other.seqs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
