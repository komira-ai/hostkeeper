# =============================================================================
# test_targets.mojo -- the coordinator's checks of a set's targets: the
# platforms, the lists and each artifact entry, every one `target_invalid`.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/targets.rs. A refusal
# is asserted by its `kind` constant and by its full Display text, equal to
# the byte. The fixtures are hostkeeper_testkit's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Blob, Location, Manifest, Place, Target, TargetList
from hostkeeper_release.installer import ARCHIVE_INSTALLER
from hostkeeper_release.limits import (
    MAX_ATTESTATION_BYTES,
    MAX_ENTRY_BYTES,
    MAX_LOCATOR_BYTES_PER_ENTRY,
)
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_release.target import EntryError, TargetError, check_entry, check_targets
from hostkeeper_testkit.release_manifests import (
    LINUX,
    list_of,
    location,
    named,
    named_list,
    pad_manifest_to,
    targets,
    unlisted,
    web,
)


# --- helpers ----------------------------------------------------------------


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _native() -> List[String]:
    """Artifact entries of installers no daemon lists any more (`deb`, `rpm`)
    beside a `tarball`: a set naming withdrawn installers is still accepted,
    and no host is ever picked for them."""
    return _names("deb", "rpm", "tarball")


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _one(key: String, var list: TargetList) raises -> Dict[String, TargetList]:
    var keys = List[String]()
    keys.append(key)
    var lists = List[TargetList]()
    lists.append(list^)
    return targets(keys, lists)


def _two(
    k1: String, var l1: TargetList, k2: String, var l2: TargetList
) raises -> Dict[String, TargetList]:
    var keys = List[String]()
    keys.append(k1)
    keys.append(k2)
    var lists = List[TargetList]()
    lists.append(l1^)
    lists.append(l2^)
    return targets(keys, lists)


def _three(
    k1: String,
    var l1: TargetList,
    k2: String,
    var l2: TargetList,
    k3: String,
    var l3: TargetList,
) raises -> Dict[String, TargetList]:
    var keys = List[String]()
    keys.append(k1)
    keys.append(k2)
    keys.append(k3)
    var lists = List[TargetList]()
    lists.append(l1^)
    lists.append(l2^)
    lists.append(l3^)
    return targets(keys, lists)


def _targets_refusal_for(
    service: ServiceName, set: Dict[String, TargetList]
) raises -> TargetError:
    """The error `set` is refused with; raises when it is accepted."""
    var caught = Optional[TargetError]()
    try:
        check_targets(service, set)
    except e:
        caught = Optional[TargetError](e)
    if not caught:
        raise Error("the targets were accepted")
    return caught.take()


def _assert_targets_refused(
    set: Dict[String, TargetList], kind: Int, text: String, label: String = ""
) raises:
    var why = _targets_refusal_for(web(), set)
    assert_equal(why.kind, kind, msg=label)
    assert_equal(String(why), text, msg=label)


def _assert_targets_accepted(
    set: Dict[String, TargetList], label: String = ""
) raises:
    try:
        check_targets(web(), set)
    except e:
        raise Error(String("refused ") + label + ": " + String(e))


def _entry_refusal(platform: Platform, entry: Target) raises -> EntryError:
    var caught = Optional[EntryError]()
    var _a0 = web()
    try:
        check_entry(_a0, platform, entry)
    except e:
        caught = Optional[EntryError](e)
    if not caught:
        raise Error("the entry was accepted")
    return caught.take()


def _assert_entry_refused(
    entry: Target, kind: Int, text: String, label: String = ""
) raises:
    var why = _entry_refusal(LINUX(), entry)
    assert_equal(why.kind, kind, msg=label)
    assert_equal(String(why), text, msg=label)


def _assert_entry_accepted(entry: Target, label: String = "") raises:
    try:
        check_entry(web(), LINUX(), entry)
    except e:
        raise Error(String("refused ") + label + ": " + String(e))


def _unknown_platform_text(key: String) -> String:
    return (
        String('the targets key "')
        + key
        + '" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64'
    )


def _entries_text(platform: String, count: Int) -> String:
    return (
        String("the list of ")
        + platform
        + " has "
        + String(count)
        + " entries, not 1 to 8"
    )


def _self_list_text(platform: String) -> String:
    return (
        String("the list of ")
        + platform
        + " for the service hostkeeper is not one native entry"
    )


def _installer_text(name: String) -> String:
    return (
        String('the installer "')
        + name
        + '" is not 1 to 32 bytes of a-z, 0-9 and `-`'
    )


