# =============================================================================
# cluster.mojo -- the packages of every group at the last take of the lock, and the order they wait in.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/queue.rs: `Entry` (here
# `ClusterEntry`), `Cluster` with `refreshed`, `stamp_of`, `order`, `in_group`, `of` and
# `is_empty`, and the order key of an entry. What reads the entries through the fleet (`live_others`,
# `is_live`, `ahead_of`, `orderable`) is the queue module's, which sits above the plan.
# An empty cluster is a coordinator with no groups.
# =============================================================================

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap, SSet, pair_key
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import GroupName


def _package_of(key: String) -> String:
    """The group and the name of an entry key, without its version: the key up to its last NUL."""
    var bytes = key.as_bytes()
    var last = -1
    for i in range(len(bytes)):
        if Int(bytes[i]) == 0:
            last = i
    if last < 0:
        return String()
    return String(key[byte=0:last])


struct ClusterEntry(Copyable, Movable):
    """One package of a group (or of the rollout file) and what it wants."""

    var def_: ServiceDef
    """The definition of the package."""
    var want: Optional[Desired]
    """Its desired state, if it has one."""
    var at_unix: UInt64
    """When the desired state was set, in seconds since the epoch."""
    var set_seq: Optional[Int]
    """The sequence number of the set that made the desired state, if known."""

    def __init__(out self, var def_: ServiceDef, var want: Optional[Desired]):
        """An entry set at unix time 0 with no sequence number."""
        self.def_ = def_^
        self.want = want^
        self.at_unix = 0
        self.set_seq = Optional[Int]()

    def key(self) -> String:
        """The key of the entry: the group of its definition (empty for none), its name and its desired version
        (empty for none), as the texts of a triple joined by NULs."""
        var group = String()
        if self.def_.scope:
            group = self.def_.scope.value().group.as_str()
        var version = String()
        if self.want:
            version = self.want.value().version.as_str()
        return pair_key(pair_key(group, self.def_.name), version)


struct ClusterOrder(Copyable, Equatable, Movable):
    """The order entries wait in: by sequence number (none first), then the time the cluster first saw them, then the
    unix time of the set, then the group, then the higher priority first, then the name (queue.rs `Order`)."""

    var set_seq: Optional[Int]
    var stamp: Int
    var at_unix: UInt64
    var group: String
    var neg_priority: Int
    var name: String

    def __init__(
        out self,
        set_seq: Optional[Int],
        stamp: Int,
        at_unix: UInt64,
        group: String,
        neg_priority: Int,
        name: String,
    ):
        self.set_seq = set_seq
        self.stamp = stamp
        self.at_unix = at_unix
        self.group = group.copy()
        self.neg_priority = neg_priority
        self.name = name.copy()

    def compare(self, other: Self) -> Int:
        """-1, 0 or 1 as the tuple of the Rust order compares."""
        if Bool(self.set_seq) != Bool(other.set_seq):
            if not self.set_seq:
                return -1
            return 1
        if self.set_seq and self.set_seq.value() != other.set_seq.value():
            if self.set_seq.value() < other.set_seq.value():
                return -1
            return 1
        if self.stamp != other.stamp:
            if self.stamp < other.stamp:
                return -1
            return 1
        if self.at_unix != other.at_unix:
            if self.at_unix < other.at_unix:
                return -1
            return 1
        if self.group != other.group:
            if self.group < other.group:
                return -1
            return 1
        if self.neg_priority != other.neg_priority:
            if self.neg_priority < other.neg_priority:
                return -1
            return 1
        if self.name != other.name:
            if self.name < other.name:
                return -1
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.compare(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self.compare(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self.compare(other) < 0


struct Cluster(Copyable, Movable):
    """The packages of every group at the last take of the lock."""

    var entries: List[ClusterEntry]
    """The entries, in the order the caller gave."""
    var stamps: SMap[Int]
    """Per entry key, when the cluster first saw it."""

    def __init__(out self):
        """No entries."""
        self.entries = List[ClusterEntry]()
        self.stamps = SMap[Int]()

    def is_empty(self) -> Bool:
        """Whether the cluster holds no entry."""
        return len(self.entries) == 0

    def refreshed(self, var entries: List[ClusterEntry], now: Int) -> Self:
        """The cluster of `entries` at `now`: an entry keeps the time it was first seen, a new one is stamped `now`,
        and a package that wants no version for a moment keeps its place for the version it wanted."""
        var next = Self()
        var absent = SSet()
        for i in range(len(entries)):
            var key = entries[i].key()
            var seen = self.stamps.get(key)
            next.stamps.put(key, seen.or_else(now))
            if not entries[i].want:
                _ = absent.add(_package_of(key))
        for i in range(len(self.stamps)):
            var key = self.stamps.key_at(i)
            if absent.contains(_package_of(key)) and not next.stamps.contains(key):
                next.stamps.put(key, self.stamps.value_at(i))
        next.entries = entries^
        return next^

    def stamp_of(self, entry: ClusterEntry) -> Int:
        """When the cluster first saw `entry`; 0 for one it never saw."""
        return self.stamps.get(entry.key()).or_else(0)

    def order(self, entry: ClusterEntry) -> ClusterOrder:
        """The place of `entry` in the queue."""
        var group = String()
        if entry.def_.scope:
            group = entry.def_.scope.value().group.as_str()
        return ClusterOrder(
            entry.set_seq,
            self.stamp_of(entry),
            entry.at_unix,
            group,
            -entry.def_.priority,
            entry.def_.name,
        )

    def in_group(self, group: GroupName) -> List[ClusterEntry]:
        """The entries made for `group`."""
        var out = List[ClusterEntry]()
        for i in range(len(self.entries)):
            if self.entries[i].def_.scope:
                if self.entries[i].def_.scope.value().group == group:
                    out.append(self.entries[i].copy())
        return out^

    def of(self, name: String) -> List[ClusterEntry]:
        """The entries of the package `name`."""
        var out = List[ClusterEntry]()
        for i in range(len(self.entries)):
            if self.entries[i].def_.name == name:
                out.append(self.entries[i].copy())
        return out^
