# =============================================================================
# test_mirror_a.mojo -- the mirror's index: the files of a private repository read from a fake coordinator into a scratch
# directory, and what the mirror does when the origin or the disk fails.
# =============================================================================
#
# The port of the first nine tests of crates/hostkeeper-daemon/src/mirror_tests.rs:
# the_index_files_of_the_hosts_architecture_are_mirrored_byte_for_byte, a_new_index_replaces_the_old_mirror_whole,
# an_unpublished_suite_is_not_published_and_the_old_mirror_stays,
# a_file_that_is_not_what_the_release_lists_is_read_again_once,
# a_file_that_is_wrong_twice_fails_and_leaves_the_old_mirror,
# a_failing_coordinator_is_unreachable_and_a_failing_disk_is_io, a_release_that_is_no_list_is_refused,
# a_release_with_nothing_for_the_host_is_mirrored_alone and a_mirror_root_that_is_a_file_is_io.
# The rest of the file is test_mirror_b.mojo. Not ported: the_coordinator_wiring_needs_an_address_that_can_be_dialed
# (`over_coordinator` and `DaemonConfig` wait for step H18, see mirror.mojo).
#
# The fake coordinator and the bench are testing_mirror_push.mojo's. The Rust `Reply::Fails(GetError::Sink(StorageFull))` is
# `GetError.sink("no storage space")`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_steps._sys import join, mkdir_p, read_file

from hostkeeper_daemon.fetch_seam import GetError
from hostkeeper_daemon.mirror_index import INRELEASE_MAX
from hostkeeper_daemon.testing_mirror_push import (
    Bench,
    File,
    RELEASE,
    Reply,
    all_packages,
    assert_strs,
    bytes_of,
    exists,
    kind_of,
    listed,
    mode_of,
    must,
    other,
    packages,
    put_file,
    release,
    repeat,
    sha256_hex,
    strs,
    text_of,
    translation,
)


# Proves the index of a repository is read file by file into the mirror: `InRelease`, then the listed files under
# `<component>/binary-<architecture>/`, `binary-all/` and `i18n/` of the entry's component and no others (not another
# architecture or component, not contents or sources); each is requested with its listed size as the bound and arrives byte
# for byte in chunks; directories are 0700 and files 0600 (root's alone); and no staging directory is left.
# Catches an index that reads a file the host does not use, or one that leaves it readable to others.
def test_the_index_files_of_the_hosts_architecture_are_mirrored_byte_for_byte() raises:
    var bench = Bench.new("mirror_index")
    bench.publish(listed())
    must(bench.index())

    assert_strs(
        bench.tree(),
        strs(
            "dists/",
            "dists/web/",
            "dists/web/InRelease",
            "dists/web/main/",
            "dists/web/main/binary-all/",
            "dists/web/main/binary-all/Packages.xz",
            "dists/web/main/binary-amd64/",
            "dists/web/main/binary-amd64/Packages",
            "dists/web/main/i18n/",
            "dists/web/main/i18n/Translation-en",
        ),
        "the mirror",
    )
    var dists = join(bench.mirrored(), "dists/web")
    var wanted = List[File]()
    wanted.append(packages())
    wanted.append(all_packages())
    wanted.append(translation())
    for file in wanted:
        assert_equal(text_of(read_file(join(dists, file.path))), text_of(file.bytes), file.path)
        assert_equal(mode_of(join(dists, file.path)), 0o600, file.path)
    assert_equal(text_of(read_file(join(dists, "InRelease"))), text_of(release(listed())))
    for dir in strs("", "dists", "dists/web", "dists/web/main/i18n"):
        var path = bench.mirrored() if dir.byte_length() == 0 else join(bench.mirrored(), dir)
        assert_equal(mode_of(path), 0o700, dir)
    assert_strs(
        bench.origin.paths(),
        strs(
            RELEASE,
            "/repositories/acme/dists/web/main/binary-all/Packages.xz",
            "/repositories/acme/dists/web/main/binary-amd64/Packages",
            "/repositories/acme/dists/web/main/i18n/Translation-en",
        ),
        "the requests",
    )
    var bounds = bench.origin.bounds()
    assert_equal(bounds[0].max_bytes, INRELEASE_MAX)
    assert_equal(bounds[1].max_bytes, UInt64(len(all_packages().bytes)))
    assert_false(exists(bench.staging()))