def _store_text(name: String) -> String:
    return (
        String('the store "')
        + name
        + '" is not 1 to 32 bytes of a-z, 0-9 and `-`'
    )


def _digest_text(of: String, digest: String) -> String:
    return (
        String("the ")
        + of
        + ' digest "'
        + digest
        + '" is not 64 lower-case hex characters'
    )


def _entries(count: Int) -> TargetList:
    """`count` entries, each of its own installer name."""
    var out = List[Target]()
    for i in range(count):
        var entry = unlisted("tarball")
        entry.installer = String("format-") + String(i)
        out.append(entry^)
    return TargetList(out^)


def _with_installer(name: String) -> Target:
    var entry = unlisted("tarball")
    entry.installer = name
    return entry^


def _manifest_of(entry: Target) -> Manifest:
    return entry.manifest.value().copy()


def _put_manifest(mut entry: Target, var manifest: Manifest):
    entry.manifest = Optional[Manifest](manifest^)


def _bundle_of(entry: Target) -> Blob:
    return entry.attestation.value().copy()


def _put_bundle(mut entry: Target, var bundle: Blob):
    entry.attestation = Optional[Blob](bundle^)


def _locations_at(count: Int) -> List[Location]:
    var out = List[Location]()
    for i in range(count):
        out.append(location("github", String("r/") + String(i)))
    return out^


def _len(entry: Target) raises -> Int:
    return len(encode_proto(entry))


# --- the tests --------------------------------------------------------------


# Proves the requested shapes pass: three platforms of one list each, or a
# single platform with the others left out. Catches the shape refused.
def test_a_release_of_lists_for_some_platforms_passes() raises:
    var all = _three(
        "linux-x86_64",
        named_list(_native()),
        "linux-arm64",
        named_list(_names("tarball")),
        "macos-arm64",
        list_of(_names("macos-pkg")),
    )
    _assert_targets_accepted(all)
    var one = _one("macos-arm64", list_of(_names("macos-pkg")))
    _assert_targets_accepted(one)


# Proves a set with no platform, or a key that is not one of the three, is
# refused with the text naming the key. Catches a set with no platform, or a
# misspelt key, passing.
def test_the_targets_name_one_to_three_of_the_platforms_and_no_other_key() raises:
    var empty = Dict[String, TargetList]()
    _assert_targets_refused(
        empty, TargetError.NO_PLATFORM, "the targets name no platform"
    )
    var keys = _names("linux-riscv64", "Linux-x86_64", "linux_x86_64", "")
    for i in range(len(keys)):
        var set = _two(
            "linux-x86_64",
            named_list(_native()),
            keys[i],
            named_list(_native()),
        )
        _assert_targets_refused(
            set,
            TargetError.UNKNOWN_PLATFORM,
            _unknown_platform_text(keys[i]),
            keys[i],
        )
    assert_equal(
        _unknown_platform_text("linux-riscv64"),
        'the targets key "linux-riscv64" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64',
    )


# Proves a list holds 1 to 8 entries. Catches an empty list or one of 9
# entries passing, or one of 8 refused.
def test_a_list_holds_1_to_8_entries() raises:
    _assert_targets_accepted(_one("linux-arm64", _entries(8)))
    var counts = List[Int]()
    counts.append(0)
    counts.append(9)
    for i in range(len(counts)):
        _assert_targets_refused(
            _one("linux-arm64", _entries(counts[i])),
            TargetError.ENTRIES,
            _entries_text("linux-arm64", counts[i]),
            String(counts[i]),
        )
    assert_equal(
        _entries_text("linux-arm64", 9),
        "the list of linux-arm64 has 9 entries, not 1 to 8",
    )


# Proves a list names no installer twice, and that one installer in two
# platforms' lists is fine. Catches two entries of one installer passing
# (the second could never be picked), or one installer in two lists refused.
def test_a_list_names_no_installer_twice() raises:
    var twice = _one("linux-x86_64", named_list(_names("deb", "tarball", "deb")))
    var why = _targets_refusal_for(web(), twice)
    assert_equal(why.kind, TargetError.DUPLICATE_INSTALLER)
    assert_equal(
        String(why),
        'the list of linux-x86_64 has two entries of the installer "deb"',
    )
    var across = _two(
        "linux-x86_64",
        named_list(_names("tarball")),
        "linux-arm64",
        named_list(_names("tarball")),
    )
    _assert_targets_accepted(across)


