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
# Also ported, for the desired-state store (desired_store.mojo): `Desired.parse_request_for` / `parse_request_noting`
# (the request of `POST /v1/desired`, which names a service of the rollout file: `Requested`), `refuse_unnamed` and
# `index_checked`, `Desired.release` / `set_release`, and `Held.digests_of` / `record_of`. Not ported: the staging of
# groups (desired_groups.rs, the fleet's), and the state file's own writes (the files backend is not ported).
#
# Differences from the Rust code: the body is a `String`, and `parse_request_for` / `parse_request_noting` answer a
# `Requested` (the service, the state and the names of the roles dropped) where Rust answers a tuple of different
# lengths; the warning the Rust code logs for a drop is logged here too (komira `log`).
#
# `Held::seqs` is a `BTreeMap<(Option<String>, String), i64>`: `SeqMap`, a sorted list of keys with the group none
# first, then the groups and the services by the bytes of their names, as the tuple's `Ord` does.
# =============================================================================

from crypto import hex_lower, sha256
from json import JsonValue
from log import ArgStr, Field, warn

from hostkeeper_decide.services import Services
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    invalid_type,
    member,
    parse_document,
    present,
    struct_object,
)
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Registry, Release
from hostkeeper_coordinator_store.state_json import key_at, value_at
from hostkeeper_coordinator_store.releases import Books
from hostkeeper_coordinator_store.repositories import Registry as RepositoryRegistry
from hostkeeper_coordinator_store.role_limits import FORMAT_MIN_UP, FORMAT_ROLES, RoleLimits, check_limits, object_keys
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

    @staticmethod
    def parse_request_for(
        text: String, services: Services, legacy: Optional[String]
    ) raises DesiredError -> Requested:
        """The service and desired state of a `POST /v1/desired` body: the state's fields and an optional `service` (absent
        means `legacy`, the coordinator's legacy service), for the services of `services`. The body is the one every
        service gets: a limit for a role the service does not have is dropped, so that one body does for all services; the
        format's four roles' keys stay as sent, the form earlier builds read. Raises `DesiredError`; `UNKNOWN_SERVICE` for
        a service `services` lacks."""
        return Self.parse_request_noting(text, services, legacy)

    @staticmethod
    def parse_request_noting(
        text: String, services: Services, legacy: Optional[String]
    ) raises DesiredError -> Requested:
        """`parse_request_for`, also naming the roles whose limits were dropped because the service does not have them
        (sorted, each once), which it logs as a warning. A body without `service` is the legacy service's; with no legacy
        service it is malformed."""
        var doc: JsonValue
        try:
            doc = parse_document(text)
        except e:
            raise DesiredError.malformed(e.text)
        if not doc.is_object():
            raise DesiredError.malformed(invalid_type(doc, "a map").text)
        var service: String
        var named = _last(doc, "service")
        if not named:
            if not legacy:
                raise DesiredError.malformed("service is required")
            service = legacy.value().copy()
        elif named.value().is_string():
            service = named.value().text.copy()
        else:
            raise DesiredError.malformed("service is not text")
        var found = services.get(service)
        if not found:
            raise DesiredError.unknown_service()
        var roles = found.value().roles.keys()
        # The index's text and digest are taken out before the strict read, which knows the record's key and must never be
        # handed one: a request cannot write the record.
        var index_text = _last(doc, "release_index")
        var index_digest = _last(doc, "release_index_digest")
        var fields = ObjectWriter(False)
        var has_min_up = False
        var keys = object_keys(doc)
        var done = List[String]()
        for i in range(len(keys)):
            var key = keys[i].copy()
            var seen = False
            for j in range(len(done)):
                if done[j] == key:
                    seen = True
            if seen:
                continue
            done.append(key.copy())
            if key == "service" or key == "release_index" or key == "release_index_digest":
                continue
            has_min_up = has_min_up or key == "min_up"
            var last = _last(doc, key)
            fields.put(key, last.take())
        # `min_up` is optional for every service: it is 0 when CI sends none, and the file written names the format's two
        # keys either way.
        if not has_min_up:
            fields.put("min_up", JsonValue.empty_object())
        var desired: Self
        try:
            desired = Self.from_json(fields^.build(), False)
        except e:
            raise DesiredError.malformed(e.text)
        desired.checked()
        desired.refuse_unnamed(services)
        desired.release_index = index_checked(index_text, index_digest, Bool(desired.release_digest))
        var dropped = desired.max_updating.retain(FORMAT_ROLES(), roles)
        var dropped_min = desired.min_up.retain(FORMAT_MIN_UP(), roles)
        for i in range(len(dropped_min)):
            dropped.append(dropped_min[i].copy())
        var sorted = _sorted_once(dropped)
        if len(sorted) > 0:
            warn["dropped limits for roles the service does not have", "hostkeeper_coordinator_store.desired"](
                Field("service", ArgStr(service.copy())), Field("roles", ArgStr(String(", ").join(sorted)))
            )
        return Requested(service^, desired^, sorted^)

    def refuse_unnamed(self, services: Services) raises DesiredError:
        """Refuses a limits key that is neither a legacy name nor a role of any service, so that a typo is an error and
        not a limit silently lost; one body still serves every service."""
        var defs = services.defs()
        for pass_ in range(2):
            var limits = self.max_updating.copy() if pass_ == 0 else self.min_up.copy()
            var legacy = FORMAT_ROLES() if pass_ == 0 else FORMAT_MIN_UP()
            var map = String("max_updating") if pass_ == 0 else String("min_up")
            var roles = limits.roles()
            for i in range(len(roles)):
                var listed = False
                for j in range(len(legacy)):
                    if legacy[j] == roles[i]:
                        listed = True
                for j in range(len(defs)):
                    if defs[j].roles.contains(roles[i]):
                        listed = True
                if not listed:
                    raise DesiredError.malformed(map + ": " + roles[i] + " is no role of any service")

    def release(self) -> Optional[Release]:
        """What CI registered for the version: the package digest, or the release index."""
        if self.release_digest:
            return Optional[Release](Release.package(self.release_digest.value().copy()))
        if self.release_index:
            return Optional[Release](Release.of_index(self.release_index.value().copy()))
        return Optional[Release]()

    def set_release(mut self, var release: Optional[Release]):
        """The state with `release` as its package digest or release index, and no other."""
        self.release_digest = Optional[Digest]()
        self.release_index = Optional[IndexRecord]()
        if not release:
            return
        var taken = release.take()
        if taken.kind == Release.PACKAGE:
            self.release_digest = Optional[Digest](taken.digest.copy())
        else:
            self.release_index = Optional[IndexRecord](taken.index.copy())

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


