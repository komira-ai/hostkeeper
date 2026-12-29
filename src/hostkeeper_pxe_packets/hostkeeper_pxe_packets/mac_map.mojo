# =============================================================================
# mac_map.mojo -- the maps keyed by a MAC that the callers pass in: the answer set and the record platforms.
# =============================================================================
#
# The Rust crate takes `BTreeMap<Mac, Option<Platform>>` (the answer set of `dhcp`) and `BTreeMap<Mac, Platform>` (the
# record platforms of `tftp`). `MacMap` is that map: the keys in MAC order, found by binary search, so a lookup costs
# the log of the number of records however many a fleet has. The crate only reads a map it is given.
# =============================================================================

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.mac import Mac


struct MacMap[V: Copyable & Deinitable](Copyable, Movable, Sized):
    """A map from a MAC to `V`, kept in MAC order: Rust's `BTreeMap<Mac, V>`."""

    var _keys: List[Mac]
    var _values: List[Self.V]

    def __init__(out self):
        """An empty map."""
        self._keys = List[Mac]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        """How many MACs."""
        return len(self._keys)

    def _lower_bound(self, mac: Mac) -> Int:
        """The first index whose key is not below `mac`."""
        var low = 0
        var high = len(self._keys)
        while low < high:
            var mid = (low + high) // 2
            if self._keys[mid] < mac:
                low = mid + 1
            else:
                high = mid
        return low

    def contains(self, mac: Mac) -> Bool:
        """Whether the map holds `mac`."""
        var at = self._lower_bound(mac)
        return at < len(self._keys) and self._keys[at] == mac

    def get(self, mac: Mac) -> Optional[Self.V]:
        """A copy of the value of `mac`, if the map holds it."""
        var at = self._lower_bound(mac)
        if at < len(self._keys) and self._keys[at] == mac:
            return Optional[Self.V](self._values[at].copy())
        return Optional[Self.V]()

    def put(mut self, mac: Mac, var value: Self.V):
        """Sets `mac` to `value`, a new key in its place in MAC order, an old one keeping it."""
        var at = self._lower_bound(mac)
        if at < len(self._keys) and self._keys[at] == mac:
            self._values[at] = value^
            return
        self._keys.insert(at, mac)
        self._values.insert(at, value^)


comptime AnswerSet = MacMap[Optional[Platform]]
"""The MACs that may be installed, each with its record's platform (none: the record states none): `dhcp`'s answer set. An
empty set answers nothing."""

comptime RecordPlatforms = MacMap[Platform]
"""The platform of each inventory record that states one, by each of its data MACs: `tftp`'s record platforms."""
