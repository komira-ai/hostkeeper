# =============================================================================
# test_registry_cap.mojo -- the cap on the versions a registry and a book of releases hold.
# =============================================================================
#
# Ports the four tests of the cap in crates/hostkeeper-coordinator/src/releases_tests.rs (`the_oldest_release_past_the_cap_is_dropped`,
# `the_release_being_set_is_never_dropped`, `a_release_kept_by_a_mark_is_not_dropped`, `a_book_built_release_by_release_holds_the_cap`)
# for `record_release` (the Rust `releases::record`) and runs the same four over `Registry.record` (the Rust `Registry::record`
# of registry.rs, which drops by the same rule). The Rust closure `&|v| ...` is a `Keep`: `_Nothing`, `_Everything`, `_Only`.
# Releases are told apart by the digest they were made with, where the Rust compares the `Arc`s with `ptr_eq`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest, Keep, MAX_REGISTRY, Registry
from hostkeeper_coordinator_store.registry import Release as Package
from hostkeeper_coordinator_store.releases import Book, Release, record_release


@fieldwise_init
struct _Nothing(Keep):
    def keeps(self, version: Version) -> Bool:
        return False


@fieldwise_init
struct _Everything(Keep):
    def keeps(self, version: Version) -> Bool:
        return True


struct _Only(Keep):
    var text: String

    def __init__(out self, text: String):
        self.text = text

    def keeps(self, version: Version) -> Bool:
        return version.as_str() == self.text


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _hex(c: String) -> String:
    var out = String()
    for _ in range(64):
        out += c
    return out^


def _release(c: String) raises -> Release:
    return Release.new(parse_document("{}"), Optional[Digest](Digest.parse(_hex(c))))


def _book(first: Int, count: Int) raises -> Book:
    """A book of `count` releases of no targets, versions `1.<first>` on."""
    var book = Book()
    for n in range(first, first + count):
        _ = book.insert(String("1.") + String(n), _release("0"))
    return book^


def _registry(first: Int, count: Int) raises -> Registry:
    var registry = Registry()
    var plain = Package.package(Digest.parse(_hex("0")))
    for n in range(first, first + count):
        registry.record(_v(String("1.") + String(n)), plain.copy(), _Everything())
    return registry^


def _digest_of(book: Book, version: String) raises -> String:
    return String(book.get(version).value().index_digest.value())


# Proves: a book holds at most `MAX_REGISTRY` releases: one past it drops the oldest by release numbers (`1.9` before `1.10`, not
# by text) and keeps the rest and the release set.
# Catches: an ordering by text that drops `1.10` before `1.9`, and a cap that keeps growing.
def test_the_oldest_release_past_the_cap_is_dropped() raises:
    var full = _book(9, MAX_REGISTRY)
    assert_true(full.contains("1.9") and full.contains("1.10"))
    record_release(full, _v("2.0"), _release("a"), _Nothing())
    assert_equal(len(full), MAX_REGISTRY)
    assert_false(full.contains("1.9"))
    assert_true(full.contains("1.10"))
    assert_equal(_digest_of(full, "2.0"), _hex("a"))


# Proves: the release being set is never the one dropped, even when it is the oldest: the oldest other release goes instead.
# Catches: a release set and dropped in the same call, so that CI's set is lost.
def test_the_release_being_set_is_never_dropped() raises:
    var full = _book(0, MAX_REGISTRY)
    record_release(full, _v("0.1"), _release("a"), _Nothing())
    assert_equal(len(full), MAX_REGISTRY)
    assert_equal(_digest_of(full, "0.1"), _hex("a"))
    assert_false(full.contains("1.0"))


# Proves: a release a mark keeps is not dropped: the oldest one not kept goes; when every other release is kept, none is dropped
# and the book grows past the cap.
# Catches: a release a halt or a force still names dropped under its mark.
def test_a_release_kept_by_a_mark_is_not_dropped() raises:
    var full = _book(0, MAX_REGISTRY)
    record_release(full, _v("2.0"), _release("a"), _Only("1.0"))
    assert_equal(len(full), MAX_REGISTRY)
    assert_true(full.contains("1.0"))
    assert_false(full.contains("1.1"))

    var kept = _book(0, MAX_REGISTRY)
    record_release(kept, _v("2.0"), _release("a"), _Everything())
    assert_equal(len(kept), MAX_REGISTRY + 1)
    assert_true(kept.contains("1.0"))


# Proves: a book built one release at a time holds the cap: the release past it drops exactly the oldest.
# Catches: an off-by-one at the cap, one release too many or too few.
def test_a_book_built_release_by_release_holds_the_cap() raises:
    var built = Book()
    for n in range(MAX_REGISTRY + 1):
        record_release(built, _v(String("1.") + String(n)), _release("0"), _Nothing())
    assert_equal(len(built), MAX_REGISTRY)
    assert_false(built.contains("1.0"))
    assert_true(built.contains(String("1.") + String(MAX_REGISTRY)))


# Proves: a registry drops by the same rule: the oldest by release numbers past the cap, never the version being recorded, and not
# one a mark keeps; with every other kept, the registry grows.
# Catches: a registry that drops another way than the book beside it, so the two disagree about which versions CI set.
def test_a_registry_past_the_cap_drops_the_oldest_not_kept_and_not_the_one_set() raises:
    var full = _registry(9, MAX_REGISTRY)
    assert_equal(len(full), MAX_REGISTRY)
    var plain = Package.package(Digest.parse(_hex("a")))
    full.record(_v("2.0"), plain.copy(), _Nothing())
    assert_equal(len(full), MAX_REGISTRY)
    assert_false(Bool(full.get(_v("1.9"))))
    assert_true(Bool(full.get(_v("1.10"))))
    assert_true(full.get(_v("2.0")).value() == plain)

    var oldest_set = _registry(0, MAX_REGISTRY)
    oldest_set.record(_v("0.1"), plain.copy(), _Nothing())
    assert_equal(len(oldest_set), MAX_REGISTRY)
    assert_true(Bool(oldest_set.get(_v("0.1"))))
    assert_false(Bool(oldest_set.get(_v("1.0"))))

    var marked = _registry(0, MAX_REGISTRY)
    marked.record(_v("2.0"), plain.copy(), _Only("1.0"))
    assert_true(Bool(marked.get(_v("1.0"))))
    assert_false(Bool(marked.get(_v("1.1"))))

    var kept = _registry(0, MAX_REGISTRY)
    kept.record(_v("2.0"), plain.copy(), _Everything())
    assert_equal(len(kept), MAX_REGISTRY + 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
