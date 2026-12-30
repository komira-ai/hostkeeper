# =============================================================================
# test_repository_push_c.mojo -- the repository sets the coordinator pushes: the installers the host announces, the bound of a
# refusal's reason, the shared entries, the set's digest, and the private entries with their mirrors.
# =============================================================================
#
# The port of nine tests of crates/hostkeeper-daemon/src/repository_push_tests.rs:
# the_installers_and_the_installer_follow_the_set_applied,
# the_native_installer_is_added_only_once_and_only_when_the_host_can_run_it, a_reason_is_cut_at_a_character_boundary,
# a_refusal_reports_a_reason_of_at_most_the_bound, the_shared_entries_are_replaced_whole_and_snapshots_keep_their_value,
# the_digest_of_a_set_is_the_registrys, a_private_entry_is_written_with_the_uri_of_the_hosts_mirror,
# an_applied_set_removes_the_mirrors_it_does_not_keep and
# a_mirror_that_cannot_be_removed_is_logged_and_the_set_stays_in_force.
# The others are test_repository_push_a.mojo, test_repository_push_b.mojo and test_repository_push_hook.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import Sha256, hex_lower_array_32
from hostkeeper_install.announce import Announcement
from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_release.installer import Installer
from hostkeeper_release.registry import MIRROR_DIR, REPOSITORIES_DIR
from hostkeeper_release.registry_files import HostFile, render
from hostkeeper_steps._sys import join, mkdir_p, read_text

from hostkeeper_daemon.link_seam import MAX_REFUSAL_REASON
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.repository_shared import Applied, Managed, SharedRepositories, clip, installers as shared_installers
from hostkeeper_daemon.testing_assert import lines
from hostkeeper_daemon.testing_mirror_push import assert_strs, bytes_of, exists, put_file, repeat, strs
from hostkeeper_daemon.testing_mirror_push_rig import Rig, komira, private, set_of


def _names(items: List[Installer]) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.as_str())
    return out^


# Proves the installers the host announces follow the entries in use: apt is not there before a set is applied, and is after,
# once, without a restart; the entries the installer reads are the set's at its next step.
# Catches an announcement that needs a restart to list apt, or a snapshot that changes under a step that holds it.
def test_the_installers_and_the_installer_follow_the_set_applied() raises:
    var rig = Rig.new("push_installers")
    assert_equal(len(rig.push.installers(Announcement())), 0)
    var snapshot = rig.ports.repositories.snapshot()
    rig.push.apply(komira(1, 1))
    assert_strs(_names(rig.push.installers(Announcement())), strs("apt"))
    assert_true(snapshot.is_empty(), "a snapshot taken before is not changed")
    var now = rig.ports.repositories.snapshot()
    var stable = now.get("komira-stable")
    assert_true(Bool(stable))
    assert_equal(stable.value().suite, "stable")
    assert_equal(stable.value().keyring, join(rig.live, "komira.gpg"))
    rig.push.apply(komira(2, 2))
    assert_strs(_names(rig.push.installers(Announcement())), strs("apt"))


# Proves apt is listed once when the daemon announced it at its start, and not added for a host that cannot run it or has no
# repository directory to manage.
# Catches an announcement that lists apt twice, or lists it for a host that cannot run it.
def test_the_native_installer_is_added_only_once_and_only_when_the_host_can_run_it() raises:
    var rig = Rig.new("push_native")
    var started = Announcement()
    started.installers.append(Installer.APT)
    rig.push.apply(komira(1, 1))
    assert_strs(_names(shared_installers(started, rig.ports.repositories, rig.ports.managed)), strs("apt"))
    var ports = rig.ports.copy()
    var managed = ports.managed.value().copy()
    ports.managed = Optional[Managed](Managed(managed.dir, managed.owner_uid, Optional[Installer]()))
    assert_equal(len(shared_installers(Announcement(), ports.repositories, ports.managed)), 0)
    ports.managed = Optional[Managed]()
    assert_equal(len(shared_installers(Announcement(), ports.repositories, ports.managed)), 0)
    assert_false(Bool(rig.push_over(ports)), "a host with no repository directory has no sink")


# Proves a refusal's reason is cut to the bytes the coordinator reads at a character boundary: two-byte and three-byte
# characters are cut whole, a short reason is kept, and the empty one.
# Catches a cut in the middle of a character, which the coordinator would refuse to read.
def test_a_reason_is_cut_at_a_character_boundary() raises:
    assert_equal(clip("short"), "short")
    assert_equal(clip(""), "")
    assert_equal(clip(repeat("é", 200)), repeat("é", 128))
    assert_equal(clip(repeat("€", 100)), repeat("€", 85))
    var exact = repeat("a", MAX_REFUSAL_REASON)
    assert_equal(clip(exact), exact)
    assert_equal(clip(exact + "b"), exact)


# Proves a long refusal is reported cut: the reason of a refused set is at most 256 bytes.
# Catches a report whose reason is longer than the coordinator takes.
def test_a_refusal_reports_a_reason_of_at_most_the_bound() raises:
    var rig = Rig.new("push_long_reason")
    var bad = komira(1, 1)
    bad.digest = repeat("0", 64)
    bad.entries[0].name = repeat("n", 400)
    rig.push.apply(bad)
    var report = rig.push.report()
    assert_true(Bool(report.refused))
    var refused = report.refused.value().copy()
    assert_true(refused.reason.byte_length() > 0)
    assert_true(refused.reason.byte_length() <= MAX_REFUSAL_REASON)


