# =============================================================================
# test_picks.mojo -- the build picked for a host: which entry of a kept release a host is ordered, and why none.
# =============================================================================
#
# The pure tests of crates/hostkeeper-coordinator/src/picks_tests.rs and picks_private_tests.rs (the bounds of a
# daemon's list, what the fleet keeps of what a daemon said, an artifact entry that needs the private-repository
# feature) and new behaviour tests of `pick` (crates/hostkeeper-coordinator/src/picks.rs), each derived from the Rust
# code on main (the lines are in the docstring of the test). The tests of those two Rust files that run a `Coordinator`
# rig (`the_gate_the_plan_and_a_force_follow_the_pick`, `only_a_good_list_of_a_target_v1_daemon_is_kept`,
# `a_drift_is_kept_beside_the_list_and_a_bad_one_is_left_out`, the registry's change of a repository) are not ported:
# the drift and the macOS sources are not kept by this package. The fleets are built by hand: one daemon `d1` of the
# service `web`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, PackageDigest, Platform

from hostkeeper_decide.consts import ARCHIVE_INSTALLER, PRIVATE_FEATURE, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.decide_types import Skip
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.picks import Pick, index_platform, order_of, pick, picked, skip, unpicked
from hostkeeper_decide.picks_state import EntryReadiness, Heard, MAX_INSTALLERS, PickEntry, Picks, Release
from hostkeeper_decide.testing import apt_entry, beat, digest, id, version

comptime NOW: Int = 1_000
comptime SERVICE: StaticString = "web"


def _entry(installer: String, n: Int) -> PickEntry:
    """An artifact entry of `installer` pinned by `digest(n)`, with no location."""
    return PickEntry(installer, digest(n))


def _channel(installer: String, channel: String, n: Int) -> PickEntry:
    """A repository entry of `installer` in `channel`, pinned by `digest(n)`."""
    var out = PickEntry(installer, digest(n))
    out.repository = Optional[String](channel)
    return out^


def _stored(installer: String, stores: List[String], n: Int) -> PickEntry:
    """An artifact entry of `installer` pinned by `digest(n)` with one location in each of `stores`."""
    var out = PickEntry(installer, digest(n))
    out.stores = stores.copy()
    return out^


def _one(var a: PickEntry) -> List[PickEntry]:
    var out = List[PickEntry]()
    out.append(a^)
    return out^


def _two(var a: PickEntry, var b: PickEntry) -> List[PickEntry]:
    var out = List[PickEntry]()
    out.append(a^)
    out.append(b^)
    return out^


