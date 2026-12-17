# =============================================================================
# test_native.mojo -- the rules of a native entry.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/native.rs (packages-native
# sections 10.2 to 10.4): which installers are native, the hook of a native
# entry (an empty `hook.command`, or an absolute program of the package;
# `hook.boot` needs a command for every installer), a `macos-pkg` entry with no
# attestation, and the list of the service `hostkeeper`: one native entry and
# no `hostkeeper-archive` entry. Each is judged by the coordinator
# (`check_targets`, `check_entry`) and, where it is a manifest's, by the daemon
# (`check_manifest_for`) the same way. A refusal is asserted by its kind and by
# its full text, exactly.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Blob, Hook, Location, Manifest, Target, TargetList
from hostkeeper_release.installer import ARCHIVE_INSTALLER, Installer
from hostkeeper_release.manifest import check_manifest, check_manifest_for
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_release.target import (
    EntryError,
    TargetError,
    check_entry,
    check_targets,
    is_native_entry,
)
from hostkeeper_testkit.release_manifests import (
    LINUX,
    digest,
    entry as entry_of,
    hook as hook_of,
    location,
    manifest as manifest_of,
    named,
    platform_of,
    repository_entry,
    targets,
    unlisted,
    web,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _strings(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _installer_of(entry: Target) -> Installer:
    """The installer the entry names, apt when this package knows none of that name."""
    try:
        return Installer.parse(entry.installer)
    except:
        return Installer.APT


def _entry_error(entry: Target) raises -> EntryError:
    """The coordinator's refusal of `entry`; raises when it is taken."""
    var installer = _installer_of(entry)
    var caught = Optional[EntryError]()
    var _a0 = web()
    var _a1 = platform_of(installer.as_str())
    try:
        check_entry(_a0, _a1, entry)
    except e:
        caught = Optional[EntryError](e)
    if not caught:
        raise Error(String("the entry of ") + entry.installer + " was taken")
    return caught.take()


def _entry_taken(entry: Target) raises:
    check_entry(web(), platform_of(_installer_of(entry).as_str()), entry)


def _check_for_error(installer: Installer, manifest: Manifest) raises -> ManifestError:
    var caught = Optional[ManifestError]()
    var _a0 = web()
    var _a1 = platform_of(installer.as_str())
    try:
        check_manifest_for(_a0, _a1, installer, manifest)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error(String("the manifest was taken by ") + installer.as_str())
    return caught.take()


def _check_for_taken(installer: Installer, manifest: Manifest) raises:
    check_manifest_for(web(), platform_of(installer.as_str()), installer, manifest)


def _targets_error(
    service: ServiceName, targets: Dict[String, TargetList]
) raises -> TargetError:
    var caught = Optional[TargetError]()
    try:
        check_targets(service, targets)
    except e:
        caught = Optional[TargetError](e)
    if not caught:
        raise Error("the targets were taken")
    return caught.take()


def _set_command(mut entry: Target, command: List[String]):
    entry.manifest.value().hook.value().command = command.copy()


def _set_builtin(mut entry: Target):
    """The built-in steps: no program and no boot step."""
    entry.manifest.value().hook.value().command = List[String]()
    entry.manifest.value().hook.value().boot = Optional[String]()


def _native() -> List[Installer]:
    var out = List[Installer]()
    out.append(Installer.APT)
    out.append(Installer.MACOS_PKG)
    return out^


# Proves the native installers are apt and macos-pkg, and that an entry is
# native when it is a repository entry of any installer, or an artifact entry
# of a native installer's exact spelling.
# Catches an installer of another format counted native (its entries would be
# picked for a move, or held to the native hook), a native one not counted, or
# a later repository backend needing a change to count.
def test_the_native_installers_are_apt_and_macos_pkg() raises:
    var native = List[Installer]()
    var all = Installer.all()
    for i in range(len(all)):
        if all[i].is_native():
            native.append(all[i])
    assert_equal(len(native), 2)
    assert_true(native[0] == Installer.APT)
    assert_true(native[1] == Installer.MACOS_PKG)
    for i in range(len(native)):
        assert_true(is_native_entry(entry_of(native[i].as_str())), native[i].as_str())
    # An artifact entry of a name no daemon lists (the withdrawn installers among
    # them), or of a native one spelled otherwise, is not native; a repository
    # entry of any installer is.
    var names = List[String]()
    names.append("deb")
    names.append("rpm")
    names.append("Apt")
    names.append("macos_pkg")
    names.append("dnf")
    names.append(ARCHIVE_INSTALLER)
    names.append("tarball")
    names.append("oci-image")
    for i in range(len(names)):
        assert_false(is_native_entry(named(names[i])), names[i])
        var repository = repository_entry()
        repository.installer = names[i]
        assert_true(is_native_entry(repository), names[i])
    var artifact_apt = named("deb")
    artifact_apt.installer = "apt"
    assert_true(is_native_entry(artifact_apt))


# Proves a native entry whose hook names an absolute program of the package is
# taken, at the coordinator and at the daemon, for apt, macos-pkg and a later
# dnf repository entry; that its leading arguments are the hook's own and not
# judged as paths; and that a space is a path character of a macos-pkg program.
# Catches a native hook program refused, or its arguments judged as paths.
def test_a_native_entry_may_name_an_absolute_hook_program() raises:
    var native = _native()
    for i in range(len(native)):
        var installer = native[i]
        var hooked = entry_of(installer.as_str())
        _set_command(hooked, _strings("/usr/bin/tierstore", "update-hook"))
        _entry_taken(hooked)
        var manifest = hooked.manifest.value().copy()
        _check_for_taken(installer, manifest)
        # The program's shape needs the installer, so the rules every manifest keeps take it.
        check_manifest(web(), platform_of(installer.as_str()), manifest)
    var later = repository_entry()
    later.installer = "dnf"
    _set_command(later, _strings("/usr/bin/tierstore", "update-hook"))
    check_entry(web(), LINUX(), later)
    # The arguments are the hook's own.
    var args = entry_of("apt")
    var command = List[String]()
    command.append("/usr/bin/web")
    command.append("../x")
    command.append("y z")
    _set_command(args, command)
    _entry_taken(args)
    # A space is a path character of a native program: a `.pkg` installs under
    # `/Library/Application Support/`.
    var spaced = entry_of("macos-pkg")
    _set_command(
        spaced,
        _strings("/Library/Application Support/hello/bin/hello", "update-hook"),
    )
    _entry_taken(spaced)
    _check_for_taken(Installer.MACOS_PKG, spaced.manifest.value().copy())


# Proves a native hook program that is relative, has a dot segment, an empty
# component, a character outside the path grammar or a systemd prefix is
# refused, at the coordinator (wrapped as the entry's manifest error) and at the
# daemon, naming the program and the rule it breaks; and that a native entry
# with no command (the built-in steps) is taken.
# Catches a program of another shape passing, or a refusal that does not name
# the program and why.
def test_a_native_hook_program_must_be_an_absolute_path_of_plain_names() raises:
    var programs = List[String]()
    var shown = List[String]()
    var whys = List[String]()
    programs.append("bin/web")
    shown.append('"bin/web"')
    whys.append("is not absolute")
    programs.append("../bin/web")
    shown.append('"../bin/web"')
    whys.append("is not absolute")
    programs.append("/usr/../bin/web")
    shown.append('"/usr/../bin/web"')
    whys.append("has a `.` or `..` component")
    programs.append("/usr//bin/web")
    shown.append('"/usr//bin/web"')
    whys.append("has an empty component (a doubled or a trailing slash)")
    programs.append("/usr/bin/web\thook")
    shown.append('"/usr/bin/web\\thook"')
    whys.append("holds '\\t', which is outside the characters a path may use")
    programs.append("/usr/bin/web;x")
    shown.append('"/usr/bin/web;x"')
    whys.append("holds ';', which is outside the characters a path may use")
    programs.append("-/usr/bin/web")
    shown.append('"-/usr/bin/web"')
    whys.append("starts with '-', a systemd prefix")
    var native = _native()
    for p in range(len(programs)):
        var said = (
            "hook.command names the program "
            + shown[p]
            + ", which "
            + whys[p]
            + "; on a native entry it is the absolute path of a file the package installs"
        )
        for i in range(len(native)):
            var installer = native[i]
            var label = installer.as_str() + " " + programs[p]
            var commanded = entry_of(installer.as_str())
            _set_command(commanded, _strings(programs[p], "update-hook"))
            var e = _entry_error(commanded)
            assert_equal(e.kind, EntryError.MANIFEST, label)
            assert_equal(String(e), said, label)
            assert_equal(e.manifest.value().kind, ManifestError.NATIVE_HOOK_PROGRAM, label)
            assert_equal(String(e.manifest.value()), said, label)
            var why = _check_for_error(installer, commanded.manifest.value().copy())
            assert_equal(why.kind, ManifestError.NATIVE_HOOK_PROGRAM, label)
            assert_equal(String(why), said, label)
    for i in range(len(native)):
        var builtin = entry_of(native[i].as_str())
        _set_builtin(builtin)
        _entry_taken(builtin)
        _check_for_taken(native[i], builtin.manifest.value().copy())


def _without_command(entry: Target) -> Target:
    var out = entry.copy()
    out.manifest.value().hook.value().command = List[String]()
    out.manifest.value().hook.value().boot = Optional[String]("restore")
    return out^


# Proves `hook.boot` with no program is refused for every installer (native
# too), at the coordinator and at the daemon, with the full text, while the
# coordinator's `check_manifest` takes it and the same boot step is taken when
# the program is there.
# Catches `hook.boot` with no program passing, or the same boot step refused
# when the program is there.
def test_hook_boot_without_a_command_is_refused_for_every_installer() raises:
    var said = 'hook.boot "restore" needs a hook.command; the built-in steps have no boot step'
    var others = List[Target]()
    others.append(unlisted("tarball"))
    others.append(named("deb"))
    others.append(entry_of("apt"))
    others.append(entry_of("macos-pkg"))
    for i in range(len(others)):
        var name = others[i].installer.copy()
        var e = _entry_error(_without_command(others[i]))
        assert_equal(e.kind, EntryError.MANIFEST, name)
        assert_equal(String(e), said, name)
        assert_equal(e.manifest.value().kind, ManifestError.BOOT_WITHOUT_COMMAND, name)
        # With a program the boot step is the hook's.
        _entry_taken(others[i])
    var native = _native()
    for i in range(len(native)):
        var installer = native[i]
        var m = manifest_of(installer.as_str())
        var h = hook_of()
        h.command = List[String]()
        h.boot = Optional[String]("restore")
        m.hook = Optional[Hook](h^)
        var why = _check_for_error(installer, m)
        assert_equal(why.kind, ManifestError.BOOT_WITHOUT_COMMAND, installer.as_str())
        assert_equal(String(why), said, installer.as_str())
        check_manifest(web(), platform_of(installer.as_str()), m)


# Proves a macos-pkg entry carries no attestation: one with an attestation is
# refused with the full text, only the artifact's own locators count toward the
# 2 KiB of the entry (2049 refused, 2048 taken), and every other artifact entry
# still needs an attestation.
# Catches a macos-pkg entry passing with an attestation, which no daemon checks
# and which must not look checked; one refused without; or its locators
# measured with an attestation it has not.
def test_a_macos_pkg_entry_carries_no_attestation() raises:
    var pkg = entry_of("macos-pkg")
    assert_false(Bool(pkg.attestation))
    _entry_taken(pkg)
    var attested = pkg.copy()
    var blob_locations = List[Location]()
    blob_locations.append(location("github", "example-org/web/web.pkg.sigstore.json"))
    attested.attestation = Optional[Blob](Blob(digest("b"), UInt64(7311), blob_locations^))
    var e = _entry_error(attested)
    assert_equal(e.kind, EntryError.MACOS_PKG_ATTESTATION)
    assert_equal(
        String(e),
        "the macos-pkg entry has an attestation; a package's signature and the pin are its trust, and no daemon checks one",
    )
    # The artifact's own locators alone count toward the 2 KiB of the entry.
    var over = pkg.copy()
    over.locations = List[Location]()
    over.locations.append(location("lan", _repeat("a", 1000)))
    over.locations.append(location("lan", _repeat("b", 1000)))
    over.locations.append(location("lan", _repeat("c", 49)))
    var too_many = _entry_error(over)
    assert_equal(too_many.kind, EntryError.LOCATOR_BYTES)
    assert_equal(String(too_many), "the entry's locators are 2049 bytes in all, more than 2048")
    var at = pkg.copy()
    at.locations = List[Location]()
    at.locations.append(location("lan", _repeat("a", 1000)))
    at.locations.append(location("lan", _repeat("b", 1000)))
    at.locations.append(location("lan", _repeat("c", 48)))
    _entry_taken(at)
    var others = List[Target]()
    others.append(unlisted("tarball"))
    others.append(named("deb"))
    for i in range(len(others)):
        var name = others[i].installer.copy()
        var bare = others[i].copy()
        bare.attestation = Optional[Blob]()
        var missing = _entry_error(bare)
        assert_equal(missing.kind, EntryError.NO_ATTESTATION, name)
        assert_equal(String(missing), "the entry has no attestation", name)


def _own(installer: Installer) raises -> Target:
    """hostkeeper's own entry for `installer`: its unit or label, no health URL, package `hostkeeper`."""
    var own = entry_of(installer.as_str())
    own.manifest.value().health_url = Optional[String]()
    own.manifest.value().params.clear()
    var run = List[String]()
    if platform_of(installer.as_str()) == Platform.MACOS_ARM64:
        run.append("hostkeeper")
    else:
        run.append("hostkeeper.service")
    own.manifest.value().run = run^
    own.manifest.value().package = Optional[String]("hostkeeper")
    return own^


def _own_unlisted(name: String) -> Target:
    """hostkeeper's own artifact entry of the installer `name`, none of this package's."""
    var own = unlisted(name)
    own.manifest.value().health_url = Optional[String]()
    own.manifest.value().params.clear()
    own.manifest.value().place.clear()
    own.manifest.value().run = List[String]()
    own.manifest.value().run.append("hostkeeper.service")
    return own^


def _archive() -> Target:
    return _own_unlisted(ARCHIVE_INSTALLER)


def _one_list(platform: String, var entries: List[Target]) raises -> Dict[String, TargetList]:
    """The targets of hostkeeper's release with one list, of `entries`, for `platform`."""
    var keys = List[String]()
    keys.append(platform)
    var lists = List[TargetList]()
    lists.append(TargetList(entries^))
    return targets(keys, lists)


def _list1(a: Target) -> List[Target]:
    var out = List[Target]()
    out.append(a.copy())
    return out^


def _list2(a: Target, b: Target) -> List[Target]:
    var out = _list1(a)
    out.append(b.copy())
    return out^


def _list3(a: Target, b: Target, c: Target) -> List[Target]:
    var out = _list2(a, b)
    out.append(c.copy())
    return out^


def _installers_of(entries: List[Target]) -> String:
    var out = String()
    for i in range(len(entries)):
        out += entries[i].installer + ","
    return out^


# Proves hostkeeper's release is accepted as one native entry per platform, and
# refused with the self-list text in every other shape: an archive entry after
# the native one, an archive entry alone or first, two native entries of one
# list, any other installer; that two entries of one installer are refused as in
# any list; and that another service may list them in any order.
# Catches hostkeeper's release refused as one native entry, or passing in a shape
# no daemon could update itself from, or another service held to the rule.
def test_hostkeepers_list_is_one_native_entry_and_no_archive_entry() raises:
    var hostkeeper = ServiceName.parse("hostkeeper")
    var platforms = List[String]()
    var natives = List[Installer]()
    platforms.append("linux-x86_64")
    natives.append(Installer.APT)
    platforms.append("linux-arm64")
    natives.append(Installer.APT)
    platforms.append("macos-arm64")
    natives.append(Installer.MACOS_PKG)
    for i in range(len(platforms)):
        check_targets(hostkeeper, _one_list(platforms[i], _list1(_own(natives[i]))))
    var tarball = _own_unlisted("tarball")
    var macos_on_linux = _own(Installer.MACOS_PKG)
    macos_on_linux.manifest = _own(Installer.APT).manifest.copy()
    var apt = _own(Installer.APT)
    var bad = List[List[Target]]()
    bad.append(_list2(apt, _archive()))
    bad.append(_list1(_archive()))
    bad.append(_list2(_archive(), apt))
    bad.append(_list2(apt, macos_on_linux))
    bad.append(_list3(apt, _archive(), tarball))
    bad.append(_list2(apt, tarball))
    bad.append(_list1(tarball))
    bad.append(_list2(tarball, _archive()))
    for i in range(len(bad)):
        var label = _installers_of(bad[i])
        var e = _targets_error(hostkeeper, _one_list("linux-arm64", bad[i].copy()))
        assert_equal(e.kind, TargetError.SELF_LIST, label)
        assert_equal(
            String(e),
            "the list of linux-arm64 for the service hostkeeper is not one native entry",
            label,
        )
    # Two entries of one installer are refused as in any list.
    var twice = _targets_error(hostkeeper, _one_list("linux-arm64", _list2(_archive(), _archive())))
    assert_equal(twice.kind, TargetError.DUPLICATE_INSTALLER)
    assert_equal(
        String(twice),
        'the list of linux-arm64 has two entries of the installer "hostkeeper-archive"',
    )
    var twice_apt = _targets_error(hostkeeper, _one_list("linux-arm64", _list2(apt, apt)))
    assert_equal(twice_apt.kind, TargetError.DUPLICATE_INSTALLER)
    assert_equal(
        String(twice_apt),
        'the list of linux-arm64 has two entries of the installer "apt"',
    )
    assert_equal(
        String(TargetError.self_list(Platform.MACOS_ARM64)),
        "the list of macos-arm64 for the service hostkeeper is not one native entry",
    )
    # Any other service may list them in any order.
    var web_list = _list3(unlisted(ARCHIVE_INSTALLER), entry_of("apt"), unlisted("tarball"))
    check_targets(web(), _one_list("linux-arm64", web_list^))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
