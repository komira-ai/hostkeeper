# =============================================================================
# test_mirror_index_prune.mojo -- the removal of the mirrors a pushed set does not keep: a name the set gives twice, and a mirror
# root that is a link, below a file, or a link to a file.
# =============================================================================
#
# The port of the parts of `prune` that the one test of crates/hostkeeper-daemon/src/mirror_tests.rs
# (a_set_keeps_the_mirrors_it_names_and_removes_the_rest) does not reach: it names every entry once and gives it a root that is a
# directory, a missing path or a file. The Rust `fs::read_dir` of the root answers NotFound for a link to nothing (prune is then
# Ok), and NotADirectory for a path below a file and for a link to a file (prune is then the error); each is a test here.
#
# Deviations from the Rust: the error is an `IoError` and its kind is compared (`NOT_A_DIRECTORY`), not its text, which the
# operating system words.
#
# Not ported: none of mirror_tests.rs is left to this file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_steps._sys import IoError, join, list_names, read_text, readlink, symlink

from hostkeeper_daemon.mirror_index import prune
from hostkeeper_daemon.testing_mirror_push import assert_strs, exists, put_file, strs
from hostkeeper_daemon_health.testing_scratch import Scratch


# A private entry of the pushed set, no credential (the host is never sent one).
def _private(name: String, suites: List[String]) -> RepositoryEntry:
    return RepositoryEntry(
        name,
        "apt",
        "https://" + name + ".example.com/debian",
        suites.copy(),
        List[String](),
        List[String](),
        List[UInt8](),
        "hosts",
        "/etc/hostkeeper/credential",
        List[UInt8](),
        "",
    )


def _suite(name: String) -> List[String]:
    var out = List[String]()
    out.append(name)
    return out^


def _error_of(root: String, entries: List[RepositoryEntry]) raises -> IoError:
    """The error of `prune` over `root`; a prune that succeeds is an error of the test."""
    try:
        prune(root, entries)
    except e:
        return e.copy()
    raise Error("the prune of " + root + " did not fail")


# Proves an entry the set names twice is kept for the suite of its last mention: `twice` named for `dev` and then `web` keeps the
# mirror that holds `web` and removes the one that holds only `dev`, and `again` named for `web` and then `dev` does the reverse;
# a name given once is as before. Catches a prune that keeps the first mention of a name, so a host whose set was pushed again with
# another suite keeps the files of its old group.
def test_an_entry_named_twice_is_kept_for_its_last_suite() raises:
    var scratch = Scratch.new("mirror_index_prune_twice")
    var root = scratch.join("mirror")
    put_file(join(root, "twice/dists/web/InRelease"), "x")
    put_file(join(root, "again/dists/web/InRelease"), "x")
    put_file(join(root, "once/dists/dev/InRelease"), "x")
    var entries = List[RepositoryEntry]()
    entries.append(_private("twice", _suite("dev")))
    entries.append(_private("twice", _suite("web")))
    entries.append(_private("again", _suite("web")))
    entries.append(_private("again", _suite("dev")))
    entries.append(_private("once", _suite("dev")))
    prune(root, entries)
    assert_strs(list_names(root), strs("once", "twice"))
    assert_true(exists(join(root, "twice/dists/web/InRelease")))
    assert_true(exists(join(root, "once/dists/dev/InRelease")))
    _ = scratch^


# Proves a mirror root that is a link to nothing is no error and nothing is removed: the listing of the link finds no directory,
# as `fs::read_dir` of it does, and the link itself stays. Catches a prune that fails for a root that is not there yet, or that
# removes the link.
def test_a_mirror_root_that_is_a_link_to_nothing_is_pruned_to_nothing() raises:
    var scratch = Scratch.new("mirror_index_prune_dangling")
    var root = scratch.join("mirror")
    symlink(scratch.join("nowhere"), root)
    var entries = List[RepositoryEntry]()
    entries.append(_private("acme", _suite("web")))
    prune(root, entries)
    assert_strs(list_names(scratch.path), strs("mirror"))
    assert_equal(readlink(root), scratch.join("nowhere"))
    _ = scratch^


# Proves a mirror root that cannot be listed is the error and what it holds is untouched: a link to a file is a `NOT_A_DIRECTORY`
# error, as a path below a file is, and the file stays with its text. Catches a prune that takes a root it cannot list for an empty
# one, or that removes what the root names.
def test_a_mirror_root_that_cannot_be_listed_is_the_error() raises:
    var scratch = Scratch.new("mirror_index_prune_unlisted")
    put_file(scratch.join("file"), "kept")
    symlink(scratch.join("file"), scratch.join("link"))
    var entries = List[RepositoryEntry]()
    entries.append(_private("acme", _suite("web")))
    var linked = _error_of(scratch.join("link"), entries)
    assert_equal(linked.kind, IoError.NOT_A_DIRECTORY, String(linked))
    var below = _error_of(scratch.join("file/mirror"), entries)
    assert_equal(below.kind, IoError.NOT_A_DIRECTORY, String(below))
    assert_equal(read_text(scratch.join("file")), "kept")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
