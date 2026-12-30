# =============================================================================
# test_mirror_b.mojo -- the mirror's package files, the entries it refuses, and the removal of the mirrors a pushed set does not
# keep.
# =============================================================================
#
# The port of the last seven tests of crates/hostkeeper-daemon/src/mirror_tests.rs:
# a_mirror_root_under_a_file_is_io, the_pool_file_is_mirrored_at_its_filename,
# a_pool_file_that_is_not_the_pin_is_refused_and_leaves_nothing, a_filename_outside_the_suites_pool_is_refused,
# a_set_keeps_the_mirrors_it_names_and_removes_the_rest, a_mirror_debugs_as_its_root and
# an_entry_that_is_not_read_from_the_mirror_is_refused. The first nine are test_mirror_a.mojo. Not ported:
# the_coordinator_wiring_needs_an_address_that_can_be_dialed (`over_coordinator` and `DaemonConfig` wait for step H18).
#
# The last part of a_set_keeps_the_mirrors_it_names_and_removes_the_rest (a directory made read-only) holds, as the Rust test
# does, for a test that does not run as root.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_steps._sys import chmod, join, list_names, read_file

from hostkeeper_daemon.fetch_seam import GetError
from hostkeeper_daemon.mirror_index import prune
from hostkeeper_daemon.testing_mirror_push import (
    Bench,
    FILENAME,
    POOL_PATH,
    Reply,
    acme,
    assert_strs,
    bytes_of,
    exists,
    kind_of,
    listed,
    mode_of,
    must,
    put_file,
    repeat,
    sha256_hex,
    strs,
    text_of,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves a mirror root that cannot be made because its parent is a file is an I/O failure of the stage, for the index and for
# the pool file, and nothing is asked of the coordinator.
# Catches a mirror that goes on to read from the coordinator before it knows it has a place to write.
def test_a_mirror_root_under_a_file_is_io() raises:
    var bench = Bench.new("mirror_root_under_file")
    put_file(bench.root, "x")
    bench.reroot(join(bench.root, "mirror"))
    bench.publish(listed())
    assert_equal(kind_of(bench.index()), MirrorError.IO)
    assert_equal(kind_of(bench.pool("pool/web/a.deb", sha256_hex(bytes_of("x")), 1)), MirrorError.IO)
    assert_equal(len(bench.origin.paths()), 0)


# Proves a package file is read into the mirror at the index's `Filename` (directories 0700, the file 0600), requested with the
# order's size as the bound, with no temporary file left; and a later read of the same file replaces it.
# Catches a package file that lands outside its `Filename`, readable by others, or beside a leftover temporary file.
def test_the_pool_file_is_mirrored_at_its_filename() raises:
    var bench = Bench.new("mirror_pool")
    var deb = bytes_of("!<arch>\nhello")
    bench.origin.body(POOL_PATH, deb)
    must(bench.pool(FILENAME, sha256_hex(deb), UInt64(len(deb))))
    var dest = join(bench.mirrored(), FILENAME)
    assert_equal(text_of(read_file(dest)), text_of(deb))
    assert_equal(mode_of(dest), 0o600)
    for dir in strs("", "pool", "pool/web", "pool/web/a"):
        var path = bench.mirrored() if dir.byte_length() == 0 else join(bench.mirrored(), dir)
        assert_equal(mode_of(path), 0o700, dir)
    assert_strs(bench.tree(), strs("pool/", "pool/web/", "pool/web/a/", "pool/web/a/hello_1_amd64.deb"))
    assert_equal(bench.origin.bounds()[0].max_bytes, UInt64(len(deb)))

    var newer = bytes_of("!<arch>\nhallo")
    bench.origin.body(POOL_PATH, newer)
    must(bench.pool(FILENAME, sha256_hex(newer), UInt64(len(newer))))
    assert_equal(text_of(read_file(dest)), text_of(newer))
    _ = bench.scratch.path  # the scratch directory goes with its last use: keep it until here


# Proves a package file that is not the pinned one never stays in the mirror: other bytes, a shorter body and a longer one are
# `Digest`, a file the coordinator lacks is `NotPublished`, a coordinator that fails is `Unreachable`, and a disk that fails is
# `Io`; the file already mirrored is not touched.
# Catches a mirror that replaces a good package file with one whose digest is not the order's.
def test_a_pool_file_that_is_not_the_pin_is_refused_and_leaves_nothing() raises:
    var deb = bytes_of("!<arch>\nhello")
    var pin = sha256_hex(deb)
    for n in range(6):
        var bench = Bench.new("mirror_pool_refused_" + String(n))
        var dest = join(bench.mirrored(), FILENAME)
        put_file(dest, "older bytes")
        var reply: Reply
        var kind: Int
        if n == 0:
            reply = Reply.text("!<arch>\nother")
            kind = MirrorError.DIGEST
        elif n == 1:
            reply = Reply.text("!<arch>")
            kind = MirrorError.DIGEST
        elif n == 2:
            reply = Reply.text("!<arch>\nhello and more")
            kind = MirrorError.DIGEST
        elif n == 3:
            reply = Reply.missing()
            kind = MirrorError.NOT_PUBLISHED
        elif n == 4:
            reply = Reply.fails(GetError.status(502))
            kind = MirrorError.UNREACHABLE
        else:
            reply = Reply.fails(GetError.sink("no storage space"))
            kind = MirrorError.IO
        var replies = List[Reply]()
        replies.append(reply^)
        bench.origin.say(POOL_PATH, replies^)
        assert_equal(kind_of(bench.pool(FILENAME, pin, UInt64(len(deb)))), kind, String(n))
        assert_equal(text_of(read_file(dest)), "older bytes", String(n))
        assert_strs(
            bench.tree(),
            strs("pool/", "pool/web/", "pool/web/a/", "pool/web/a/hello_1_amd64.deb"),
            String(n) + ": no temporary file",
        )


# Catches a `Filename` that leaves the suite's pool: another suite's, a relative path with `..`, an empty segment, a `%`, a
# path not under `pool/` is `Unreachable`, and nothing is requested.
def test_a_filename_outside_the_suites_pool_is_refused() raises:
    var bench = Bench.new("mirror_filename")
    var names = strs(
        "pool/dev/a.deb",
        "pool/web/../dev/a.deb",
        "pool/web//a.deb",
        "pool/web/a%41.deb",
        "dists/web/InRelease",
        "/pool/web/a.deb",
        "pool/web/",
        "pool/web/" + repeat("a", 1012) + ".deb",
        "pool/web/a b.deb",
    )
    for filename in names:
        assert_equal(kind_of(bench.pool(filename, sha256_hex(bytes_of("x")), 1)), MirrorError.UNREACHABLE, filename)
    assert_equal(len(bench.origin.paths()), 0)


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


# The file `path` below `root`, its directories made.
def _make(root: String, path: String) raises:
    put_file(join(root, path), "x")


# Proves a pushed set keeps the mirrors it names and removes the rest: a mirror whose name is not a private entry of the set
# (gone, or now public), one whose `dists/` holds another suite than the entry's (the host moved group), the staging directory
# of an entry the set does not keep and a stray file go; a mirror of the entry's own suite, one with no `dists/` yet, and the
# staging directory of a kept entry (a fill in progress) stay with their files; no mirror root is no error.
# Catches a prune that keeps another group's files, or one that removes a fill that is in progress.
def test_a_set_keeps_the_mirrors_it_names_and_removes_the_rest() raises:
    var scratch = Scratch.new("mirror_prune")
    var root = scratch.join("mirror")
    for path in strs(
        "acme/dists/web/InRelease",
        "acme/pool/web/a.deb",
        "gone/dists/web/InRelease",
        "public/dists/web/InRelease",
        "moved/dists/dev/InRelease",
        "both/dists/web/InRelease",
        "both/dists/dev/InRelease",
        "fresh/pool/web/a.deb",
        ".acme.next/dists/web/InRelease",
        ".gone.next/dists/web/InRelease",
        ".acme.nex/dists/web/InRelease",
        "stray",
    ):
        _make(root, path)
    var web = strs("web")
    var public = _private("public", web)
    public.access = String()
    var entries = List[RepositoryEntry]()
    entries.append(_private("acme", web))
    entries.append(public^)
    entries.append(_private("moved", web))
    entries.append(_private("both", web))
    entries.append(_private("fresh", web))
    prune(root, entries)
    assert_strs(list_names(root), strs(".acme.next", "acme", "fresh"))
    assert_true(exists(join(root, "acme/pool/web/a.deb")))
    assert_true(exists(join(root, "fresh/pool/web/a.deb")))

    prune(scratch.join("absent"), entries)

    # A mirror that cannot be removed (its directory holds one no one may write) is the error, and the rest of the root is
    # still pruned.
    _make(root, "held/dists/web/sub/InRelease")
    _make(root, "other/dists/web/InRelease")
    var locked = join(root, "held/dists/web")
    chmod(locked, 0o555)
    var failed = False
    try:
        prune(root, entries)
    except:
        failed = True
    chmod(locked, 0o755)
    assert_true(failed, "a mirror that cannot be removed")
    assert_false(exists(join(root, "other")), "the rest is pruned")
    assert_true(exists(join(root, "held")))
    put_file(scratch.join("file"), "x")
    var not_a_dir = False
    try:
        prune(scratch.join("file"), entries)
    except:
        not_a_dir = True
    assert_true(not_a_dir, "a root that is a file")
    _ = scratch^


# Proves a mirror prints as its root alone.
# Catches a debug text that names the coordinator or the credential.
def test_a_mirror_debugs_as_its_root() raises:
    var bench = Bench.new("mirror_debug")
    assert_equal(bench.mirror.debug(), "CoordinatorMirror { root: " + bench.root + " }")
    assert_equal(String(bench.mirror), "CoordinatorMirror { root: " + bench.root + " }")


# Catches an entry the mirror would write outside its root: one whose URI is not a directory of the mirror (another place, or a
# path below a directory of it) is `Io`, and nothing is requested.
def test_an_entry_that_is_not_read_from_the_mirror_is_refused() raises:
    var bench = Bench.new("mirror_foreign")
    var uris = strs(
        "https://origin.test/debian",
        "file:/elsewhere/acme",
        "file:" + bench.root + "/",
        "file:" + bench.root + "/acme/deeper",
    )
    for uri in uris:
        var entry = acme(bench.root)
        entry.uri = uri
        var refused = False
        try:
            bench.mirror.index(entry, "amd64")
        except e:
            refused = e.kind == MirrorError.IO
        assert_true(refused, uri)
        refused = False
        try:
            bench.mirror.pool(entry, FILENAME, sha256_hex(bytes_of("x")), 1)
        except e:
            refused = e.kind == MirrorError.IO
        assert_true(refused, uri)
    assert_equal(len(bench.origin.paths()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