# Proves the service `hostkeeper` is set with its native entry alone, and any
# other service is not held to that. Catches `hostkeeper` set with an archive
# entry alone or with one of any other format, which no daemon could install,
# or another service held to it. Its native entries are the native tests'.
def test_hostkeeper_is_set_with_no_installer_but_its_native_one() raises:
    var hostkeeper = ServiceName.parse("hostkeeper")
    var bad = List[List[String]]()
    bad.append(_names(ARCHIVE_INSTALLER))
    bad.append(_names("tarball"))
    bad.append(_names(ARCHIVE_INSTALLER, "tarball"))
    bad.append(_names("deb", ARCHIVE_INSTALLER))
    for i in range(len(bad)):
        # Manifests of hostkeeper's own: no unit or placed file of the
        # service `web`.
        var list = named_list(bad[i])
        for at in range(len(list.entries)):
            var manifest = _manifest_of(list.entries[at])
            manifest.run = List[String]()
            manifest.place = List[Place]()
            _put_manifest(list.entries[at], manifest^)
        var set = _one("linux-arm64", list^)
        var why = _targets_refusal_for(hostkeeper, set)
        assert_equal(why.kind, TargetError.SELF_LIST)
        assert_equal(String(why), _self_list_text("linux-arm64"))
    var other = _one(
        "linux-arm64", named_list(_names("tarball", ARCHIVE_INSTALLER))
    )
    _assert_targets_accepted(other)


# Proves an entry naming a withdrawn installer is accepted as an entry naming
# any unknown installer is, whatever manifest it carries. Catches a withdrawn
# name (`hostkeeper-archive`, `tarball`, `oci-image`) refused.
def test_an_entry_naming_a_withdrawn_installer_is_accepted_as_any_unknown_name_is() raises:
    var withdrawn = _names(ARCHIVE_INSTALLER, "tarball", "oci-image")
    for i in range(len(withdrawn)):
        var name = withdrawn[i]
        _assert_entry_accepted(named(name), name)
        _assert_entry_accepted(unlisted(name), name)
        var set = _one("linux-x86_64", named_list(_names(name, "deb")))
        _assert_targets_accepted(set, name)


# Proves of several broken platforms the first spelling is the answer.
# Catches two broken platforms refused for a different one from run to run.
def test_of_several_broken_platforms_the_first_spelling_is_the_answer() raises:
    var set = _three(
        "macos-arm64",
        _entries(0),
        "linux-x86_64",
        _entries(9),
        "linux-arm64",
        _entries(0),
    )
    _assert_targets_refused(
        set, TargetError.ENTRIES, _entries_text("linux-arm64", 0)
    )


# Proves the answer does not depend on the order the caller's map holds its
# keys in: two unknown keys, and an unknown key beside a broken list, given
# in both orders, are refused for the same one. Catches the answer following
# the insertion order of the map.
def test_the_answer_does_not_depend_on_the_order_the_keys_are_given_in() raises:
    var forward = _three(
        "windows-x86_64",
        named_list(_native()),
        "linux-riscv64",
        named_list(_native()),
        "macos-arm64",
        _entries(0),
    )
    var backward = _three(
        "macos-arm64",
        _entries(0),
        "linux-riscv64",
        named_list(_native()),
        "windows-x86_64",
        named_list(_native()),
    )
    _assert_targets_refused(
        forward,
        TargetError.UNKNOWN_PLATFORM,
        _unknown_platform_text("linux-riscv64"),
    )
    _assert_targets_refused(
        backward,
        TargetError.UNKNOWN_PLATFORM,
        _unknown_platform_text("linux-riscv64"),
    )
    var lists_forward = _three(
        "macos-arm64",
        _entries(0),
        "linux-x86_64",
        named_list(_native()),
        "linux-arm64",
        _entries(0),
    )
    var lists_backward = _three(
        "linux-arm64",
        _entries(0),
        "linux-x86_64",
        named_list(_native()),
        "macos-arm64",
        _entries(0),
    )
    _assert_targets_refused(
        lists_forward, TargetError.ENTRIES, _entries_text("linux-arm64", 0)
    )
    _assert_targets_refused(
        lists_backward, TargetError.ENTRIES, _entries_text("linux-arm64", 0)
    )


