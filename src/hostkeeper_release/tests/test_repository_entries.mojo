# =============================================================================
# test_repository_entries.mojo -- the coordinator's checks of a repository
# entry: one case per row of the rules, under and over each limit, on an entry
# that passes every other rule (`repository_entry`), every refusal
# `target_invalid`. An entry's kind is told by `repository` alone, never by
# its installer's name.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/repository.rs. A refusal
# is asserted by its `kind` constant and by its full Display text, equal to the
# byte. The fixtures are hostkeeper_testkit's.
#
# The test of an entry written by the release before (it has no field 7 or 8)
# does not rebuild the old message type from a descriptor: it encodes a Target
# whose `repository` and `package_version` are unset with komira's proto_codec,
# which writes neither field when it is unset, and decodes the bytes. Those
# bytes are the bytes an older writer produced.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Blob, Location, Manifest, Place, Target, TargetList
from hostkeeper_release.grammar import (
    is_package_name,
    is_package_version,
    is_repository_name,
)
from hostkeeper_release.installer import ARCHIVE_INSTALLER
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_release.target import (
    EntryError,
    TargetError,
    check_entry,
    check_targets,
    is_native_entry,
    is_repository_entry,
)
from hostkeeper_testkit.release_manifests import (
    LINUX,
    attested_artifact,
    bare_manifest,
    digest,
    entry,
    location,
    manifest,
    place,
    repository_entry,
    targets,
    text,
    unlisted,
    web,
)


# --- helpers ----------------------------------------------------------------


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal_on(
    service: ServiceName, platform: Platform, candidate: Target
) raises -> EntryError:
    """The error `candidate` is refused with; raises when it is accepted."""
    var caught = Optional[EntryError]()
    try:
        check_entry(service, platform, candidate)
    except e:
        caught = Optional[EntryError](e)
    if not caught:
        raise Error("the entry was accepted")
    return caught.take()


def _refusal(candidate: Target) raises -> EntryError:
    return _refusal_on(web(), LINUX(), candidate)


def _assert_refused(
    candidate: Target, kind: Int, message: String, label: String = ""
) raises:
    var why = _refusal(candidate)
    assert_equal(why.kind, kind, msg=label)
    assert_equal(String(why), message, msg=label)


def _assert_accepted(candidate: Target, label: String = "") raises:
    try:
        check_entry(web(), LINUX(), candidate)
    except e:
        raise Error(String("refused ") + label + ": " + String(e))


def _assert_accepted_on(
    service: ServiceName, platform: Platform, candidate: Target, label: String = ""
) raises:
    try:
        check_entry(service, platform, candidate)
    except e:
        raise Error(String("refused ") + label + ": " + String(e))


def _targets_refusal(
    service: ServiceName, set: Dict[String, TargetList]
) raises -> TargetError:
    var caught = Optional[TargetError]()
    try:
        check_targets(service, set)
    except e:
        caught = Optional[TargetError](e)
    if not caught:
        raise Error("the targets were accepted")
    return caught.take()


def _assert_targets_accepted(
    service: ServiceName, set: Dict[String, TargetList]
) raises:
    try:
        check_targets(service, set)
    except e:
        raise Error(String("refused: ") + String(e))


def _one(key: String, var list: TargetList) raises -> Dict[String, TargetList]:
    var keys = List[String]()
    keys.append(key)
    var lists = List[TargetList]()
    lists.append(list^)
    return targets(keys, lists)


def _list_of(var first: Target, var second: Target) -> TargetList:
    var entries = List[Target]()
    entries.append(first^)
    entries.append(second^)
    return TargetList(entries^)


def _only(var first: Target) -> TargetList:
    var entries = List[Target]()
    entries.append(first^)
    return TargetList(entries^)


def _from_repository(name: String) raises -> Target:
    """The repository entry with `repository` set to `name`."""
    var e = repository_entry()
    e.repository = Optional[String](name)
    return e^