# Proves the shared entries are one value for every copy, a snapshot is not changed by a later replacement, and a handle made by
# default holds none.
# Catches a handle whose copies diverge, or a snapshot that follows a replacement.
def test_the_shared_entries_are_replaced_whole_and_snapshots_keep_their_value() raises:
    var shared = SharedRepositories()
    assert_true(shared.snapshot().is_empty())
    var other = shared.copy()
    var before = shared.snapshot()
    var rig = Rig.new("push_shared")
    rig.push.apply(komira(1, 1))
    other.replace(rig.ports.repositories.snapshot())
    assert_true(before.is_empty())
    assert_strs(shared.snapshot().names(), strs("komira-stable", "komira-testing"))


# Proves the staged files' digest is what the coordinator computes: the SHA-256 over what the set is written as for the
# production directory.
# Catches a digest taken over other bytes than the files, which every host would refuse.
def test_the_digest_of_a_set_is_the_registrys() raises:
    var set = komira(1, 1)
    var files = render(set.entries, REPOSITORIES_DIR, MIRROR_DIR)
    var ordered = List[HostFile]()
    for file in files:
        var at = 0
        while at < len(ordered) and ordered[at].name < file.name:
            at += 1
        ordered.insert(at, file.copy())
    var hasher = Sha256()
    for file in ordered:
        hasher.update(Span(bytes_of(file.name)))
        var zero = List[UInt8]()
        zero.append(UInt8(0))
        hasher.update(Span(zero))
        var size = UInt64(len(file.bytes))
        var length = List[UInt8]()
        for i in range(8):
            length.append(UInt8((size >> UInt64(8 * (7 - i))) & 0xFF))
        hasher.update(Span(length))
        hasher.update(Span(file.bytes))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    assert_equal(set.digest, hex_lower_array_32(digest))


# Proves a private entry is written for the host's own mirror: its sources file names `file:<mirror root>/<name>` with the
# host's group as the suite, the loader takes it as the entry's URI, the set's digest (computed at the production directories)
# still matches, and the same set is adopted as it is the next time.
# Catches a private entry that is written with the origin's URI, which the host would read without the coordinator.
def test_a_private_entry_is_written_with_the_uri_of_the_hosts_mirror() raises:
    var rig = Rig.new("push_private")
    var entries = List[RepositoryEntry]()
    entries.append(private("acme", "web", 1))
    var set = set_of(1, entries^)
    assert_equal(rig.push.apply_set(set), Applied.written())
    var uri = "file:" + rig.mirror() + "/acme"
    var text = read_text(join(rig.live, "acme-web.sources"))
    assert_true(("URIs: " + uri + "\nSuites: web\n") in text, text)
    var held = rig.ports.repositories.snapshot()
    var loaded = held.get("acme-web")
    assert_true(Bool(loaded))
    assert_equal(loaded.value().uri, uri)
    assert_equal(loaded.value().suite, "web")
    assert_equal(rig.push.apply_set(set), Applied.adopted())


# Proves an applied set removes the mirrors it does not keep, whether it was written or its files were already in place: a
# mirror of a repository the set does not name, and one of the entry's repository holding another group's suite (the host
# moved), go; the mirror of the entry's own suite stays.
# Catches a set that leaves another group's package files on the host.
def test_an_applied_set_removes_the_mirrors_it_does_not_keep() raises:
    var rig = Rig.new("push_prune")
    var web_entries = List[RepositoryEntry]()
    web_entries.append(private("acme", "web", 1))
    var web = set_of(1, web_entries^)
    rig.mirrored("acme/dists/web/InRelease")
    rig.mirrored("old/dists/web/InRelease")
    assert_equal(rig.push.apply_set(web), Applied.written())
    assert_false(exists(join(rig.mirror(), "old")))
    assert_true(exists(join(rig.mirror(), "acme/dists/web/InRelease")))

    rig.mirrored("old/dists/web/InRelease")
    assert_equal(rig.push.apply_set(web), Applied.adopted())
    assert_false(exists(join(rig.mirror(), "old")))

    var dev_entries = List[RepositoryEntry]()
    dev_entries.append(private("acme", "dev", 1))
    var dev = set_of(2, dev_entries^)
    assert_equal(rig.push.apply_set(dev), Applied.written())
    assert_false(exists(join(rig.mirror(), "acme")))


# Proves a mirror that cannot be removed does not undo the set: it is in force, and the log says what was not removed.
# Catches a set that is dropped, or silently kept with stale mirrors, when its mirrors cannot be listed.
def test_a_mirror_that_cannot_be_removed_is_logged_and_the_set_stays_in_force() raises:
    var rig = Rig.new("push_prune_fails")
    mkdir_p(parent_path(rig.mirror()))
    put_file(rig.mirror(), "a file where the mirrors belong")
    var entries = List[RepositoryEntry]()
    entries.append(private("acme", "web", 1))
    var set = set_of(1, entries^)
    rig.push.apply(set)
    assert_strs(rig.in_use(), strs("acme-web"))
    assert_equal(rig.push.report().generation, 1)
    var found = False
    for line in lines(rig.log):
        if line.startswith("error: a mirror the set does not keep is not removed: "):
            found = True
    assert_true(found, "the log says it")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
