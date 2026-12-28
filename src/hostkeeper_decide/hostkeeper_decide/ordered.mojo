# =============================================================================
# ordered.mojo -- the ordered maps and sets the model keeps its state in.
# =============================================================================
#
# The Rust model keeps its state in `BTreeMap` and `BTreeSet`, and what the decision
# walks (the hosts of a service, the orders, the nodes) is walked in key order. `SMap`
# and `SSet` are those: lists of keys in byte order, found by binary search, so an
# iteration by index visits the keys as Rust's maps do. A key that is a tuple in Rust
# (`(HostId, String)`) is one text here, `pair_key`: the two parts with a NUL between
# them, which no name holds and which sorts below every byte, so the texts compare as
# the tuples do.
#
# Reads copy the value out (`get`, `value_at`); a change to a value in place is a read,
# the change, and `set_at` or `put`.
# =============================================================================


def pair_key(first: String, second: String) -> String:
    """The key of the tuple `(first, second)`: the two texts with a NUL between them. Compared as text, two such keys
    order as the tuples do, since no part holds a NUL."""
    return first + chr(0) + second


def _nul(key: String) -> Int:
    """The byte index of the first NUL of `key`, or -1."""
    var bytes = key.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) == 0:
            return i
    return -1


def pair_first(key: String) -> String:
    """The first part of a `pair_key`."""
    var at = _nul(key)
    if at < 0:
        return key.copy()
    return String(key[byte=0:at])


def pair_second(key: String) -> String:
    """The second part of a `pair_key`."""
    var at = _nul(key)
    if at < 0:
        return String()
    return String(key[byte = at + 1 : key.byte_length()])


def _lower_bound(keys: List[String], key: String) -> Int:
    """The first index whose key is not below `key`."""
    var low = 0
    var high = len(keys)
    while low < high:
        var mid = (low + high) // 2
        if keys[mid] < key:
            low = mid + 1
        else:
            high = mid
    return low


struct SMap[V: Copyable & Deinitable](Copyable, Movable, Sized):
    """A map from text to `V`, kept in key order: Rust's `BTreeMap<String, V>`."""

    var _keys: List[String]
    var _values: List[Self.V]

    def __init__(out self):
        """An empty map."""
        self._keys = List[String]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        """How many keys."""
        return len(self._keys)

    def find(self, key: String) -> Int:
        """The index of `key` in key order, or -1 when the map holds none."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            return at
        return -1

    def contains(self, key: String) -> Bool:
        """Whether the map holds `key`."""
        return self.find(key) >= 0

    def get(self, key: String) -> Optional[Self.V]:
        """A copy of the value of `key`, if the map holds it."""
        var at = self.find(key)
        if at < 0:
            return Optional[Self.V]()
        return Optional[Self.V](self._values[at].copy())

    def key_at(self, index: Int) -> String:
        """The key at `index`, in key order."""
        return self._keys[index].copy()

    def value_at(self, index: Int) -> Self.V:
        """A copy of the value at `index`, in key order."""
        return self._values[index].copy()

    def set_at(mut self, index: Int, var value: Self.V):
        """Replaces the value at `index`."""
        self._values[index] = value^

    def put(mut self, key: String, var value: Self.V):
        """Sets `key` to `value`, a new key in its place in key order, an old one keeping it."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            self._values[at] = value^
            return
        self._keys.insert(at, key)
        self._values.insert(at, value^)

    def remove(mut self, key: String) -> Bool:
        """Removes `key`; whether the map held it."""
        var at = self.find(key)
        if at < 0:
            return False
        _ = self._keys.pop(at)
        _ = self._values.pop(at)
        return True

    def keys(self) -> List[String]:
        """The keys, in key order."""
        return self._keys.copy()


struct SSet(Copyable, Movable, Sized):
    """A set of texts kept in order: Rust's `BTreeSet<String>`."""

    var _keys: List[String]

    def __init__(out self):
        """An empty set."""
        self._keys = List[String]()

    def __len__(self) -> Int:
        """How many members."""
        return len(self._keys)

    def contains(self, key: String) -> Bool:
        """Whether the set holds `key`."""
        var at = _lower_bound(self._keys, key)
        return at < len(self._keys) and self._keys[at] == key

    def add(mut self, key: String) -> Bool:
        """Adds `key`; whether it was new."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            return False
        self._keys.insert(at, key)
        return True

    def remove(mut self, key: String) -> Bool:
        """Removes `key`; whether the set held it."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            _ = self._keys.pop(at)
            return True
        return False

    def key_at(self, index: Int) -> String:
        """The member at `index`, in order."""
        return self._keys[index].copy()

    def keys(self) -> List[String]:
        """The members, in order."""
        return self._keys.copy()

    def is_empty(self) -> Bool:
        """Whether the set holds nothing."""
        return len(self._keys) == 0

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys

    def __ne__(self, other: Self) -> Bool:
        return self._keys != other._keys


def sset_of(items: List[String]) -> SSet:
    """The set of `items`."""
    var out = SSet()
    for i in range(len(items)):
        _ = out.add(items[i])
    return out^