def _at_version(version: String) raises -> Target:
    """The repository entry at the package version `version`."""
    var e = repository_entry()
    e.package_version = Optional[String](version)
    return e^


def _of_package(package: Optional[String]) raises -> Target:
    """The repository entry whose manifest names the package `package`."""
    var e = repository_entry()
    var m = e.manifest.take()
    m.package = package.copy()
    e.manifest = Optional[Manifest](m^)
    return e^


def _manifest_of(e: Target) -> Manifest:
    return e.manifest.value().copy()


def _put_manifest(mut e: Target, var m: Manifest):
    e.manifest = Optional[Manifest](m^)


def _locations(store: String, locator: String) -> List[Location]:
    var out = List[Location]()
    out.append(location(store, locator))
    return out^


def _blank(installer: String) -> Target:
    """An entry of `installer` with every other field unset."""
    return Target(
        installer,
        List[Location](),
        String(""),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](),
        Optional[String](),
        Optional[String](),
    )


def _repository_text(name: String) -> String:
    return (
        String('the repository "')
        + name
        + '" is not 1 to 32 bytes of a-z, 0-9 and `-`'
    )


def _package_version_text(version: String) -> String:
    return (
        String('the package_version "')
        + version
        + '" is not 1 to 128 bytes of A-Z, a-z, 0-9 and `.+~:_-` with a digit first'
    )


def _package_text(package: String) -> String:
    return (
        String('the package "')
        + package
        + '" is not 1 to 128 bytes of A-Z, a-z, 0-9 and `+._@-` with a letter or digit first'
    )


def _package_digest_text(pin: String) -> String:
    return (
        String('the package digest "')
        + pin
        + '" is not 64 lower-case hex characters'
    )


def _artifact_field_text(field: String) -> String:
    return (
        String("the repository entry sets ")
        + field
        + ", a field of an artifact; it names no artifact"
    )


# --- the tests --------------------------------------------------------------


# Proves a repository entry is told from an artifact entry by `repository`
# alone. Catches the entry CI sends refused, or told apart by anything but its
# `repository`: an unknown installer's repository entry is one too, an `apt`
# entry without a repository is an artifact entry and is checked as one, and
# an empty repository is set.
def test_a_repository_entry_is_one_whose_repository_is_set_whatever_its_installer() raises:
    var sent = repository_entry()
    assert_true(is_repository_entry(sent))
    _assert_accepted(sent)
    var later = repository_entry()
    later.installer = "dnf"
    _assert_accepted(later, "a later backend needs no change")
    var artifact = repository_entry()
    artifact.repository = Optional[String]()
    artifact.package_version = Optional[String]()
    assert_false(is_repository_entry(artifact))
    _assert_refused(
        artifact,
        EntryError.ZERO_BYTES,
        "the artifact's bytes is 0",
        "checked as an artifact entry",
    )
    assert_true(is_repository_entry(_from_repository("")))
    assert_false(is_repository_entry(unlisted("tarball")))


# Proves a repository is 1 to 32 bytes of lower-case letters, digits and
# hyphens. Catches a name outside `[a-z0-9-]` or over 32 bytes taken, one of 1
# or 32 bytes refused, or an empty one (set, but empty) read as no repository.
def test_a_repository_is_1_to_32_bytes_of_lower_case_letters_digits_and_hyphens() raises:
    var good = _names(
        "komira-testing", "komira-stable", "a", "-", "0", _repeat("a", 32)
    )
    for i in range(len(good)):
        assert_true(is_repository_name(good[i]), msg=good[i])
        _assert_accepted(_from_repository(good[i]), good[i])
    var bad = _names(
        "",
        _repeat("a", 33),
        "Komira",
        "komira_testing",
        "komira testing",
        "komira.stable",
        "k/s",
    )
    for i in range(len(bad)):
        assert_false(is_repository_name(bad[i]), msg=bad[i])
        _assert_refused(
            _from_repository(bad[i]),
            EntryError.REPOSITORY,
            _repository_text(bad[i]),
            bad[i],
        )
    assert_equal(
        _repository_text("Komira"),
        'the repository "Komira" is not 1 to 32 bytes of a-z, 0-9 and `-`',
    )