def _pair(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _release(platform: String, var entries: List[PickEntry]) -> Release:
    """A release whose one list is `platform`'s (in the registry's spelling)."""
    var out = Release()
    out.targets.put(platform, entries^)
    return out^


def _features(target: Bool, private: Bool) -> List[String]:
    var out = List[String]()
    if target:
        out.append(String(TARGET_FEATURE))
    if private:
        out.append(String(PRIVATE_FEATURE))
    return out^


def _daemon(
    platform: Platform,
    features: List[String],
    heard: Bool,
    listed: List[String],
    running: String,
    runs: Bool,
) raises -> Fleet:
    """A fleet of one daemon `d1` of `platform` that announced `features`. When `heard` it said it lists `listed` and,
    when `running` is not empty, that it runs `web` with the installer `running`; when `runs` it has a healthy record
    of `web`, which its last heartbeat lists."""
    var f = Fleet(0, QUIET_START)
    var node = Node(String("daemon"), platform, NOW)
    node.features = features.copy()
    if runs:
        var b = beat("1.0")
        b.platform = platform
        f.record_named_in(String(SERVICE), id("d1"), "daemon", b^, NOW)
        node.announced.put(String(SERVICE), Health.HEALTHY)
    f.note_node(id("d1"), node^)
    if heard:
        var said = SMap[String]()
        if running.byte_length() > 0:
            said.put(String(SERVICE), running)
        var parsed = Heard.of(listed.copy(), said^)
        f.picks.hear("d1", parsed.take())
    return f^


def _kept(mut f: Fleet, var release: Release) raises:
    """Keeps `release` as the release of `web` at 2.0."""
    f.picks.keep_one(String(SERVICE), version("2.0"), release^)


def _found(f: Fleet) raises -> Pick:
    """The pick for `d1` of `web` at 2.0."""
    return pick(f, String(SERVICE), version("2.0"), id("d1"))


def _digest_of(found: Pick) -> String:
    """The digest of the entry a pick found, or `-` for a pick that found none."""
    if found.kind != Pick.ENTRY:
        return String("-")
    return found.entry.value().digest.copy()


# ---- the platform ------------------------------------------------------------------------------------


def test_the_index_spells_each_platform_as_the_registry_does() raises:
    """registry.rs index_platform: the wire's three platforms are `linux-x86_64`, `linux-arm64` and `macos-arm64` (the
    Mac, which the wire spells `darwin-arm64`), the keys of a release's lists. Catches a list looked up under the wire's
    spelling, which no release has."""
    assert_equal(index_platform(Platform.LINUX_X86_64), "linux-x86_64")
    assert_equal(index_platform(Platform.LINUX_ARM64), "linux-arm64")
    assert_equal(index_platform(Platform.DARWIN_ARM64), "macos-arm64")


def test_a_host_is_picked_from_the_list_of_its_own_platform() raises:
    """picks.rs:263-269: an arm daemon is picked the entry of the `linux-arm64` list, an x86 daemon of the same release
    is picked nothing (`NoTarget`: the release has no list for it, whatever its daemon lists), and a Mac is picked from
    the `macos-arm64` list. Catches a platform read from another host or a list of another platform used."""
    var listed: List[String] = ["apt", "macos-pkg"]
    var arm = _daemon(Platform.LINUX_ARM64, _features(True, False), True, listed, "", False)
    _kept(arm, _release("linux-arm64", _one(apt_entry(7))))
    assert_equal(_found(arm).kind, Pick.ENTRY)
    assert_equal(_digest_of(_found(arm)), digest(7))
    var x86 = _daemon(Platform.LINUX_X86_64, _features(True, False), True, listed, "", False)
    _kept(x86, _release("linux-arm64", _one(apt_entry(7))))
    assert_equal(_found(x86).kind, Pick.NO_TARGET)
    var mac = _daemon(Platform.DARWIN_ARM64, _features(True, False), True, listed, "", False)
    _kept(mac, _release("macos-arm64", _one(_entry("macos-pkg", 8))))
    assert_equal(_digest_of(_found(mac)), digest(8))


def test_a_host_the_fleet_has_no_word_of_is_picked_no_target() raises:
    """picks.rs:263-269: a host with no node and no record of the service has no platform, so the release has no list
    for it: `NoTarget`, before the daemon's features and its list are read. Catches a host that was never heard
    taken for one of a platform."""
    var f = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    _kept(f, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(pick(f, String(SERVICE), version("2.0"), id("ghost")).kind, Pick.NO_TARGET)
    assert_equal(pick(f, String(SERVICE), version("2.0"), id("d1")).kind, Pick.ENTRY)


# ---- the daemon's word -------------------------------------------------------------------------------


def test_a_daemon_without_target_v1_is_picked_no_build_for_host() raises:
    """picks.rs:271-273 (and picks_tests.rs `the_gate_the_plan_and_a_force_follow_the_pick`: d1 without the feature is
    `no_build_for_host`, the Mac `no_target`): a daemon that did not announce `target-v1` lists nothing a pick can name,
    though the release has a list for its platform, and says `NoBuildForHost`; a host of a platform the release has no
    list for says `NoTarget` first. Catches an entry picked for a daemon that does not take targets."""
    var old = _daemon(Platform.LINUX_X86_64, _features(False, False), True, ["apt"], "", False)
    _kept(old, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(_found(old).kind, Pick.NO_BUILD_FOR_HOST)
    var mac = _daemon(Platform.DARWIN_ARM64, _features(False, False), True, ["apt"], "", False)
    _kept(mac, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(_found(mac).kind, Pick.NO_TARGET)


def test_a_daemon_whose_list_is_not_read_yet_is_picked_unheard_and_named_not_a_member() raises:
    """picks.rs:274-277,315-330: a `target-v1` daemon the coordinator has read no list of is `Unheard`, which `skip`
    names `NotAMember` and `unpicked` does not count as a host the release picked nothing by its own choice; every
    other kind is. Catches an unheard daemon counted as unpicked, which would drop it from the plan before its list
    is read."""
    var f = _daemon(Platform.LINUX_X86_64, _features(True, False), False, List[String](), "", False)
    _kept(f, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(_found(f).kind, Pick.UNHEARD)
    assert_equal(skip(f, String(SERVICE), version("2.0"), id("d1")).value(), Skip.NOT_A_MEMBER)
    assert_false(unpicked(f, String(SERVICE), version("2.0"), id("d1")))
    assert_false(picked(f, String(SERVICE), version("2.0"), id("d1")))
    var no_release = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    assert_equal(skip(no_release, String(SERVICE), version("2.0"), id("d1")).value(), Skip.NO_BUILD_FOR_HOST)
    assert_true(unpicked(no_release, String(SERVICE), version("2.0"), id("d1")))
    var no_list = _daemon(Platform.LINUX_ARM64, _features(True, False), True, ["apt"], "", False)
    _kept(no_list, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(skip(no_list, String(SERVICE), version("2.0"), id("d1")).value(), Skip.NO_TARGET)
    var dropped = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "snap", True)
    _kept(dropped, _release("linux-x86_64", _one(apt_entry(1))))
    assert_equal(skip(dropped, String(SERVICE), version("2.0"), id("d1")).value(), Skip.INSTALLER_DROPPED)
    assert_true(unpicked(dropped, String(SERVICE), version("2.0"), id("d1")))
    var ok = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    _kept(ok, _release("linux-x86_64", _one(apt_entry(1))))
    assert_false(Bool(skip(ok, String(SERVICE), version("2.0"), id("d1"))))
    assert_true(picked(ok, String(SERVICE), version("2.0"), id("d1")))


# ---- the entry --------------------------------------------------------------------------------------


def test_a_host_that_does_not_run_the_service_takes_the_first_entry_its_daemon_lists() raises:
    """picks.rs:279-280,298-302: a host that runs nothing of the service is picked the first entry of its list whose
    installer its daemon lists, whatever stands before it; the entry of the archive installer is never picked, though
    the daemon lists it and the release names it, and a list of nothing else picks no build. Catches an entry of the
    archive picked, or the first entry taken whether or not the daemon lists its installer."""
    var entries = List[PickEntry]()
    entries.append(_entry(String(ARCHIVE_INSTALLER), 1))
    entries.append(_entry("snap", 2))
    entries.append(_entry("deb", 3))
    var f = _daemon(
        Platform.LINUX_X86_64, _features(True, False), True, _pair(String(ARCHIVE_INSTALLER), "deb"), "", False
    )
    _kept(f, _release("linux-x86_64", entries.copy()))
    assert_equal(_digest_of(_found(f)), digest(3), "the first entry the daemon lists, past the archive's and the snap")
    var only_archive = _daemon(
        Platform.LINUX_X86_64, _features(True, False), True, [String(ARCHIVE_INSTALLER)], "", False
    )
    _kept(only_archive, _release("linux-x86_64", _one(_entry(String(ARCHIVE_INSTALLER), 1))))
    assert_equal(_found(only_archive).kind, Pick.NO_BUILD_FOR_HOST)
    var unlisted = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    _kept(unlisted, _release("linux-x86_64", entries^))
    assert_equal(_found(unlisted).kind, Pick.NO_BUILD_FOR_HOST)


def test_a_host_that_runs_the_service_keeps_the_installer_it_runs_it_with() raises:
    """picks.rs:281-297 (the first rule of the module's header): a host that runs the service takes the entry of the
    installer it runs it with, wherever it stands in the list, while its daemon lists that installer; else it is picked
    nothing (`InstallerDropped`), though another listed installer has an entry. Catches a host moved off its installer
    or one whose installer the daemon dropped ordered another."""
    var both = _two(apt_entry(1), _entry("deb", 2))
    var f = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt", "deb"], "deb", True)
    _kept(f, _release("linux-x86_64", both.copy()))
    assert_equal(_digest_of(_found(f)), digest(2), "the deb entry, though the apt entry stands first")
    var other = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt", "deb"], "snap", True)
    _kept(other, _release("linux-x86_64", both.copy()))
    assert_equal(_found(other).kind, Pick.INSTALLER_DROPPED)
    var unlisted = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "deb", True)
    _kept(unlisted, _release("linux-x86_64", both^))
    assert_equal(_found(unlisted).kind, Pick.INSTALLER_DROPPED, "the daemon no longer lists deb")


def test_a_host_that_runs_the_service_from_archives_moves_to_the_first_native_entry() raises:
    """picks.rs:281-297, release docs `is_native_entry`: a host that runs the service from archives (it names no
    installer, or the archive's) whose daemon still lists the archive installer is picked the first native entry of
    the list its daemon lists, a repository entry or one of `apt` and `macos-pkg`, skipping a non-native entry
    before it (a `deb` here); one whose daemon no longer lists the archive installer, or whose list has no native
    entry it lists, is picked nothing. Catches a host moved to a non-native installer, or moved by a daemon that
    cannot make the move."""
    var entries = _two(_entry("deb", 1), apt_entry(2))
    var archive = String(ARCHIVE_INSTALLER)
    var listed: List[String] = [archive, "deb", "apt"]
    var silent = _daemon(Platform.LINUX_X86_64, _features(True, False), True, listed, "", True)
    _kept(silent, _release("linux-x86_64", entries.copy()))
    assert_equal(_digest_of(_found(silent)), digest(2), "no installer named: the first native entry, past the deb")
    var named = _daemon(Platform.LINUX_X86_64, _features(True, False), True, listed, archive, True)
    _kept(named, _release("linux-x86_64", entries.copy()))
    assert_equal(_digest_of(_found(named)), digest(2), "the archive named")
    var no_move = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["deb", "apt"], "", True)
    _kept(no_move, _release("linux-x86_64", entries.copy()))
    assert_equal(_found(no_move).kind, Pick.INSTALLER_DROPPED, "the daemon no longer lists the archive installer")
    var no_native = _daemon(Platform.LINUX_X86_64, _features(True, False), True, _pair(archive, "deb"), "", True)
    _kept(no_native, _release("linux-x86_64", _one(_entry("deb", 1))))
    assert_equal(_found(no_native).kind, Pick.INSTALLER_DROPPED, "no native entry")
    var unlisted_native = _daemon(Platform.LINUX_X86_64, _features(True, False), True, _pair(archive, "deb"), "", True)
    _kept(unlisted_native, _release("linux-x86_64", entries^))
    assert_equal(_found(unlisted_native).kind, Pick.INSTALLER_DROPPED, "the native entry is of an installer not listed")
    var channel = _daemon(Platform.LINUX_X86_64, _features(True, False), True, _pair(archive, "snap"), "", True)
    _kept(channel, _release("linux-x86_64", _one(_channel("snap", "komira-testing", 5))))
    assert_equal(_digest_of(_found(channel)), digest(5), "a repository entry is native whatever its installer")
    var mac = _daemon(Platform.DARWIN_ARM64, _features(True, False), True, _pair(archive, "macos-pkg"), "", True)
    _kept(mac, _release("macos-arm64", _one(_entry("macos-pkg", 6))))
    assert_equal(_digest_of(_found(mac)), digest(6), "a `macos-pkg` entry is native")


def test_an_entry_is_native_when_it_names_a_repository_or_is_apt_or_macos_pkg() raises:
    """hostkeeper-release `is_native_entry` as `PickEntry.is_native` reads it: a repository entry, `apt` and
    `macos-pkg` are native; a `deb` or a `snap` artifact is not, and nor is the archive's. Catches a move that picks
    an installer the release does not call native."""
    assert_true(_channel("deb", "komira", 1).is_native())
    assert_true(_entry("apt", 1).is_native())
    assert_true(_entry("macos-pkg", 1).is_native())
    assert_false(_entry("deb", 1).is_native())
    assert_false(_entry("snap", 1).is_native())
    assert_false(_entry(String(ARCHIVE_INSTALLER), 1).is_native())


# ---- the private entries ----------------------------------------------------------------------------


def _private_channels() -> SSet:
    var out = SSet()
    _ = out.add("priv")
    return out^


def test_a_private_repository_entry_is_picked_only_for_a_daemon_that_reads_private_repositories() raises:
    """picks_private_tests.rs `a_private_repository_entry_is_picked_only_for_a_daemon_that_reads_private_repositories`
    (picks.rs:303-310): an entry naming a channel of a private repository is picked for a daemon that announced
    `private-repository-v1` and `NoTarget` for one that did not; an entry of a public channel is picked for both; with
    no private channel kept (the repository made public) the entry is picked. Catches an older daemon ordered an entry
    it cannot install, or the rule applied to every pick."""
    var entry = _channel("apt", "priv", 4)
    var reads = _daemon(Platform.LINUX_X86_64, _features(True, True), True, ["apt"], "", False)
    reads.picks.keep_private(_private_channels())
    _kept(reads, _release("linux-x86_64", _one(entry.copy())))
    assert_equal(_digest_of(_found(reads)), digest(4))
    var older = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    older.picks.keep_private(_private_channels())
    _kept(older, _release("linux-x86_64", _one(entry.copy())))
    assert_equal(_found(older).kind, Pick.NO_TARGET)
    var public = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    public.picks.keep_private(_private_channels())
    _kept(public, _release("linux-x86_64", _one(_channel("apt", "komira-testing", 5))))
    assert_equal(_digest_of(_found(public)), digest(5), "a public channel")
    var lifted = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    lifted.picks.keep_private(SSet())
    _kept(lifted, _release("linux-x86_64", _one(entry^)))
    assert_equal(_digest_of(_found(lifted)), digest(4), "no channel is private any more")


def test_an_artifact_entry_in_the_coordinator_store_needs_the_same_daemon() raises:
    """picks_private_tests.rs `an_artifact_entry_in_the_coordinator_store_needs_the_same_daemon`: an artifact entry all
    of whose locations are in the store `coordinator` is `NoTarget` for a daemon that did not announce the feature
    and picked for one that did; an entry with one location elsewhere, and an entry with no location, are picked for
    both. Catches a Mac ordered a package it can only fetch from a store it does not have, or a public entry caught
    by the rule."""
    var inside: List[String] = ["coordinator", "coordinator"]
    var mixed: List[String] = ["coordinator", "github"]
    var outside: List[String] = ["github"]
    var cases = List[PickEntry]()
    cases.append(_stored("macos-pkg", inside, 1))
    cases.append(_stored("macos-pkg", mixed, 2))
    cases.append(_stored("macos-pkg", outside, 3))
    cases.append(_stored("macos-pkg", List[String](), 4))
    var older_sees = List[Bool]()
    older_sees.append(False)
    older_sees.append(True)
    older_sees.append(True)
    older_sees.append(True)
    for i in range(len(cases)):
        var older = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["macos-pkg"], "", False)
        _kept(older, _release("linux-x86_64", _one(cases[i].copy())))
        assert_equal(_found(older).kind == Pick.ENTRY, older_sees[i], "a daemon without the feature: case " + String(i))
        var reads = _daemon(Platform.LINUX_X86_64, _features(True, True), True, ["macos-pkg"], "", False)
        _kept(reads, _release("linux-x86_64", _one(cases[i].copy())))
        assert_equal(_found(reads).kind, Pick.ENTRY, "a daemon with the feature: case " + String(i))


def test_an_artifact_entry_with_no_location_is_not_private() raises:
    """picks_private_tests.rs `an_artifact_entry_with_no_location_is_not_private`: an artifact entry is private only
    when it has locations and every one of them is in the store `coordinator`: with no location it is not, with one
    `coordinator` location it is, with one `coordinator` and one `github` location it is not; a repository entry is
    private only when its channel is a private repository's. Catches an entry with no location (one a stored release may
    hold) taken as private, which would pick every daemon without the feature nothing for it."""
    var picks = Picks()
    picks.keep_private(_private_channels())
    assert_false(picks.is_private(_stored("macos-pkg", List[String](), 1)))
    assert_true(picks.is_private(_stored("macos-pkg", ["coordinator"], 1)))
    assert_false(picks.is_private(_stored("macos-pkg", ["coordinator", "github"], 1)))
    assert_false(picks.is_private(_stored("macos-pkg", ["github", "coordinator"], 1)))
    assert_true(picks.is_private(_channel("apt", "priv", 1)))
    assert_false(picks.is_private(_channel("apt", "komira-testing", 1)))


# ---- the order --------------------------------------------------------------------------------------


def test_an_order_carries_the_digest_of_the_entry_and_of_the_index_kept_with_the_release() raises:
    """picks.rs:349-371 `order_of`: the order of a picked host names the entry, its package digest and the digest of
    the release index kept with the release (none for a release set without one); a host picked no entry, and an
    entry whose digest is no package digest, order nothing. Catches an order that drops the index digest or names
    another entry's."""
    var f = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    var release = _release("linux-x86_64", _one(apt_entry(1)))
    _kept(f, release.copy())
    var plain = order_of(f, String(SERVICE), version("2.0"), id("d1"))
    assert_true(Bool(plain))
    assert_equal(plain.value().digest.as_str(), digest(1))
    assert_false(Bool(plain.value().index_digest))
    assert_equal(plain.value().entry.installer, "apt")
    release.index_digest = PackageDigest.parse(digest(9))
    _kept(f, release^)
    var indexed = order_of(f, String(SERVICE), version("2.0"), id("d1"))
    assert_equal(indexed.value().digest.as_str(), digest(1))
    assert_equal(indexed.value().index_digest.value().as_str(), digest(9))
    var unpicked_host = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["snap"], "", False)
    _kept(unpicked_host, _release("linux-x86_64", _one(apt_entry(1))))
    assert_false(Bool(order_of(unpicked_host, String(SERVICE), version("2.0"), id("d1"))))
    var bad = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    _kept(bad, _release("linux-x86_64", _one(PickEntry(String("apt"), String("not-a-digest")))))
    assert_equal(_found(bad).kind, Pick.ENTRY)
    assert_false(Bool(order_of(bad, String(SERVICE), version("2.0"), id("d1"))))


# ---- what a daemon said -----------------------------------------------------------------------------


def _name(n: Int) -> String:
    """The installer name of 32 bytes that begins with the two digits of `n`."""
    var out = String()
    if n < 10:
        out += "0"
    out += String(n)
    for _ in range(30):
        out += "a"
    return out^


def _heard(var listed: List[String], installer: String) -> Optional[Heard]:
    """What a heartbeat that lists `listed` and runs `web` with `installer` (when it names one) says."""
    var running = SMap[String]()
    if installer.byte_length() > 0:
        running.put(String(SERVICE), installer)
    return Heard.of(listed^, running^)


def test_a_list_is_read_only_within_its_bounds() raises:
    """picks_tests.rs `a_list_is_read_only_within_its_bounds`: a list of `MAX_INSTALLERS` distinct names of 32 bytes is
    read, with the installer of each service that names one; one more installer, one listed twice, an empty name, one of
    33 bytes, one with a capital or a dot, and a service's installer that breaks the same rule are each refused whole.
    Catches a list over the bound or with a bad name kept, which the pick would match against."""
    var names = List[String]()
    for n in range(MAX_INSTALLERS):
        names.append(_name(n))
    var kept = _heard(names.copy(), names[0])
    assert_true(Bool(kept))
    assert_equal(len(kept.value().listed), MAX_INSTALLERS)
    assert_equal(kept.value().listed[15], _name(15), "in its order")
    assert_equal(kept.value().running.get(String(SERVICE)).value(), names[0])
    var over = names.copy()
    over.append("tarball")
    assert_false(Bool(_heard(over^, "")), "one installer more")
    assert_false(Bool(_heard(["deb", "deb"], "")), "one listed twice")
    assert_false(Bool(_heard([""], "")), "an empty name")
    var long = String()
    for _ in range(33):
        long += "a"
    assert_false(Bool(_heard([long], "")), "33 bytes")
    assert_false(Bool(_heard(["Deb", "rpm.x"], "")), "a capital and a dot")
    assert_false(Bool(_heard(["deb"], "Tarball")), "an installer of a service that breaks the rule")
    assert_true(Bool(_heard(List[String](), "")), "a daemon that lists none says so")


def test_the_fleet_keeps_the_list_a_daemon_said_until_the_host_is_forgotten() raises:
    """picks_tests.rs `only_a_good_list_of_a_target_v1_daemon_is_kept` (the part that needs no coordinator), picks.rs:
    `listed`, `running`, `forget`: what a daemon said is kept per host, with the installer it runs each service with; a
    host that said nothing, and a service the daemon names no installer for, have none; a host released as it retires
    leaves no list behind. Catches a list kept for another host or one that outlives its host."""
    var picks = Picks()
    var running = SMap[String]()
    running.put(String(SERVICE), "deb")
    var heard = Heard.of(_pair(String(ARCHIVE_INSTALLER), "deb"), running^)
    picks.hear("d1", heard.take())
    var listed = picks.listed("d1")
    assert_equal(len(listed.value()), 2)
    assert_equal(listed.value()[0], String(ARCHIVE_INSTALLER))
    assert_equal(listed.value()[1], "deb")
    assert_equal(picks.running("d1", String(SERVICE)).value(), "deb")
    assert_false(Bool(picks.running("d1", "other")), "a service the daemon names no installer for")
    assert_false(Bool(picks.listed("d2")))
    assert_false(Bool(picks.running("d2", String(SERVICE))), "a host that said nothing")
    picks.forget("d1")
    assert_false(Bool(picks.listed("d1")))
    assert_false(Bool(picks.running("d1", String(SERVICE))))


# ---- the builders -----------------------------------------------------------------------------------


def test_the_digest_builder_spells_a_byte_in_lower_case_hex() raises:
    """testing.mojo `digest`: the digest of `n` is the two hex digits of `n`, in lower case, 32 times: a package digest
    the wire reads (64 characters of `0-9a-f`), for every byte. Catches a builder whose digest for a hex letter is no
    package digest."""
    var all_letters = String()
    for _ in range(32):
        all_letters += "ab"
    assert_equal(digest(171), all_letters)
    var zeros = String()
    for _ in range(32):
        zeros += "00"
    assert_equal(digest(0), zeros)
    for n in range(256):
        var text = digest(n)
        assert_equal(text.byte_length(), 64)
        assert_true(Bool(PackageDigest.parse(text)), String(n))


# Proves: an entry has no readiness policy until one is set, and the policy it carries survives the copy a pick makes of
# the entry into its `Ordered`; two policies are equal exactly when both numbers are.
# Catches: a readiness restart that reads the policy of the manifest of another entry, or no policy for an order the pick
# found.
def test_an_entry_carries_the_readiness_policy_of_its_manifest_through_the_pick() raises:
    """picks_state.mojo `EntryReadiness`: set on an entry, kept by `order_of`."""
    var fleet = _daemon(Platform.LINUX_X86_64, _features(True, False), True, ["apt"], "", False)
    var plain = apt_entry(1)
    assert_false(Bool(plain.readiness))
    var entry = apt_entry(1)
    entry.readiness = Optional[EntryReadiness](EntryReadiness(300, 2))
    _kept(fleet, _release("linux-x86_64", _one(entry^)))
    var ordered = order_of(fleet, String(SERVICE), version("2.0"), id("d1"))
    assert_true(Bool(ordered))
    assert_true(Bool(ordered.value().entry.readiness))
    assert_true(ordered.value().entry.readiness.value() == EntryReadiness(300, 2))
    assert_true(EntryReadiness(300, 2) != EntryReadiness(300, 3))
    assert_true(EntryReadiness(300, 2) != EntryReadiness(60, 2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