# Proves each list's manifests are judged by the list's own platform: a Mac's
# launchd labels pass on macos-arm64, and a deb manifest's systemd units are
# refused there. Catches the coordinator judging a list's unit names by
# another platform than the list's.
def test_each_lists_manifests_are_judged_by_its_own_platform() raises:
    var set = _two(
        "macos-arm64",
        list_of(_names("macos-pkg")),
        "linux-arm64",
        named_list(_names("deb")),
    )
    _assert_targets_accepted(set)
    var crossed = _one("macos-arm64", named_list(_names("deb")))
    var why = _targets_refusal_for(web(), crossed)
    assert_equal(why.kind, TargetError.ENTRY)
    assert_equal(why.platform, "macos-arm64")
    assert_equal(why.at, 0)
    assert_true(Bool(why.entry))
    assert_equal(why.entry.value().kind, EntryError.MANIFEST)
    assert_true(Bool(why.entry.value().manifest))
    assert_equal(why.entry.value().manifest.value().kind, ManifestError.RUN_UNIT)
    assert_equal(
        String(why),
        String("entry 0 of macos-arm64: the run entry \"web-cache.timer\" is not a launchd label of the service: it is neither the service name nor the service name, `.` and more"),
    )


# Proves an entry's error is reported with its platform and its place in the
# list. Catches an entry's error reported without them, or not at all.
def test_an_entry_that_breaks_a_rule_is_named_by_platform_and_place() raises:
    var bad = named_list(_native())
    bad.entries[1].bytes = 0
    var set = _one("linux-x86_64", bad^)
    var why = _targets_refusal_for(web(), set)
    assert_equal(why.kind, TargetError.ENTRY)
    assert_equal(why.platform, "linux-x86_64")
    assert_equal(why.at, 1)
    assert_equal(why.entry.value().kind, EntryError.ZERO_BYTES)
    assert_equal(
        String(why), "entry 1 of linux-x86_64: the artifact's bytes is 0"
    )


# Proves an installer is 1 to 32 bytes of lower-case letters, digits and
# hyphens, and an unknown installer of that grammar is accepted. Catches a
# name outside the grammar passing, one at its limit refused, or an unknown
# installer of the grammar refused (no daemon lists it, so it is never
# picked).
def test_an_installer_is_1_to_32_bytes_of_lower_case_letters_digits_and_hyphens() raises:
    var good = _names("deb", "flatpak", "snap-2", _repeat("a", 32), "-")
    for i in range(len(good)):
        _assert_entry_accepted(_with_installer(good[i]), good[i])
    var bad = _names("", _repeat("a", 33), "Deb", "deb_x", "deb x", "débian")
    for i in range(len(bad)):
        _assert_entry_refused(
            _with_installer(bad[i]),
            EntryError.INSTALLER,
            _installer_text(bad[i]),
            bad[i],
        )
    assert_equal(
        _installer_text("Deb"),
        'the installer "Deb" is not 1 to 32 bytes of a-z, 0-9 and `-`',
    )


# Proves every digest, the artifact's and the attestation's, is 64 lower-case
# hex characters. Catches a digest of 63 hex digits, with an upper-case letter
# or a letter past `f` passing, for the artifact or the attestation.
def test_every_digest_is_64_lower_case_hex_characters() raises:
    var short = _repeat("a", 63)
    var bad = _names(
        String("A") + _repeat("a", 63),
        short,
        _repeat("a", 65),
        String("g") + _repeat("a", 63),
        "",
    )
    for i in range(len(bad)):
        var artifact = named("deb")
        artifact.digest = bad[i]
        _assert_entry_refused(
            artifact, EntryError.DIGEST, _digest_text("artifact", bad[i]), bad[i]
        )
        var bundle = named("deb")
        var blob = _bundle_of(bundle)
        blob.digest = bad[i]
        _put_bundle(bundle, blob^)
        _assert_entry_refused(
            bundle, EntryError.DIGEST, _digest_text("attestation", bad[i]), bad[i]
        )
    var digits = named("deb")
    digits.digest = _repeat("0123456789abcdef", 4)
    _assert_entry_accepted(digits)
    assert_equal(
        _digest_text("artifact", short),
        String('the artifact digest "') + short + '" is not 64 lower-case hex characters',
    )