# Proves a repository entry needs a package version of 1 to 128 bytes in the
# union of dpkg's and rpm's grammars, starting with a digit. Catches no
# package version taken, a version outside the grammar (over 128 bytes, a
# letter first, a space) taken, or one inside it (an epoch, a revision, a
# tilde, an underscore, 1 byte, 128 bytes) refused.
def test_a_package_version_is_required_and_is_1_to_128_bytes_starting_with_a_digit() raises:
    var none = repository_entry()
    none.package_version = Optional[String]()
    _assert_refused(
        none,
        EntryError.NO_PACKAGE_VERSION,
        "the repository entry has no package_version",
    )
    var longest = String("1") + _repeat("a", 127)
    var good = _names(
        "1.6.0-1",
        "1:1.6.0-1",
        "2.0~rc1-0ubuntu1",
        "1.6.0+dfsg-2",
        "1.6.0_1",
        "0",
        longest,
    )
    for i in range(len(good)):
        assert_true(is_package_version(good[i]), msg=good[i])
        _assert_accepted(_at_version(good[i]), good[i])
    var bad = _names(
        "",
        longest + "0",
        "v1.6.0",
        "-1",
        ":1",
        "1.6.0 1",
        "1.6.0/1",
        "1.6.0@1",
        "1.6.0é",
    )
    for i in range(len(bad)):
        assert_false(is_package_version(bad[i]), msg=bad[i])
        _assert_refused(
            _at_version(bad[i]),
            EntryError.PACKAGE_VERSION,
            _package_version_text(bad[i]),
            bad[i],
        )
    assert_equal(
        _package_version_text("v1"),
        'the package_version "v1" is not 1 to 128 bytes of A-Z, a-z, 0-9 and `.+~:_-` with a digit first',
    )


# Proves an artifact entry carrying a `package_version` is refused whatever
# its installer, and even when the version is empty. Catches a half repository
# entry, which a daemon would read as a repository entry, passing.
def test_a_package_version_on_an_entry_without_repository_is_refused() raises:
    var installers = _names("tarball", "apt", "macos-pkg")
    var versions = _names("1.6.0-1", "")
    for i in range(len(installers)):
        for j in range(len(versions)):
            var half = unlisted("tarball")
            half.installer = installers[i]
            half.package_version = Optional[String](versions[j])
            assert_false(is_repository_entry(half))
            _assert_refused(
                half,
                EntryError.VERSION_WITHOUT_REPOSITORY,
                "the entry has a package_version and no repository",
                installers[i] + String(' "') + versions[j] + '"',
            )


# Proves a repository entry names no artifact: no location, no size and no
# attestation, an empty bundle included. Catches a repository entry that
# carries an artifact field taken: a location, a size of even one byte, or an
# attestation, which no one would check and which must not look checked.
def test_a_repository_entry_has_no_location_no_size_and_no_attestation() raises:
    var one_location = repository_entry()
    one_location.locations = _locations("lan", "releases/web/1.6.0/web.deb")
    var one_byte = repository_entry()
    one_byte.bytes = 1
    var attested = repository_entry()
    attested.attestation = Optional[Blob](
        Blob(digest("b"), UInt64(7311), _locations("github", "o/r/web.sigstore.json"))
    )
    var empty_bundle = repository_entry()
    empty_bundle.attestation = Optional[Blob](
        Blob(String(""), UInt64(0), List[Location]())
    )
    var entries = List[Target]()
    entries.append(one_location^)
    entries.append(one_byte^)
    entries.append(attested^)
    entries.append(empty_bundle^)
    var fields = _names("locations", "bytes", "attestation", "attestation")
    for i in range(len(entries)):
        _assert_refused(
            entries[i],
            EntryError.ARTIFACT_FIELD,
            _artifact_field_text(fields[i]),
            fields[i],
        )
    assert_equal(
        _artifact_field_text("attestation"),
        "the repository entry sets attestation, a field of an artifact; it names no artifact",
    )