struct Requested(Copyable, Movable):
    """What a `POST /v1/desired` body names: the service, its state, and the roles whose limits were dropped."""

    var service: String
    """The service the body is for: its own `service`, or the legacy service."""
    var desired: Desired
    """The state the body sets."""
    var dropped: List[String]
    """The roles whose limits were dropped because the service does not have them: sorted, each once."""

    def __init__(out self, var service: String, var desired: Desired, var dropped: List[String]):
        self.service = service^
        self.desired = desired^
        self.dropped = dropped^


def _last(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of the object `obj`, its last value when it is named twice; none when it is not there."""
    var found = Optional[JsonValue]()
    for i in range(obj.num_members()):
        if key_at(obj, i) == key:
            found = Optional[JsonValue](value_at(obj, i))
    return found^


def _sorted_once(names: List[String]) -> List[String]:
    """`names` sorted by their bytes, each once."""
    var out = List[String]()
    for i in range(len(names)):
        var at = len(out)
        var present_ = False
        for j in range(len(out)):
            if out[j] == names[i]:
                present_ = True
                break
            if key_less(names[i], out[j]):
                at = j
                break
        if not present_:
            out.insert(at, names[i].copy())
    return out^


def _invalid(why: String) -> DesiredError:
    """The refusal `index_invalid`, saying `why`."""
    return DesiredError.index_invalid(why)


def index_checked(
    text: Optional[JsonValue], digest: Optional[JsonValue], has_package_digest: Bool
) raises DesiredError -> Optional[IndexRecord]:
    """The record of the release index a set named by `text` and `digest`, if it named one: none when it named neither.
    `has_package_digest` says that the same set names a package digest. The text is not read, only its SHA-256 is held to
    the digest the set named, in this order, and the first check that fails refuses the set: (1) one of the two keys
    without the other, either not text, or the package digest as well (`index_invalid`); (2) a digest that is not 64
    lowercase hex characters (`index_invalid`); (3) a text whose SHA-256 is not the digest (`index_digest_mismatch`): the
    index was changed or cut on its way. What is kept of an index that passed is its digest alone, with no package."""
    if not text and not digest:
        return Optional[IndexRecord]()
    if not text or not digest:
        raise _invalid("release_index and release_index_digest come together")
    if has_package_digest:
        raise _invalid("release_index is not set with a package digest")
    if not text.value().is_string() or not digest.value().is_string():
        raise _invalid("release_index and its digest are text")
    var parsed: Digest
    try:
        parsed = Digest.parse(digest.value().text)
    except:
        raise _invalid("release_index_digest is not 64 lowercase hex characters")
    var made = hex_lower(Span(sha256(text.value().text.as_bytes())))
    if made != parsed.as_str():
        raise DesiredError.index_digest_mismatch()
    return Optional[IndexRecord](IndexRecord(parsed^))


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

    def digests_of(self, service: String) -> Registry:
        """The registry of `service`: empty for one with none."""
        var found = self.digests.get(service)
        if found:
            return found.take()
        return Registry()

    def record_of(self, service: String) -> WriteRecord:
        """The record of `service`'s writes: the default for one never written."""
        var found = self.records.get(service)
        if found:
            return found.take()
        return WriteRecord()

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