# Proves an artifact is 1 byte or more. Catches an artifact of 0 bytes
# passing, or one of 1 byte, or of the largest size, refused.
def test_an_artifact_is_1_byte_or_more() raises:
    var sizes = List[UInt64]()
    sizes.append(0)
    sizes.append(1)
    sizes.append(UInt64.MAX)
    for i in range(len(sizes)):
        var entry = named("deb")
        entry.bytes = sizes[i]
        if sizes[i] == 0:
            _assert_entry_refused(
                entry, EntryError.ZERO_BYTES, "the artifact's bytes is 0"
            )
        else:
            _assert_entry_accepted(entry, String(sizes[i]))


# Proves an entry needs an attestation of 1 byte to 1 MiB. Catches an entry
# with no attestation, or one of 0 bytes or over 1 MiB, passing; one of 1 byte
# or of exactly 1 MiB refused.
def test_an_attestation_is_required_and_1_byte_to_1_mib() raises:
    var none = named("deb")
    none.attestation = Optional[Blob]()
    _assert_entry_refused(
        none, EntryError.NO_ATTESTATION, "the entry has no attestation"
    )
    var sizes = List[UInt64]()
    sizes.append(0)
    sizes.append(1)
    sizes.append(MAX_ATTESTATION_BYTES)
    sizes.append(MAX_ATTESTATION_BYTES + 1)
    var accepted = List[Bool]()
    accepted.append(False)
    accepted.append(True)
    accepted.append(True)
    accepted.append(False)
    for i in range(len(sizes)):
        var entry = named("deb")
        var blob = _bundle_of(entry)
        blob.bytes = sizes[i]
        _put_bundle(entry, blob^)
        if accepted[i]:
            _assert_entry_accepted(entry, String(sizes[i]))
        else:
            _assert_entry_refused(
                entry,
                EntryError.ATTESTATION_BYTES,
                String("the attestation's bytes is ")
                + String(sizes[i])
                + ", not 1 to 1048576",
                String(sizes[i]),
            )


# Proves the artifact and its attestation each have 1 to 8 locations. Catches
# an artifact or an attestation with no location or with 9 passing, or one
# with 8 refused.
def test_an_artifact_and_its_attestation_each_have_1_to_8_locations() raises:
    var counts = List[Int]()
    counts.append(0)
    counts.append(1)
    counts.append(8)
    counts.append(9)
    for i in range(len(counts)):
        var count = counts[i]
        var ok = count == 1 or count == 8
        var artifact = named("deb")
        artifact.locations = _locations_at(count)
        var bundle = named("deb")
        var blob = _bundle_of(bundle)
        blob.locations = _locations_at(count)
        _put_bundle(bundle, blob^)
        if ok:
            _assert_entry_accepted(artifact, String(count))
            _assert_entry_accepted(bundle, String(count))
        else:
            _assert_entry_refused(
                artifact,
                EntryError.LOCATIONS,
                String("the artifact has ") + String(count) + " locations, not 1 to 8",
                String(count),
            )
            _assert_entry_refused(
                bundle,
                EntryError.LOCATIONS,
                String("the attestation has ") + String(count) + " locations, not 1 to 8",
                String(count),
            )
    var nine = named("deb")
    nine.locations = _locations_at(9)
    _assert_entry_refused(
        nine,
        EntryError.LOCATIONS,
        "the artifact has 9 locations, not 1 to 8",
    )


# Proves every location names a store and a locator of the grammar, in the
# artifact or in the attestation. Catches a store that is not a store's name,
# or a locator that breaks the grammar, passing.
def test_every_location_names_a_store_and_a_locator_of_the_grammar() raises:
    var stores = _names("", "GitHub", "lan_mirror", _repeat("s", 33))
    for i in range(len(stores)):
        var entry = named("deb")
        var places = List[Location]()
        places.append(location(stores[i], "a/b"))
        entry.locations = places^
        _assert_entry_refused(
            entry, EntryError.STORE, _store_text(stores[i]), stores[i]
        )
    var longest = named("deb")
    var one = List[Location]()
    one.append(location(_repeat("s", 32), "a/b"))
    longest.locations = one^
    _assert_entry_accepted(longest)
    var bundle = named("deb")
    var blob = _bundle_of(bundle)
    var dotted = List[Location]()
    dotted.append(location("github", "../x"))
    blob.locations = dotted^
    _put_bundle(bundle, blob^)
    _assert_entry_refused(
        bundle,
        EntryError.LOCATOR,
        'the locator "../x" has a `.` or `..` segment',
    )
    assert_equal(
        _store_text("GitHub"),
        'the store "GitHub" is not 1 to 32 bytes of a-z, 0-9 and `-`',
    )