# Proves a repository entry needs a pin of 64 lower-case hex characters.
# Catches a repository entry without its pin, or with one that is not 64
# lower-case hex characters (63 digits, 65, an upper-case letter, a letter
# past `f`), taken.
def test_a_repository_entry_needs_a_pin_of_64_lower_case_hex_characters() raises:
    var ok = repository_entry()
    ok.digest = _repeat("0123456789abcdef", 4)
    _assert_accepted(ok)
    var bad = _names(
        "",
        _repeat("a", 63),
        _repeat("a", 65),
        String("A") + _repeat("a", 63),
        String("g") + _repeat("a", 63),
    )
    for i in range(len(bad)):
        var pinned = repository_entry()
        pinned.digest = bad[i]
        _assert_refused(
            pinned,
            EntryError.DIGEST,
            _package_digest_text(bad[i]),
            bad[i],
        )
    assert_equal(
        _package_digest_text(""),
        'the package digest "" is not 64 lower-case hex characters',
    )


# Proves a repository entry's manifest names the package, by the union of
# dpkg's and rpm's names. Catches a manifest that does not name the package, or
# names one outside the grammar (over 128 bytes, `-` or `.` first, a space or
# a `/`), taken; or one of the names inside it (a `+`, an `@`, a capital, 1
# byte, 128 bytes) refused; or an entry with no manifest at all taken.
def test_a_repository_entrys_manifest_names_the_package_by_its_grammar() raises:
    _assert_refused(
        _of_package(Optional[String]()),
        EntryError.NO_PACKAGE,
        "the manifest of a repository entry needs package",
    )
    var longest = String("t") + _repeat("x", 127)
    var good = _names(
        "tierstore",
        "libstdc++6",
        "python3.11",
        "perl-Data-Dumper",
        "node@20",
        "0ad",
        "T",
        longest,
    )
    for i in range(len(good)):
        assert_true(is_package_name(good[i]), msg=good[i])
        _assert_accepted(_of_package(Optional[String](good[i])), good[i])
    var bad = _names(
        "",
        longest + "x",
        "-tierstore",
        ".tierstore",
        "tier store",
        "tier/store",
        "tierstore:amd64",
    )
    for i in range(len(bad)):
        assert_false(is_package_name(bad[i]), msg=bad[i])
        _assert_refused(
            _of_package(Optional[String](bad[i])),
            EntryError.PACKAGE,
            _package_text(bad[i]),
            bad[i],
        )
    assert_equal(
        _package_text("-x"),
        'the package "-x" is not 1 to 128 bytes of A-Z, a-z, 0-9 and `+._@-` with a letter or digit first',
    )
    var bare = repository_entry()
    bare.manifest = Optional[Manifest]()
    _assert_refused(bare, EntryError.NO_MANIFEST, "the entry has no manifest")


# Proves a repository entry's manifest keeps the rules every manifest keeps,
# and is not held to a rule of its installer. Catches a manifest let off the
# shared rules (a run unit of another service), or held to the rules of `apt`
# (no `place`, a hook), which are the daemon's alone.
def test_a_repository_entrys_manifest_keeps_the_rules_of_every_manifest() raises:
    var other_units = repository_entry()
    var m = _manifest_of(other_units)
    var run = List[String]()
    run.append("api.service")
    m.run = run^
    _put_manifest(other_units, m^)
    var why = _refusal(other_units)
    assert_equal(why.kind, EntryError.MANIFEST)
    assert_equal(why.manifest.value().kind, ManifestError.RUN_UNIT)
    assert_equal(
        String(why),
        'the run entry "api.service" does not begin with the service name, alone or followed by `-`',
    )
    # `apt` refuses `place` and needs a hook (A7), on the daemon only.
    var daemons_rules = repository_entry()
    var plain = _manifest_of(daemons_rules)
    plain.hook = None
    var placed = List[Place]()
    placed.append(place("file", "files/a", "/etc/web/a"))
    plain.place = placed^
    _put_manifest(daemons_rules, plain^)
    _assert_accepted(daemons_rules)


