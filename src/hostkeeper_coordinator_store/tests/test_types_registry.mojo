# =============================================================================
# test_types_registry.mojo -- Digest, IndexKey, IndexRecord, Release and Registry: their serde forms and checks.
# =============================================================================
#
# Ports the Rust test `a_digest_and_a_registry_are_read_strictly` of
# crates/hostkeeper-coordinator/src/state_safety_digest_tests.rs (with the exact texts of serde's refusals, where the
# Rust test matches only the variant), and asserts the serde forms of `IndexKey`, `IndexRecord` and the untagged
# `Release` that registry.rs derives. Skipped, as tests of logic that is not ported: the test of the cap (`record`,
# `oldest_droppable`, `MAX_REGISTRY`) and every test of that file that sets a version through the service.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform as IndexPlatform
from hostkeeper_wire.names import Platform
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import JsonError, parse_document, write_text
from hostkeeper_coordinator_store.registry import (
    Digest,
    DigestError,
    IndexKey,
    IndexRecord,
    Registry,
    Release,
    index_platform,
)
from hostkeeper_coordinator_store.errors import RegistryError

comptime D1 = "1111111111111111111111111111111111111111111111111111111111111111"
comptime D2 = "2222222222222222222222222222222222222222222222222222222222222222"
comptime D3 = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
comptime UNTAGGED = "data did not match any variant of untagged enum Release"


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _digest(text: String) raises -> Digest:
    return Digest.parse(text)


def _record(text: String, strict: Bool = False) raises -> IndexRecord:
    return IndexRecord.from_json(parse_document(text), strict)


def _record_refused(text: String, strict: Bool = False) raises -> String:
    try:
        _ = IndexRecord.from_json(parse_document(text), strict)
    except e:
        return e.text
    return String("accepted")


def _read(text: String) raises -> Registry:
    return Registry.read(parse_document(text))


def _read_refused(text: String) raises -> String:
    var doc = parse_document(text)
    try:
        _ = Registry.read(doc)
    except e:
        return String(e)
    return String("accepted")


# Proves a digest is 64 lowercase hex characters and its refusal says so. Catches a rule loosened: upper case, a
# length other than 64, a character beyond `f`.
def test_a_digest_is_64_lowercase_hex_characters() raises:
    assert_equal(_digest(D1).as_str(), D1)
    assert_equal(String(_digest(D3)), D3)
    assert_equal(_digest(_rep("ab", 32)).as_str(), _rep("ab", 32))
    var refused = List[String]()
    refused.append(_rep("AB", 32))
    refused.append("")
    refused.append(_rep("1", 63))
    refused.append(_rep("1", 65))
    refused.append(_rep("g", 64))
    refused.append(_rep("1", 63) + "é")
    refused.append(_rep("1", 63) + " ")
    for i in range(len(refused)):
        var failed = False
        try:
            _ = Digest.parse(refused[i])
        except e:
            failed = True
            assert_equal(String(e), "a digest is 64 lowercase hex characters")
            assert_true(e == DigestError())
            assert_false(e != DigestError())
        assert_true(failed)
    assert_true(_digest(D1) == _digest(D1))
    assert_true(_digest(D1) != _digest(D2))


# Proves a digest reads from a JSON string only, with serde's words for another value and the digest's own words for a
# string that is none, and is written as that string. Catches a digest read from a number or written as an object.
def test_a_digest_reads_and_writes_as_a_string() raises:
    assert_equal(String(Digest.from_json(parse_document(String('"') + String(D1) + '"'))), D1)
    assert_equal(write_text(_digest(D2).to_json()), String('"') + String(D2) + '"')
    var failed = False
    try:
        _ = Digest.from_json(parse_document("5"))
    except e:
        failed = True
        assert_equal(e.text, "invalid type: integer `5`, expected a string")
    assert_true(failed)
    failed = False
    try:
        _ = Digest.from_json(parse_document('"AB"'))
    except e:
        failed = True
        assert_equal(e.text, "a digest is 64 lowercase hex characters")
    assert_true(failed)