def _locators_of(total: Int) raises -> Target:
    """An entry whose locators, the artifact's and the attestation's, are
    `total` bytes in all."""
    var entry = named("deb")
    # Three locators of the artifact and one of the bundle, the last taking
    # the remainder.
    var part = total // 4
    var own = List[Location]()
    own.append(location("github", _repeat("a", part)))
    own.append(location("lan", _repeat("b", part)))
    own.append(location("lan", _repeat("c", part)))
    entry.locations = own^
    var blob = _bundle_of(entry)
    var attested = List[Location]()
    attested.append(location("github", _repeat("d", total - 3 * part)))
    blob.locations = attested^
    _put_bundle(entry, blob^)
    return entry^


# Proves an entry holds at most 2 KiB of locators in all, the artifact's and
# the attestation's together. Catches an entry over 2 KiB of locators passing,
# the count taken over the artifact's alone, or an entry of exactly 2 KiB
# refused.
def test_an_entry_holds_at_most_2_kib_of_locators_in_all() raises:
    _assert_entry_accepted(_locators_of(MAX_LOCATOR_BYTES_PER_ENTRY))
    _assert_entry_refused(
        _locators_of(MAX_LOCATOR_BYTES_PER_ENTRY + 1),
        EntryError.LOCATOR_BYTES,
        "the entry's locators are 2049 bytes in all, more than 2048",
    )


def _entry_of(bytes: Int) raises -> Target:
    """An entry that encodes to exactly `bytes`, by padding its manifest."""
    var entry = unlisted("tarball")
    var rest = _len(entry) - len(encode_proto(entry.manifest.value()))
    # The manifest's length prefix grows with it; aim a little short, then
    # settle.
    var manifest = entry.manifest.take()
    pad_manifest_to(manifest, bytes - rest - 3)
    entry.manifest = Optional[Manifest](manifest^)
    while _len(entry) < bytes:
        var grown = entry.manifest.take()
        var length = len(encode_proto(grown))
        pad_manifest_to(grown, length + 1)
        entry.manifest = Optional[Manifest](grown^)
    assert_equal(_len(entry), bytes)
    return entry^


# Proves an entry over 24 KiB is refused with its encoded size, and one of
# exactly 24 KiB passes the entry's limit and is refused for its manifest (an
# entry reaches 24 KiB only with a manifest over 16 KiB). Catches an entry
# over 24 KiB passing, or the size measured on something other than its
# encoding.
def test_an_entry_of_24_kib_passes_its_limit_and_one_byte_more_is_refused() raises:
    var over = _entry_of(MAX_ENTRY_BYTES + 1)
    _assert_entry_refused(
        over,
        EntryError.TOO_LARGE,
        "the entry is 24577 bytes encoded, more than 24576",
    )
    var at = _entry_of(MAX_ENTRY_BYTES)
    var why = _entry_refusal(LINUX(), at)
    assert_equal(why.kind, EntryError.MANIFEST)
    assert_equal(why.manifest.value().kind, ManifestError.TOO_LARGE)
    var size = len(encode_proto(at.manifest.value()))
    assert_true(size > 16384)
    assert_equal(
        String(why),
        String("the manifest is ") + String(size) + " bytes encoded, more than 16384",
    )


# Proves every entry has a manifest passing the rules of every manifest, and
# that the rule of the entry's installer is not the coordinator's. Catches an
# entry with no manifest, or one whose manifest breaks a rule, passing; or the
# coordinator applying a rule of the entry's installer.
def test_every_entry_has_a_manifest_passing_the_rules_of_every_manifest() raises:
    var none = named("deb")
    none.manifest = Optional[Manifest]()
    _assert_entry_refused(
        none, EntryError.NO_MANIFEST, "the entry has no manifest"
    )
    var bad = named("deb")
    var manifest = _manifest_of(bad)
    var run = List[String]()
    run.append("api.service")
    manifest.run = run^
    _put_manifest(bad, manifest^)
    var why = _entry_refusal(LINUX(), bad)
    assert_equal(why.kind, EntryError.MANIFEST)
    assert_equal(why.manifest.value().kind, ManifestError.RUN_UNIT)
    assert_equal(
        String(why),
        'the run entry "api.service" does not begin with the service name, alone or followed by `-`',
    )
    # A deb manifest without its package: the installer's rule, the daemon's
    # alone.
    var native = named("deb")
    var without = _manifest_of(native)
    without.package = Optional[String]()
    _put_manifest(native, without^)
    _assert_entry_accepted(native)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