# Proves an entry's size and installer name are judged first, before any rule
# of the repository. Catches a repository entry over the size of every entry
# taken, or an installer name outside the grammar judged after the
# repository's rules: those two are every entry's, and first.
def test_every_entrys_size_and_installer_name_are_checked_first() raises:
    var bad_name = repository_entry()
    bad_name.installer = "APT"
    bad_name.repository = Optional[String]("Bad")
    _assert_refused(
        bad_name,
        EntryError.INSTALLER,
        'the installer "APT" is not 1 to 32 bytes of a-z, 0-9 and `-`',
    )
    var large = repository_entry()
    var m = _manifest_of(large)
    m.params["pad"] = text(_repeat("x", 25 * 1024))
    _put_manifest(large, m^)
    large.repository = Optional[String]("Bad")
    var size = len(encode_proto(large))
    assert_true(size > 24576)
    _assert_refused(
        large,
        EntryError.TOO_LARGE,
        String("the entry is ") + String(size) + " bytes encoded, more than 24576",
    )


# Proves an entry that breaks several repository rules is refused for the same
# one every time: the repository, the version, the artifact fields, the pin,
# the manifest's package, in that order. Each answer is fixed and the entry is
# judged again, so the whole order is read off. Catches the rules judged in
# another order.
def test_of_several_broken_rules_the_first_in_the_sections_order_is_the_answer() raises:
    var current = repository_entry()
    current.repository = Optional[String]("Bad")
    current.package_version = Optional[String]()
    current.bytes = 1
    current.digest = String("")
    var m = _manifest_of(current)
    m.package = Optional[String]()
    _put_manifest(current, m^)
    var kinds = List[Int]()
    var answers = List[String]()
    while True:
        var refusal = Optional[EntryError]()
        var _a0 = web()
        var _a1 = LINUX()
        try:
            check_entry(_a0, _a1, current)
        except e:
            refusal = Optional[EntryError](e)
        if not refusal:
            break
        var why = refusal.take()
        kinds.append(why.kind)
        answers.append(String(why))
        if why.kind == EntryError.REPOSITORY:
            current.repository = Optional[String]("komira-stable")
        elif why.kind == EntryError.NO_PACKAGE_VERSION:
            current.package_version = Optional[String]("1.0-1")
        elif why.kind == EntryError.ARTIFACT_FIELD:
            current.bytes = 0
        elif why.kind == EntryError.DIGEST:
            current.digest = digest("e")
        elif why.kind == EntryError.NO_PACKAGE:
            var fixed = _manifest_of(current)
            fixed.package = Optional[String]("web")
            _put_manifest(current, fixed^)
        else:
            raise Error(String("unexpected ") + String(why))
    var want_kinds = List[Int]()
    want_kinds.append(EntryError.REPOSITORY)
    want_kinds.append(EntryError.NO_PACKAGE_VERSION)
    want_kinds.append(EntryError.ARTIFACT_FIELD)
    want_kinds.append(EntryError.DIGEST)
    want_kinds.append(EntryError.NO_PACKAGE)
    assert_equal(kinds, want_kinds)
    var want = List[String]()
    want.append(_repository_text("Bad"))
    want.append("the repository entry has no package_version")
    want.append(_artifact_field_text("bytes"))
    want.append(_package_digest_text(""))
    want.append("the manifest of a repository entry needs package")
    assert_equal(answers, want)