# Proves a key spells one of the three platforms of an index (the Mac as `macos-arm64`), refuses any other spelling with
# the platform's words, is written as its spelling, and that the wire's platforms map to the index's. Catches the wire's
# `darwin-arm64` accepted as an index key, or a platform mapped to another.
def test_an_index_key_is_a_platform_of_the_index() raises:
    assert_equal(IndexKey.parse("linux-x86_64").as_str(), "linux-x86_64")
    assert_equal(IndexKey.parse("linux-arm64").as_str(), "linux-arm64")
    assert_equal(String(IndexKey.parse("macos-arm64")), "macos-arm64")
    assert_true(IndexKey.parse("linux-arm64") == IndexKey(IndexPlatform.LINUX_ARM64))
    assert_true(IndexKey.parse("linux-arm64") != IndexKey(IndexPlatform.MACOS_ARM64))
    assert_equal(write_text(IndexKey(IndexPlatform.MACOS_ARM64).to_json()), '"macos-arm64"')
    var failed = False
    try:
        _ = IndexKey.parse("darwin-arm64")
    except e:
        failed = True
        assert_equal(String(e), '"darwin-arm64" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64')
    assert_true(failed)
    failed = False
    try:
        _ = IndexKey.from_json(parse_document("1"))
    except e:
        failed = True
        assert_equal(e.text, "invalid type: integer `1`, expected a string")
    assert_true(failed)
    failed = False
    try:
        _ = IndexKey.from_json(parse_document('"Linux-x86_64"'))
    except e:
        failed = True
        assert_equal(e.text, '"Linux-x86_64" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64')
    assert_true(failed)
    assert_true(IndexKey.from_json(parse_document('"linux-arm64"')) == IndexKey(IndexPlatform.LINUX_ARM64))
    assert_true(index_platform(Platform.LINUX_X86_64) == IndexPlatform.LINUX_X86_64)
    assert_true(index_platform(Platform.LINUX_ARM64) == IndexPlatform.LINUX_ARM64)
    assert_true(index_platform(Platform.DARWIN_ARM64) == IndexPlatform.MACOS_ARM64)


# Proves an index record reads from an object of its digest and its packages by platform, lists them in key order, and
# is written back as `digest` then `packages` in key order. Catches packages written in the order they were read, or a
# platform lost.
def test_an_index_record_round_trips_in_key_order() raises:
    var text = String('{"digest":"') + D1 + '","packages":{"macos-arm64":"' + D3 + '","linux-arm64":"' + D2 + '"}}'
    var record = _record(text)
    assert_equal(record.digest.as_str(), D1)
    assert_equal(len(record.packages), 2)
    assert_equal(record.package(IndexKey.parse("linux-arm64")).value().as_str(), D2)
    assert_equal(record.package(IndexKey.parse("macos-arm64")).value().as_str(), D3)
    assert_false(Bool(record.package(IndexKey.parse("linux-x86_64"))))
    var platforms = record.platforms()
    assert_equal(len(platforms), 2)
    assert_equal(platforms[0].as_str(), "linux-arm64")
    assert_equal(platforms[1].as_str(), "macos-arm64")
    assert_equal(
        write_text(record.to_json()),
        String('{"digest":"') + D1 + '","packages":{"linux-arm64":"' + D2 + '","macos-arm64":"' + D3 + '"}}',
    )
    var none = _record(String('{"digest":"') + D1 + '","packages":{}}')
    assert_equal(len(none.packages), 0)
    assert_equal(write_text(none.to_json()), String('{"digest":"') + D1 + '","packages":{}}')
    var built = IndexRecord(_digest(D1))
    built.put(IndexKey.parse("macos-arm64"), _digest(D3))
    built.put(IndexKey.parse("linux-arm64"), _digest(D2))
    assert_true(built == record)
    built.put(IndexKey.parse("linux-arm64"), _digest(D1))
    assert_true(built != record)
    assert_true(built.packages != record.packages)


# Proves an index record reads as serde reads a struct that denies unknown fields: a member it does not know, a missing
# member, a key that is no platform, a value that is no digest, a non-map `packages`, and the array form of its two
# fields are each refused or read with serde's words; a field named twice is refused only when serde reads the text.
# Catches an unknown field skipped, or a bad platform key taken.
def test_an_index_record_is_read_strictly() raises:
    var d = String('"digest":"') + D1 + '"'
    assert_equal(
        _record_refused(String("{") + d + ',"packages":{},"url":"x"}'),
        "unknown field `url`, expected `digest` or `packages`",
    )
    assert_equal(_record_refused(String("{") + d + "}"), "missing field `packages`")
    assert_equal(_record_refused('{"packages":{}}'), "missing field `digest`")
    assert_equal(
        _record_refused(String("{") + d + ',"packages":{"darwin-arm64":"' + D2 + '"}}'),
        '"darwin-arm64" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64',
    )
    assert_equal(
        _record_refused(String("{") + d + ',"packages":{"linux-arm64":"short"}}'), "a digest is 64 lowercase hex characters"
    )
    assert_equal(_record_refused(String("{") + d + ',"packages":[]}'), "invalid type: sequence, expected a map")
    assert_equal(_record_refused('{"digest":"x","packages":{}}'), "a digest is 64 lowercase hex characters")
    assert_equal(_record_refused('"x"'), 'invalid type: string "x", expected struct IndexRecord')
    assert_equal(_record_refused("[]"), "invalid length 0, expected struct IndexRecord with 2 elements")
    assert_equal(_record_refused(String("[") + d.replace('"digest":', "") + ',{"linux-arm64":"' + D2 + '"}]'), "accepted")
    assert_equal(_record_refused(String("{") + d + "," + d + ',"packages":{}}', False), "accepted")
    assert_equal(_record_refused(String("{") + d + "," + d + ',"packages":{}}', True), "duplicate field `digest`")
    assert_equal(_record_refused(String("[") + d.replace('"digest":', "") + ',{},1]', True), "trailing characters")