# Proves the new directory takes the old mirror's place whole: a file of the old one (a stale index, a package file) is gone,
# and a host of another architecture lists only its own files.
# Catches an index that is merged into the old mirror, which would keep a stale file apt then reads.
def test_a_new_index_replaces_the_old_mirror_whole() raises:
    var bench = Bench.new("mirror_replace")
    var old = join(bench.mirrored(), "pool/web")
    mkdir_p(old)
    put_file(join(old, "old.deb"), "old")
    bench.publish(listed())
    must(bench.index())
    assert_false(exists(old))
    assert_true(exists(join(bench.mirrored(), "dists/web/InRelease")))

    must(bench.index("arm64"))
    var tree = bench.tree()
    var has_arm = False
    var has_amd = False
    for path in tree:
        if path == "dists/web/main/binary-arm64/Packages":
            has_arm = True
        if path == "dists/web/main/binary-amd64/Packages":
            has_amd = True
    assert_true(has_arm)
    assert_false(has_amd)
    assert_false(exists(bench.staging()))


# Proves an `InRelease` the coordinator does not have is `NotPublished` (the group's suite is not published yet), that nothing
# else is requested, and that the old mirror stays.
# Catches an index that empties the mirror, or goes on asking, when its suite is not there yet.
def test_an_unpublished_suite_is_not_published_and_the_old_mirror_stays() raises:
    var bench = Bench.new("mirror_unpublished")
    mkdir_p(bench.mirrored())
    put_file(join(bench.mirrored(), "kept"), "x")
    assert_equal(kind_of(bench.index()), MirrorError.NOT_PUBLISHED)
    assert_strs(bench.origin.paths(), strs(RELEASE))
    assert_true(exists(join(bench.mirrored(), "kept")))
    assert_false(exists(bench.staging()))


# Proves a file that is not what `InRelease` lists (other bytes, a shorter body, a longer one, a file that is gone) means the
# origin published between two reads: everything is read again, `InRelease` first, and the second read is taken.
# Catches a mirror that takes a file whose size or digest is not the listed one, or one that gives up at the first change.
def test_a_file_that_is_not_what_the_release_lists_is_read_again_once() raises:
    var path = "/repositories/acme/dists/web/main/binary-amd64/Packages"
    for n in range(4):
        var bench = Bench.new("mirror_again_" + String(n))
        bench.publish(listed())
        var replies = List[Reply]()
        if n == 0:
            replies.append(Reply.text("Package: other\n"))
        elif n == 1:
            replies.append(Reply.text("Package"))
        elif n == 2:
            replies.append(Reply.text("Package: hello\nand more bytes"))
        else:
            replies.append(Reply.missing())
        replies.append(Reply.body(packages().bytes))
        bench.origin.say(path, replies^)
        must(bench.index())
        assert_equal(bench.origin.count_of(RELEASE), 2, String(n))
        assert_equal(
            text_of(read_file(join(bench.mirrored(), "dists/web/main/binary-amd64/Packages"))), text_of(packages().bytes)
        )
        _ = bench^


# Proves a file that is wrong twice is `Unreachable` (`fetch_failed`), says what differed, and leaves the old mirror and no
# staging directory.
# Catches a mirror that swaps in a file that never matched its list.
def test_a_file_that_is_wrong_twice_fails_and_leaves_the_old_mirror() raises:
    var bench = Bench.new("mirror_twice")
    mkdir_p(bench.mirrored())
    put_file(join(bench.mirrored(), "kept"), "x")
    bench.publish(listed())
    var replies = List[Reply]()
    replies.append(Reply.text("Package: other\n"))
    bench.origin.say("/repositories/acme/dists/web/main/binary-amd64/Packages", replies^)
    var failed = bench.index()
    assert_equal(kind_of(failed), MirrorError.UNREACHABLE)
    var why = failed.value().message
    assert_true("twice" in why, why)
    assert_true("main/binary-amd64/Packages" in why, why)
    assert_true(exists(join(bench.mirrored(), "kept")))
    assert_false(exists(bench.staging()))


