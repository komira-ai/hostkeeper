# =============================================================================
# role_limits.mojo -- the per-role limits of a desired state, and how the state's file reads and writes them.
# =============================================================================
#
# The port of `RoleLimits` and its constants (`FORMAT_ROLES`, `FORMAT_MIN_UP`, `is_role_name`, `default_max_updating`)
# of crates/hostkeeper-coordinator/src/desired.rs, of the whole of desired_limits.rs (`read_max_updating`,
# `write_max_updating`, `write_min_up`, `min_up_written`), and of the limits half of `Desired::checked` (every key a
# role name, every count within `MAX_COUNT`).
#
# A `RoleLimits` is a number per role name (`BTreeMap<String, u32>`, serde-transparent: a JSON object of counts). The
# state file writes `max_updating` with the format's four roles first, in the order of `FORMAT_ROLES`, then the other
# roles by name; it writes `min_up` with `storage` and `frontend` named (0 when the state sets none) first, in the
# order of `FORMAT_MIN_UP`, then the others by name. It reads `max_updating` with the four roles filled in with their
# defaults (1, 1, 2, 2).
#
# Not ported (service logic the store does not call): `RoleLimits::retain` (dropping the limits of roles a service
# does not have), `From<[(&str, u32); N]>` and `iter`.
# =============================================================================

from json import JsonValue
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    expect_object,
    member,
    read_u32,
)
from hostkeeper_coordinator_store.errors import MAX_COUNT, DesiredError
from hostkeeper_coordinator_store.ordered import OrderedMap


def FORMAT_ROLES() -> List[String]:
    """`desired::FORMAT_ROLES`: the `max_updating` keys the format fills in on read and writes first, in this order."""
    var out = List[String]()
    out.append("frontend")
    out.append("storage")
    out.append("daemon")
    out.append("mac-daemon")
    return out^


def FORMAT_MIN_UP() -> List[String]:
    """`desired::FORMAT_MIN_UP`: the `min_up` keys the format names in every state it writes, first, in this order."""
    var out = List[String]()
    out.append("storage")
    out.append("frontend")
    return out^


def is_role_name(name: String) -> Bool:
    """Whether `name` can name a role: the grammar of a role name (`RoleName.parse`)."""
    try:
        _ = RoleName.parse(name)
        return True
    except:
        return False


def default_max_updating(role: String) -> UInt32:
    """How many hosts of `role` update at once when nothing says: 2 for `daemon` and `mac-daemon`, 1 for any other."""
    if role == "daemon" or role == "mac-daemon":
        return 2
    return 1


def object_keys(obj: JsonValue) -> List[String]:
    """The member names of the JSON object `obj`, in file order, a name written twice listed twice (`member` with
    `strict` false gives the last value of each)."""
    var keys = List[String]()
    for i in range(obj.num_members()):
        try:
            keys.append(obj.key_at(i))
        except:
            continue
    return keys^