# Proves the untagged release is a package digest when the value is a string that is one, an index record when it is a
# record, and else refused with serde's one text for an untagged enum whatever the value is. Each is written back as
# read. Catches a string that is no digest taken as a release, or a record with an unknown field taken.
def test_a_release_is_a_digest_or_an_index_record() raises:
    var package = Release.from_json(parse_document(String('"') + String(D1) + '"'))
    assert_true(package.kind == Release.PACKAGE)
    assert_equal(package.digest.as_str(), D1)
    assert_equal(write_text(package.to_json()), String('"') + String(D1) + '"')
    assert_true(package == Release.package(_digest(D1)))
    var text = String('{"digest":"') + D1 + '","packages":{"linux-x86_64":"' + D2 + '"}}'
    var index = Release.from_json(parse_document(text))
    assert_true(index.kind == Release.INDEX)
    assert_equal(index.index.digest.as_str(), D1)
    assert_equal(write_text(index.to_json()), text)
    assert_true(index == Release.of_index(_record(text)))
    assert_true(index != package)
    assert_true(package != Release.package(_digest(D2)))
    var bad = List[String]()
    bad.append('"x"')
    bad.append("5")
    bad.append("null")
    bad.append("[]")
    bad.append("{}")
    bad.append(String('{"digest":"') + String(D1) + '","packages":{},"extra":1}')
    bad.append(String('{"digest":"') + String(D1) + '"}')
    for i in range(len(bad)):
        var failed = False
        try:
            _ = Release.from_json(parse_document(bad[i]))
        except e:
            failed = True
            assert_equal(e.text, UNTAGGED)
        assert_true(failed)


# Proves a registry reads an object of versions to releases, and refuses what is not one with the texts of
# `RegistryError`: a value that is not an object, a value that is no release, a key that is no version. Catches a
# registry read that takes what is not one, the Rust test's own claim.
def test_a_registry_is_read_strictly() raises:
    assert_equal(len(_read(String('{"2.0":"') + String(D1) + '"}')), 1)
    assert_equal(_read_refused('["2.0"]'), "digests: invalid type: sequence, expected a map")
    assert_equal(_read_refused('"2.0"'), 'digests: invalid type: string "2.0", expected a map')
    assert_equal(_read_refused("null"), "digests: invalid type: null, expected a map")
    assert_equal(_read_refused('{"2.0":"x"}'), String("digests: ") + String(UNTAGGED))
    assert_equal(_read_refused('{"2.0":5}'), String("digests: ") + String(UNTAGGED))
    assert_equal(_read_refused(String('{"v2":"') + String(D1) + '"}'), 'digests: "v2" is not a version')
    assert_equal(_read_refused(String('{"":"') + String(D1) + '"}'), 'digests: "" is not a version')
    assert_equal(
        _read_refused(String('{"v9":"') + String(D1) + '","3.0":"' + String(D1) + '","1 0":"' + String(D2) + '"}'),
        'digests: "1 0" is not a version',
    )
    assert_equal(_read_refused(String('{"2.0":"x","v2":"') + String(D1) + '"}'), String("digests: ") + String(UNTAGGED))
    var failed = False
    var doc = parse_document(String('{"v2":"') + String(D1) + '"}')
    try:
        _ = Registry.read(doc)
    except e:
        failed = True
        assert_true(e.kind == RegistryError.VERSION)
        assert_equal(e.detail, "v2")
    assert_true(failed)
    assert_equal(_read_refused("{}"), "accepted")


# Proves a registry holds each version's release, finds it by version, lists versions in key order, writes back as an
# object in key order whatever the order it was read in, and takes a version written twice as its last release.
# Catches a registry written in file order, or the first of a repeated version kept.
def test_a_registry_keeps_releases_by_version_in_key_order() raises:
    var index = String('{"digest":"') + D3 + '","packages":{"linux-arm64":"' + D2 + '"}}'
    var text = String('{"2.0":"') + D1 + '","1.0":' + index + ',"10.0":"' + D2 + '"}'
    var registry = _read(text)
    assert_equal(len(registry), 3)
    assert_false(registry.is_empty())
    assert_true(_read("{}").is_empty())
    var versions = registry.versions()
    assert_equal(versions[0], "1.0")
    assert_equal(versions[1], "10.0")
    assert_equal(versions[2], "2.0")
    assert_equal(
        write_text(registry.to_json()),
        String('{"1.0":') + index + ',"10.0":"' + D2 + '","2.0":"' + D1 + '"}',
    )
    var found = registry.get(Version.parse("2.0"))
    assert_true(Bool(found))
    assert_true(found.value() == Release.package(_digest(D1)))
    assert_true(registry.release_at(0).kind == Release.INDEX)
    assert_false(Bool(registry.get(Version.parse("3.0"))))
    assert_true(registry == _read(write_text(registry.to_json())))
    assert_true(registry != _read(String('{"2.0":"') + String(D1) + '"}'))
    assert_true(Registry() == _read("{}"))
    var twice = _read(String('{"2.0":"') + String(D1) + '","2.0":"' + String(D2) + '"}')
    assert_equal(len(twice), 1)
    assert_true(twice.release_at(0) == Release.package(_digest(D2)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
