# =============================================================================
# test_seal.mojo -- the seal `seal.json`: its text, its reading, and the map of platforms.
#
# crates/hostkeeper-pxe/src/seal.rs has no tests of its own (fetch_tests.rs holds the text of a fetch's seal to the byte, and
# serve/tests/sealed.rs reads one); these are the tests of the Mojo port, each held to the text the Rust types write.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._json import JsonShape

from hostkeeper_pxe.seal import (
    SEAL_FILE,
    SEAL_FORMAT,
    Seal,
    SealedDeb,
    SealedFile,
    SealedNetboot,
    SealedPlatforms,
    SealedSet,
)


def _digest(c: String) -> String:
    return c * 64


def _file(name: String, c: String) -> SealedFile:
    return SealedFile(7, name, _digest(c))


def _set(c: String) -> SealedSet:
    return SealedSet(
        SealedDeb(9, "0123456789abcdef0123456789abcdef01234567", "deb/hostkeeper_amd64.deb", _digest(c), "refs/heads/main"),
        _file("hostkeeper/grubx64.efi", c),
        _file("initrd-linux-x86_64", c),
        _file("ubuntu.iso", c),
        _file("vmlinuz-linux-x86_64", c),
        _file("hostkeeper/shimx64.efi", c),
    )


def _seal() -> Seal:
    var platforms = SealedPlatforms()
    platforms.insert("linux-x86_64", _set("b"))
    platforms.insert("linux-arm64", _set("a"))
    return Seal(
        SealedNetboot("0123456789abcdef0123456789abcdef01234567", _digest("c"), "refs/heads/main"),
        platforms^,
        SEAL_FORMAT,
        "26.04.1",
        "1.2.3",
    )


def _refusal(text: String) -> String:
    try:
        _ = Seal.parse(text)
    except e:
        return String(e)
    return String()


def test_the_seal_is_one_line_of_sorted_json() raises:
    """Proves a seal is written as one line of JSON with every object's keys sorted and the platforms in byte order of their
    spelling, ending in a newline, and reads back equal. Catches a seal whose text depends on the order things were put in."""
    var seal = _seal()
    var text = seal.to_json()
    assert_true(text.endswith("}\n"))
    assert_equal(text.count("\n"), 1)
    assert_true(text.startswith('{"netboot":{"commit":"'))
    assert_true(text.find('"linux-arm64"').or_else(-1) < text.find('"linux-x86_64"').or_else(-1))
    assert_true(text.find('"deb":{"bytes":9').or_else(-1) < text.find('"grub":').or_else(-1))
    assert_true(text.find('"seal":1,"ubuntu":"26.04.1","version":"1.2.3"}').or_else(-1) > 0)
    var read = Seal.parse(text)
    assert_true(read == seal)
    assert_equal(read.to_json(), text)
    assert_equal(String(SEAL_FILE), "seal.json")


def test_a_key_the_reader_does_not_know_is_skipped_and_a_missing_one_is_named() raises:
    """Proves a seal grown by a key reads as before, and a seal that lacks a key or holds one of another type is refused with
    the text serde writes. Catches a reader that refuses an additive change, or takes an absent key for a default."""
    var text = _seal().to_json()
    var grown = String(text[byte=: text.byte_length() - 2]) + ',"added_later":{"any":1}}\n'
    assert_true(Seal.parse(grown) == _seal())
    assert_equal(_refusal('{"netboot":{"commit":"a","sha256":"b","source_ref":"c"},"platforms":{},"seal":1,"ubuntu":"u"}'), "missing field `version`")
    assert_equal(_refusal("not json"), "JsonError: malformed literal (expected 'null') at line 1, byte column 1")
    assert_equal(_refusal('{"netboot":1}'), "invalid type: integer `1`, expected struct SealedNetboot")
    assert_true(_refusal('{"netboot":{"commit":"a","sha256":"b","source_ref":"c"},"platforms":{},"seal":"1","ubuntu":"u","version":"v"}').startswith("invalid type: string"))


def test_the_platforms_are_a_map_in_byte_order() raises:
    """Proves a set put under a spelling that is there replaces it, a new spelling goes in byte order, a set taken out is
    given back once, and a map cleared is empty. Catches a map that keeps two sets of one platform."""
    var platforms = SealedPlatforms()
    platforms.insert("b", _set("b"))
    platforms.insert("a", _set("a"))
    platforms.insert("b", _set("c"))
    assert_equal(len(platforms), 2)
    assert_equal(platforms.index("a"), 0)
    assert_equal(platforms.index("b"), 1)
    assert_equal(platforms.index("z"), -1)
    assert_true(platforms.sets[1] == _set("c"))
    assert_true(platforms.sets[1] != _set("b"))
    var taken = platforms.remove("a")
    assert_true(Bool(taken))
    assert_true(not platforms.remove("a"))
    assert_true(not platforms == SealedPlatforms())
    assert_true(platforms != SealedPlatforms())
    platforms.clear()
    assert_equal(len(platforms), 0)
    assert_true(platforms == SealedPlatforms())


def test_every_part_of_a_seal_writes_its_fields() raises:
    """Proves the parts of a seal write their fields for a message. Catches a message that leaves a field out."""
    var file = _file("a", "d")
    assert_equal(String(file), "SealedFile { bytes: 7, name: a, sha256: " + _digest("d") + " }")
    assert_true(String(_set("a")).startswith("SealedSet { deb: SealedDeb {"))
    assert_true(String(_seal()).startswith("Seal { netboot: SealedNetboot {"))
    assert_true(String(_seal().platforms).startswith("{linux-arm64: SealedSet"))
    assert_true(file == file.copy())
    assert_true(file != _file("b", "d"))
    assert_true(_seal() != Seal(_seal().netboot.copy(), SealedPlatforms(), SEAL_FORMAT, "26.04.1", "1.2.3"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
