# =============================================================================
# ordered.mojo -- `OrderedMap` and `OrderedSet`, Rust's `BTreeMap<String, V>` and `BTreeSet<String>`.
# =============================================================================
#
# A `BTreeMap` visits its keys in order, and the JSON and the SQL the store writes depend on that order. These keep
# the keys in a sorted list (by their bytes, as Rust orders `String`s: `key_less`) and the values in a list beside it,
# so the entry at position `i` is the `i`-th smallest key: walk a map with `for i in range(len(map))` and `key_at(i)`,
# `value_at(i)`. A lookup is a binary search; an insert or a remove shifts the entries after it. They are not komira's
# `SortedMap`: that one has a fixed capacity (an insert past it raises) and is walked by a cursor that must be closed
# before the map changes, neither of which a `BTreeMap` has.
#
# Equality is Rust's `PartialEq`: the same keys with equal values, which in sorted lists is the same lists.
# =============================================================================


def key_less(a: String, b: String) -> Bool:
    """Whether the key `a` sorts before `b`: by their bytes, as Rust orders the `String` keys of a `BTreeMap`."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x)
    if len(y) < n:
        n = len(y)
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _lower_bound(keys: List[String], key: String) -> Int:
    """The position of the first key of `keys` that does not sort before `key` (`len(keys)` when all do)."""
    var low = 0
    var high = len(keys)
    while low < high:
        var middle = (low + high) // 2
        if key_less(keys[middle], key):
            low = middle + 1
        else:
            high = middle
    return low


def _find(keys: List[String], key: String) -> Int:
    """The position of `key` in `keys`, -1 when it is not there."""
    var at = _lower_bound(keys, key)
    if at < len(keys) and keys[at] == key:
        return at
    return -1


struct OrderedMap[V: Equatable & Copyable & Deinitable](Copyable, Equatable, Movable, Sized):
    """A `BTreeMap<String, V>`: entries in the order of their keys."""

    var _keys: List[String]
    var _values: List[Self.V]

    def __init__(out self):
        self._keys = List[String]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        return len(self._keys)

    def is_empty(self) -> Bool:
        """Whether it holds no entry."""
        return len(self._keys) == 0

    def contains(self, key: String) -> Bool:
        """Whether `key` is a key."""
        return _find(self._keys, key) >= 0

    def get(self, key: String) -> Optional[Self.V]:
        """A copy of the value of `key`, none when it is not a key."""
        var at = _find(self._keys, key)
        if at < 0:
            return Optional[Self.V]()
        return Optional[Self.V](self._values[at].copy())

    def insert(mut self, key: String, var value: Self.V) -> Optional[Self.V]:
        """Sets the value of `key`; the value it had, if it had one (`BTreeMap::insert`)."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            var old = self._values[at].copy()
            self._values[at] = value^
            return Optional[Self.V](old^)
        self._keys.insert(at, key.copy())
        self._values.insert(at, value^)
        return Optional[Self.V]()

    def remove(mut self, key: String) -> Optional[Self.V]:
        """Removes `key`; the value it had, if it was a key (`BTreeMap::remove`)."""
        var at = _find(self._keys, key)
        if at < 0:
            return Optional[Self.V]()
        _ = self._keys.pop(at)
        return Optional[Self.V](self._values.pop(at))

    def key_at(self, i: Int) -> String:
        """The `i`-th smallest key, from 0; `i` is below `len`."""
        return self._keys[i].copy()

    def value_at(self, i: Int) -> Self.V:
        """A copy of the value of the `i`-th smallest key, from 0; `i` is below `len`."""
        return self._values[i].copy()

    def set_value_at(mut self, i: Int, var value: Self.V):
        """Sets the value of the `i`-th smallest key, from 0; `i` is below `len`."""
        self._values[i] = value^

    def keys(self) -> List[String]:
        """The keys, in order."""
        return self._keys.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys and self._values == other._values

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct OrderedSet(Copyable, Equatable, Movable, Sized):
    """A `BTreeSet<String>`: members in order."""

    var _keys: List[String]

    def __init__(out self):
        self._keys = List[String]()

    def __len__(self) -> Int:
        return len(self._keys)

    def is_empty(self) -> Bool:
        """Whether it holds no member."""
        return len(self._keys) == 0

    def contains(self, key: String) -> Bool:
        """Whether `key` is a member."""
        return _find(self._keys, key) >= 0

    def insert(mut self, key: String) -> Bool:
        """Adds `key`; whether it was new (`BTreeSet::insert`)."""
        var at = _lower_bound(self._keys, key)
        if at < len(self._keys) and self._keys[at] == key:
            return False
        self._keys.insert(at, key.copy())
        return True

    def remove(mut self, key: String) -> Bool:
        """Removes `key`; whether it was a member (`BTreeSet::remove`)."""
        var at = _find(self._keys, key)
        if at < 0:
            return False
        _ = self._keys.pop(at)
        return True

    def key_at(self, i: Int) -> String:
        """The `i`-th smallest member, from 0; `i` is below `len`."""
        return self._keys[i].copy()

    def keys(self) -> List[String]:
        """The members, in order."""
        return self._keys.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