# Proves a coordinator or origin that cannot be read is `Unreachable` without a second try, for `InRelease` and for a listed
# file alike (a 502, a connection cut), and a sink that cannot write is `Io`.
# Catches a failing origin that is read again as if it had published twice, or a full disk reported as an unreachable origin.
def test_a_failing_coordinator_is_unreachable_and_a_failing_disk_is_io() raises:
    var file = "/repositories/acme/dists/web/main/i18n/Translation-en"
    for n in range(4):
        var bench = Bench.new("mirror_unreachable_" + String(n))
        bench.publish(listed())
        var path = String(file)
        var error = GetError.status(502)
        if n == 0:
            path = String(RELEASE)
        elif n == 2:
            error = GetError.truncated()
        elif n == 3:
            path = String(RELEASE)
            error = GetError.not_enrolled()
        var replies = List[Reply]()
        replies.append(Reply.fails(error))
        bench.origin.say(path, replies^)
        assert_equal(kind_of(bench.index()), MirrorError.UNREACHABLE, String(n))
        assert_equal(bench.origin.count_of(RELEASE), 1, String(n) + ": not read again")
        assert_false(exists(bench.staging()))
    for n in range(2):
        var bench = Bench.new("mirror_disk_" + String(n))
        bench.publish(listed())
        var replies = List[Reply]()
        replies.append(Reply.fails(GetError.sink("no storage space")))
        bench.origin.say(String(RELEASE) if n == 0 else String(file), replies^)
        assert_equal(kind_of(bench.index()), MirrorError.IO, String(n))


# Catches an `InRelease` the daemon would trust blindly: one over its bound, one with no `SHA256:` field, a line that is not
# three fields, a size or digest that is not one, a path with `..` or a `%`, and a path listed twice are each `Unreachable`, and
# no file is requested.
def test_a_release_that_is_no_list_is_refused() raises:
    var digest = repeat("ab", 32)
    var list_line = String(" ") + digest + " 12 main/binary-amd64/Packages\n"
    var texts = List[String]()
    texts.append("Origin: acme\n")
    texts.append("SHA256:\n " + digest + " 12\n")
    texts.append("SHA256:\n " + digest + " twelve main/binary-amd64/Packages\n")
    texts.append("SHA256:\n abc 12 main/binary-amd64/Packages\n")
    texts.append("SHA256:\n " + digest + " 12 main/binary-amd64/../Packages\n")
    texts.append("SHA256:\n " + digest + " 12 main/binary-amd64/P%41ckages\n")
    texts.append("SHA256:\n " + digest + " 12 main/binary-amd64//Packages\n")
    texts.append("SHA256:\n" + list_line + list_line)
    for n in range(len(texts) + 1):
        var bench = Bench.new("mirror_no_list_" + String(n))
        var replies = List[Reply]()
        if n < len(texts):
            replies.append(Reply.text(texts[n]))
        else:
            replies.append(Reply.fails(GetError.too_long(INRELEASE_MAX + 1, INRELEASE_MAX)))
        bench.origin.say(RELEASE, replies^)
        assert_equal(kind_of(bench.index()), MirrorError.UNREACHABLE, String(n))
        assert_strs(bench.origin.paths(), strs(RELEASE), String(n))
        assert_false(exists(bench.staging()), String(n))


# Proves an `InRelease` that lists nothing for the host (another architecture only) is mirrored as it is: apt, which reads it,
# says what is missing.
# Catches an index that fails, or makes empty directories, for a suite with nothing for the host.
def test_a_release_with_nothing_for_the_host_is_mirrored_alone() raises:
    var bench = Bench.new("mirror_nothing")
    bench.publish(other())
    must(bench.index())
    assert_strs(bench.tree(), strs("dists/", "dists/web/", "dists/web/InRelease"))


# Proves a mirror root that cannot be made (a file is in its place) is `Io`.
# Catches a mirror that reports an unwritable root as an unreachable origin or writes elsewhere.
def test_a_mirror_root_that_is_a_file_is_io() raises:
    var bench = Bench.new("mirror_root_file")
    put_file(bench.root, "x")
    bench.publish(listed())
    assert_equal(kind_of(bench.index()), MirrorError.IO)
    assert_equal(kind_of(bench.pool("pool/web/a.deb", sha256_hex(bytes_of("x")), 1)), MirrorError.IO)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
