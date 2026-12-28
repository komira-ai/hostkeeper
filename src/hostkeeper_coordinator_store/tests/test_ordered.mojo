# =============================================================================
# test_ordered.mojo -- OrderedMap and OrderedSet keep Rust's BTreeMap and
# BTreeSet order: keys by their bytes, whatever the order they were put in.
# =============================================================================
#
# No Rust test is ported: these are the containers the store's records use in
# place of a BTreeMap and a BTreeSet.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet, key_less


def _some[T: Copyable](o: Optional[T]) -> Bool:
    """Whether `o` holds a value."""
    if o:
        return True
    return False


# Proves keys order by bytes, a prefix before its extension, a capital before a lower-case letter, a multi-byte
# character after ASCII. Catches a locale or case-folding order, or a longer key sorting first.
def test_keys_order_by_their_bytes() raises:
    assert_true(key_less("a", "b"))
    assert_false(key_less("b", "a"))
    assert_true(key_less("ab", "abc"))
    assert_false(key_less("abc", "ab"))
    assert_false(key_less("a", "a"))
    assert_true(key_less("Z", "a"))
    assert_true(key_less("z", chr(0xE9)))


# Proves a map visits its entries in key order whatever the insertion order, and that an insert of a present key replaces
# its value and gives back the old one. Catches insertion order kept, or a second entry made for a key.
def test_a_map_walks_in_key_order() raises:
    var m = OrderedMap[UInt64]()
    assert_true(m.is_empty())
    assert_false(_some(m.insert("b", 2)))
    assert_false(_some(m.insert("c", 3)))
    assert_false(_some(m.insert("a", 1)))
    assert_equal(len(m), 3)
    assert_false(m.is_empty())
    assert_equal(m.key_at(0), "a")
    assert_equal(m.key_at(1), "b")
    assert_equal(m.key_at(2), "c")
    assert_equal(m.value_at(2), UInt64(3))
    var old = m.insert("b", 20)
    assert_true(_some(old))
    assert_equal(old.value(), UInt64(2))
    assert_equal(len(m), 3)
    assert_equal(m.value_at(1), UInt64(20))
    var keys = m.keys()
    assert_equal(len(keys), 3)
    assert_equal(keys[0], "a")


# Proves get, contains and remove find a key and answer none for a missing one, and that remove closes the gap in order.
# Catches a lookup that finds a neighbour or a remove that leaves the lists out of step.
def test_a_map_finds_and_removes_keys() raises:
    var m = OrderedMap[String]()
    _ = m.insert("x", "1")
    _ = m.insert("y", "2")
    _ = m.insert("z", "3")
    assert_true(m.contains("y"))
    assert_false(m.contains("w"))
    assert_false(m.contains("yy"))
    assert_equal(m.get("y").value(), "2")
    assert_false(_some(m.get("w")))
    assert_false(_some(m.remove("w")))
    assert_equal(m.remove("y").value(), "2")
    assert_equal(len(m), 2)
    assert_equal(m.key_at(1), "z")
    assert_equal(m.value_at(1), "3")
    m.set_value_at(0, "one")
    assert_equal(m.get("x").value(), "one")


# Proves two maps are equal when they hold the same keys with equal values, however they were built, and unequal when a
# key or a value differs. Catches an equality on insertion order or on keys alone.
def test_maps_compare_by_their_entries() raises:
    var a = OrderedMap[UInt64]()
    var b = OrderedMap[UInt64]()
    _ = a.insert("k", 1)
    _ = a.insert("j", 2)
    _ = b.insert("j", 2)
    _ = b.insert("k", 1)
    assert_true(a == b)
    assert_false(a != b)
    _ = b.insert("k", 9)
    assert_true(a != b)
    var c = a.copy()
    assert_true(c == a)
    _ = c.insert("m", 3)
    assert_true(c != a)


# Proves a set is ordered, an insert says whether the member was new, a remove whether it was a member, and equality is
# by members. Catches a duplicate member, or a wrong answer of insert or remove.
def test_a_set_is_ordered_and_says_what_changed() raises:
    var s = OrderedSet()
    assert_true(s.is_empty())
    assert_true(s.insert("b"))
    assert_true(s.insert("a"))
    assert_false(s.insert("b"))
    assert_equal(len(s), 2)
    assert_equal(s.key_at(0), "a")
    assert_true(s.contains("b"))
    assert_false(s.contains("c"))
    assert_equal(len(s.keys()), 2)
    var t = OrderedSet()
    _ = t.insert("a")
    assert_true(s != t)
    assert_true(t.insert("b"))
    assert_true(s == t)
    assert_false(s.remove("zz"))
    assert_true(s.remove("a"))
    assert_equal(len(s), 1)
    assert_false(s.is_empty())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
