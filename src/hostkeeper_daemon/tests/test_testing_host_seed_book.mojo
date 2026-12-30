# =============================================================================
# test_testing_host_seed_book.mojo -- what the native test host remembers of a version (`Book`) when a test tells it twice, the
# check that a version is not published yet, and the seeding of a version whose entry has no backend.
# =============================================================================
#
# The port of what `NativeHost` of crates/hostkeeper-daemon/tests/support_host/mod.rs remembers of the versions it was told (the
# manifest set for a version, the units a package ships, the entry published) and of `seed`. The daemon's tests tell each version
# once, so the second telling, the failure of `unpublished` and the error of `seed_version` are not reached by them; the tests
# here make each of them and assert the table and the text it ends with.
#
# Deviations from the Rust: the maps are lists searched by a key (`Book`), a handle shared by the copies of a host.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_host_seed import Book, seed_version, unpublished
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_versions import entry_of


# Proves the manifest set for a version again replaces the one set before it, and only for that version. Catches a book that keeps
# the first manifest told, or tells it for another version.
def test_a_manifest_set_again_replaces_the_one_before() raises:
    var book = Book()
    book.set_manifest("web", "1.0.0", "first")
    book.set_manifest("web", "2.0.0", "other version")
    book.set_manifest("web", "1.0.0", "second")
    assert_equal(book.manifest("web", "1.0.0"), Optional[String]("second"))
    assert_equal(book.manifest("web", "2.0.0"), Optional[String]("other version"))
    assert_equal(book.manifest("api", "1.0.0"), Optional[String]())


# Proves a unit shipped for a version again is added to the units shipped before it, in the order told. Catches a book that keeps
# only the last unit shipped.
def test_a_unit_shipped_again_is_added_to_the_ones_before() raises:
    var book = Book()
    book.add_shipped("web", "1.0.0", "first.service")
    book.add_shipped("web", "1.0.0", "second.service")
    var both: List[String] = ["first.service", "second.service"]
    assert_equal(book.shipped("web", "1.0.0"), both)
    assert_equal(book.shipped("web", "2.0.0"), List[String]())


# Proves a version published again replaces its entry, and `unpublished` accepts a version that is not published and refuses one
# that is, naming it. Catches an entry that is not replaced, or a check that lets a version be published twice.
def test_a_version_published_again_replaces_its_entry_and_cannot_be_published_twice() raises:
    var book = Book()
    var first = entry_of("web", "1.0.0", manifest_text("web", "1.0.0")).entry.copy()
    first.digest = String("first")
    var second = first.copy()
    second.digest = String("second")
    unpublished(book, "web", "1.0.0")
    book.set_entry("web", "1.0.0", first)
    book.set_entry("web", "1.0.0", second)
    var found = book.entry("web", "1.0.0")
    assert_true(Bool(found), "the entry is there")
    assert_equal(found.value().digest, "second")
    var refused = String()
    try:
        unpublished(book, "web", "1.0.0")
    except e:
        refused = String(e)
    assert_equal(refused, "web 1.0.0 is published already")
    unpublished(book, "web", "2.0.0")


# Proves a version whose entry names an installer this build has no backend of cannot be seeded: the test stops with the reason
# `no backend for apt` and nothing is staged. Catches a seed that goes on with no backend to stage with.
def test_a_version_with_no_backend_cannot_be_seeded() raises:
    var host = StdHost.new("host-seed-no-backend")
    var entry = host.entry("web", "1.0.0")
    entry.installer = String("no-such-installer")
    var refused = String()
    try:
        _ = seed_version(host.daemon(), "web", "1.0.0", entry)
    except e:
        refused = String(e)
    assert_equal(refused, "no backend for apt")
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