# Proves the service `hostkeeper` is set with its repository entry alone, and
# a repository entry that names `hostkeeper-archive` is an entry like any
# other. Catches `hostkeeper` set with a repository entry refused, or with an
# archive entry after it or alone passing, since its release is one native
# entry per platform; or a repository entry that names `hostkeeper-archive`
# refused, which is an unknown installer's name as any other is.
def test_the_service_hostkeeper_takes_a_repository_entry_alone() raises:
    var named_archive = repository_entry()
    named_archive.installer = ARCHIVE_INSTALLER
    _assert_accepted(named_archive)
    assert_true(is_native_entry(named_archive))

    var hostkeeper = ServiceName.parse("hostkeeper")
    # An archive entry as an earlier release's CI sent it: the manifest holds
    # `min_hostkeeper`.
    var own = repository_entry()
    var m = _manifest_of(own)
    var run = List[String]()
    run.append("hostkeeper.service")
    m.run = run^
    m.health_url = Optional[String]()
    m.package = Optional[String]("hostkeeper")
    _put_manifest(own, m^)
    _assert_accepted_on(hostkeeper, LINUX(), own)
    # Its repository entry is its native one, alone (the native tests hold
    # every shape).
    var alone = _one("linux-arm64", _only(own.copy()))
    _assert_targets_accepted(hostkeeper, alone)
    var self_list = (
        "the list of linux-arm64 for the service hostkeeper is not one native entry"
    )
    var after = _one(
        "linux-arm64",
        _list_of(attested_artifact(ARCHIVE_INSTALLER, bare_manifest()), own.copy()),
    )
    var after_why = _targets_refusal(hostkeeper, after)
    assert_equal(after_why.kind, TargetError.SELF_LIST)
    assert_equal(String(after_why), self_list)
    var archive_list = _one(
        "linux-arm64",
        _only(attested_artifact(ARCHIVE_INSTALLER, bare_manifest())),
    )
    var alone_why = _targets_refusal(hostkeeper, archive_list)
    assert_equal(alone_why.kind, TargetError.SELF_LIST)
    assert_equal(String(alone_why), self_list)


# Proves a list of an `apt` repository entry and an artifact entry of a name no
# daemon lists passes, and that no installer is named twice even when one of
# the two is a repository entry. Catches that list refused, or two `apt`
# entries passing because one is a repository entry and one is not.
def test_a_list_of_a_repository_entry_and_an_unlisted_artifact_passes_and_no_installer_twice() raises:
    var sent = _one(
        "linux-x86_64", _list_of(repository_entry(), unlisted("tarball"))
    )
    _assert_targets_accepted(web(), sent)
    var artifact_apt = unlisted("tarball")
    artifact_apt.installer = "apt"
    artifact_apt.manifest = Optional[Manifest](manifest("apt"))
    var twice = _one("linux-x86_64", _list_of(repository_entry(), artifact_apt^))
    var why = _targets_refusal(web(), twice)
    assert_equal(why.kind, TargetError.DUPLICATE_INSTALLER)
    assert_equal(
        String(why),
        'the list of linux-x86_64 has two entries of the installer "apt"',
    )


# Proves an entry written by the release before (without fields 7 and 8) is
# judged as an artifact entry and passes as it did. The old writer is stood in
# for by komira's proto_codec encoding a Target whose `repository` and
# `package_version` are unset: it writes neither field, so the bytes are the
# old ones. Catches such an entry judged as a repository entry, or refused.
def test_an_entry_written_by_the_release_before_is_an_artifact_entry_and_passes_as_before() raises:
    var written = List[Target]()
    written.append(unlisted("tarball"))
    written.append(entry("macos-pkg"))
    written.append(attested_artifact(ARCHIVE_INSTALLER, bare_manifest()))
    var platforms = List[Platform]()
    platforms.append(LINUX())
    platforms.append(Platform.MACOS_ARM64)
    platforms.append(LINUX())
    for i in range(len(written)):
        var installer = written[i].installer.copy()
        var read = decode_proto[Target](encode_proto(written[i]))
        assert_false(is_repository_entry(read), msg=installer)
        assert_false(Bool(read.package_version), msg=installer)
        _assert_accepted_on(web(), platforms[i], read, installer)