struct RoleLimits(Copyable, Equatable, Movable, Sized, Writable):
    """A number per role name: the limit on hosts updating at once, or the minimum that stays up. Its keys are in the
    order of their bytes (`BTreeMap`)."""

    var _map: OrderedMap[UInt32]

    def __init__(out self):
        """No role named."""
        self._map = OrderedMap[UInt32]()

    @staticmethod
    def max_updating_default() -> Self:
        """The limits of a state that says none: one frontend and one storage host, two daemons and two Macs at a
        time."""
        var out = Self()
        var roles = FORMAT_ROLES()
        for i in range(len(roles)):
            _ = out._map.insert(roles[i], default_max_updating(roles[i]))
        return out^

    def __len__(self) -> Int:
        """How many roles it names."""
        return len(self._map)

    def get(self, role: String) -> Optional[UInt32]:
        """What the map says of `role`, if it names it."""
        return self._map.get(role)

    def set(mut self, role: String, n: UInt32):
        """Sets the number of `role`."""
        _ = self._map.insert(role, n)

    def roles(self) -> List[String]:
        """Every role the map names, in role-name order."""
        return self._map.keys()

    def max_updating_of(self, role: String) -> UInt32:
        """How many hosts of `role` may update at once: the map's number, else the default (2 for the daemon roles,
        1 for any other)."""
        var found = self._map.get(role)
        if found:
            return found.value()
        return default_max_updating(role)

    def min_up_of(self, role: String) -> UInt32:
        """How many hosts of `role` must stay up: the map's number, else none."""
        var found = self._map.get(role)
        if found:
            return found.value()
        return 0

    def ordered(self, legacy: List[String]) -> List[String]:
        """The names: those of `legacy` that the map names first, in the order of `legacy`, then the others by name."""
        var out = List[String]()
        for i in range(len(legacy)):
            if self._map.contains(legacy[i]):
                out.append(legacy[i].copy())
        for i in range(len(self._map)):
            var key = self._map.key_at(i)
            var listed = False
            for j in range(len(legacy)):
                if legacy[j] == key:
                    listed = True
            if not listed:
                out.append(key^)
        return out^

    def min_up_written(self) -> Self:
        """The minimums as the format writes them: `storage` and `frontend` named, 0 when not set."""
        var written = self.copy()
        var roles = FORMAT_MIN_UP()
        for i in range(len(roles)):
            if not written._map.contains(roles[i]):
                _ = written._map.insert(roles[i], 0)
        return written^

    def retain(mut self, legacy: List[String], roles: List[String]) -> List[String]:
        """Drops the limits for roles that are neither in `legacy` nor in `roles` (the roles the service has), and returns
        their names, in key order (`RoleLimits::retain`)."""
        var dropped = List[String]()
        var keys = self._map.keys()
        for i in range(len(keys)):
            var kept = False
            for j in range(len(legacy)):
                if legacy[j] == keys[i]:
                    kept = True
            for j in range(len(roles)):
                if roles[j] == keys[i]:
                    kept = True
            if not kept:
                _ = self._map.remove(keys[i])
                dropped.append(keys[i].copy())
        return dropped^

    def unnamed_role(self) -> Optional[String]:
        """The first key, in key order, that is no role name."""
        for i in range(len(self._map)):
            var key = self._map.key_at(i)
            if not is_role_name(key):
                return Optional[String](key^)
        return Optional[String]()

    def over_cap(self) -> Bool:
        """Whether any count is over `MAX_COUNT`."""
        for i in range(len(self._map)):
            if self._map.value_at(i) > MAX_COUNT:
                return True
        return False

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The limits a JSON object of counts holds, as the derived `Deserialize` of `BTreeMap<String, u32>` reads
        them: ``invalid type: ..., expected a map`` for another value, a count that is no `u32` refused as serde
        refuses it, a name written twice its last count. The keys are not checked here."""
        expect_object(value, "a map")
        var out = Self()
        var keys = object_keys(value)
        for i in range(len(keys)):
            var found = member(value, keys[i], False)
            _ = out._map.insert(keys[i], read_u32(found.take()))
        return out^

    @staticmethod
    def read_max_updating(value: JsonValue) raises JsonError -> Self:
        """`max_updating` as the state file reads it: the limits as written, with each of `FORMAT_ROLES` that is not
        named filled in with its default."""
        var limits = Self.from_json(value)
        var defaults = Self.max_updating_default()
        for i in range(len(defaults._map)):
            var role = defaults._map.key_at(i)
            if not limits._map.contains(role):
                _ = limits._map.insert(role, defaults._map.value_at(i))
        return limits^

    def _write_in_order(self, legacy: List[String]) -> JsonValue:
        var w = ObjectWriter(False)
        var roles = self.ordered(legacy)
        for i in range(len(roles)):
            var found = self._map.get(roles[i])
            if found:
                w.put_u32(roles[i], found.value())
        return w^.build()

    def write_max_updating(self) -> JsonValue:
        """The limits in the order the format writes `max_updating`: `FORMAT_ROLES` first, then the others by name."""
        return self._write_in_order(FORMAT_ROLES())

    def write_min_up(self) -> JsonValue:
        """The minimums in the order the format writes `min_up`: `storage` and `frontend` named (0 when not set)
        first, then the others by name."""
        return self.min_up_written()._write_in_order(FORMAT_MIN_UP())

    def to_json(self) -> JsonValue:
        """The limits as a JSON object in key order (what `collect::<serde_json::Map<_, _>>()` of the entries writes,
        as the store's replaced minimums are)."""
        var w = ObjectWriter(True)
        for i in range(len(self._map)):
            w.put_u32(self._map.key_at(i), self._map.value_at(i))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self._map == other._map

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("{")
        for i in range(len(self._map)):
            if i > 0:
                writer.write(", ")
            writer.write(debug_str(self._map.key_at(i)), ": ", self._map.value_at(i))
        writer.write("}")


def check_limits(max_updating: RoleLimits, min_up: RoleLimits) raises DesiredError:
    """The limits half of `Desired::checked`: every key of `max_updating` then of `min_up` a role name (``"X" is not
    a role name`` as the desired state's `Malformed`), then every count of both within `MAX_COUNT` (`Count`)."""
    var bad = max_updating.unnamed_role()
    if not bad:
        bad = min_up.unnamed_role()
    if bad:
        raise DesiredError.malformed(debug_str(bad.value()) + " is not a role name")
    if max_updating.over_cap() or min_up.over_cap():
        raise DesiredError.count()