def _macos_repository_entry() raises -> Target:
    """The `macos-pkg` repository entry a release names by version: the
    repository, the package version, the pin, the file's size and a Mac
    manifest; no location and no attestation."""
    var e = _blank("macos-pkg")
    e.digest = digest("d")
    e.bytes = 18963901
    e.manifest = Optional[Manifest](manifest("macos-pkg"))
    e.repository = Optional[String]("komira-testing")
    e.package_version = Optional[String]("0.1.306")
    return e^


# Proves the named-version form of a Mac's entry names the size of the file
# and no artifact. Catches that form refused, or accepted without the size
# (which the coordinator cannot read from the repository), or accepted with a
# location or an attestation, which it names none of.
def test_a_macos_pkg_repository_entry_names_its_size_and_no_artifact() raises:
    var mac = web()
    _assert_accepted_on(mac, Platform.MACOS_ARM64, _macos_repository_entry())
    var unsized = _macos_repository_entry()
    unsized.bytes = 0
    var no_bytes = _refusal_on(mac, Platform.MACOS_ARM64, unsized)
    assert_equal(no_bytes.kind, EntryError.NO_BYTES)
    assert_equal(
        String(no_bytes),
        "the macos-pkg repository entry needs bytes, the size of the .pkg",
    )
    var located = _macos_repository_entry()
    located.locations = _locations("komira-testing", "pkg/hostkeeper/0.1.306/x.pkg")
    var located_why = _refusal_on(mac, Platform.MACOS_ARM64, located)
    assert_equal(located_why.kind, EntryError.ARTIFACT_FIELD)
    assert_equal(String(located_why), _artifact_field_text("locations"))
    var attested = _macos_repository_entry()
    attested.attestation = Optional[Blob](
        Blob(digest("b"), UInt64(10), _locations("github", "o/r/x.sigstore.json"))
    )
    var attested_why = _refusal_on(mac, Platform.MACOS_ARM64, attested)
    assert_equal(attested_why.kind, EntryError.ARTIFACT_FIELD)
    assert_equal(String(attested_why), _artifact_field_text("attestation"))


# Proves only `macos-pkg` takes `bytes` on a repository entry. Catches `bytes`
# on an apt repository entry, or on one of an installer no daemon lists,
# accepted because the Mac's form was relaxed.
def test_bytes_on_a_repository_entry_of_another_installer_is_still_refused() raises:
    var installers = _names("apt", "dnf", "tarball")
    for i in range(len(installers)):
        var sized = repository_entry()
        sized.installer = installers[i]
        sized.bytes = 5
        _assert_refused(
            sized,
            EntryError.ARTIFACT_FIELD,
            _artifact_field_text("bytes"),
            installers[i],
        )


# Proves the explicit-location form of a Mac's entry (an artifact entry with a
# store and a locator, as releases before the named-version form wrote) is
# checked as before. Catches that form refused or its size rule changed.
def test_a_macos_pkg_artifact_entry_with_explicit_locations_is_checked_as_before() raises:
    var mac = web()
    var artifact = _blank("macos-pkg")
    artifact.digest = digest("d")
    artifact.bytes = 18963901
    artifact.locations = _locations("komira-testing", "pkg/hostkeeper/0.1.306/x.pkg")
    artifact.manifest = Optional[Manifest](manifest("macos-pkg"))
    _assert_accepted_on(mac, Platform.MACOS_ARM64, artifact)
    var zero = artifact.copy()
    zero.bytes = 0
    var why = _refusal_on(mac, Platform.MACOS_ARM64, zero)
    assert_equal(why.kind, EntryError.ZERO_BYTES)
    assert_equal(String(why), "the artifact's bytes is 0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
