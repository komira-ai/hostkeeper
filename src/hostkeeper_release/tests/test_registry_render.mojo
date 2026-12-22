# =============================================================================
# test_registry_render.mojo -- the files a host holds and the digest of them.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/registry/render.rs: `render`,
# `repositories_digest` and `keyring_sha256`. Every expected digest is computed
# here, with komira's crypto over bytes this file builds itself, never with the
# code under test.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from hostkeeper_proto.release import Repository
from hostkeeper_release import (
    HostFile,
    KEYRING_SUFFIX,
    MIRROR_DIR,
    REPOSITORIES_DIR,
    SOURCES_SUFFIX,
    keyring_file,
    keyring_sha256,
    render,
    repositories_digest,
)
from hostkeeper_testkit.release_registry import repository
from std.testing import TestSuite, assert_equal, assert_true

comptime _KOMIRA_URI = "https://repo.example.com/debian"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _sha256_hex(data: List[UInt8]) -> String:
    return hex_lower_array_32(sha256(Span(data)))


def _sources(uri: String, suite: String, components: String, signed_by: String) -> List[UInt8]:
    return _bytes(
        String("Types: deb\nURIs: ")
        + uri
        + "\nSuites: "
        + suite
        + "\nComponents: "
        + components
        + "\nSigned-By: "
        + signed_by
        + "\n"
    )


def _file(name: String, var bytes: List[UInt8]) -> HostFile:
    return HostFile(name=name, bytes=bytes^)


def _one(entry: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(entry.copy())
    return out^


def _two(first: Repository, second: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _names(files: List[HostFile]) -> List[String]:
    var out = List[String]()
    for i in range(len(files)):
        out.append(files[i].name)
    return out^


def _assert_names(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _assert_files(got: List[HostFile], want: List[HostFile]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i].name, want[i].name)
        assert_true(got[i].bytes == want[i].bytes, String("the bytes of ") + want[i].name)


def _put_u64_be(mut out: List[UInt8], value: Int):
    for i in range(8):
        out.append(UInt8((value >> (56 - 8 * i)) & 0xFF))


def _add_file(mut buffer: List[UInt8], name: String, content: List[UInt8]):
    """One file as the digest hashes it: name, a zero byte, the length in eight big-endian bytes, the bytes."""
    var name_bytes = _bytes(name)
    for i in range(len(name_bytes)):
        buffer.append(name_bytes[i])
    buffer.append(0)
    _put_u64_be(buffer, len(content))
    for i in range(len(content)):
        buffer.append(content[i])


# Proves the constants are the names a host's directory uses. Catches a
# directory, suffix or keyring file name that drifted from what the held script
# and the host's apt configuration read.
def test_the_names_of_a_hosts_directory() raises:
    assert_equal(REPOSITORIES_DIR, "/etc/hostkeeper/repositories")
    assert_equal(KEYRING_SUFFIX, ".gpg")
    assert_equal(SOURCES_SUFFIX, ".sources")
    assert_equal(keyring_file("komira"), "komira.gpg")


# Proves komira renders the three files the held script writes, to the byte,
# sorted by name. Catches a changed line, a missing file or an unsorted list.
def test_komira_renders_the_files_the_held_script_writes() raises:
    var entry = repository("komira")
    var key = String("/etc/hostkeeper/repositories/komira.gpg")
    var want = List[HostFile]()
    want.append(_file("komira-stable.sources", _sources(_KOMIRA_URI, "stable", "main", key)))
    want.append(_file("komira-testing.sources", _sources(_KOMIRA_URI, "testing", "main", key)))
    want.append(_file("komira.gpg", entry.keyring.copy()))
    _assert_files(render(_one(entry), REPOSITORIES_DIR, MIRROR_DIR), want)
    var literal = _bytes(
        "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\n"
        "Signed-By: /etc/hostkeeper/repositories/komira.gpg\n"
    )
    assert_true(_sources(_KOMIRA_URI, "stable", "main", key) == literal)


# Proves components are joined by one space and the keyring is named under the
# directory given. Catches a wrong separator or a directory taken from a
# constant instead of the argument.
def test_components_are_joined_by_a_space_and_the_directory_is_the_one_given() raises:
    var entry = repository("a")
    entry.suites = List[String]()
    entry.suites.append("only")
    entry.components = List[String]()
    entry.components.append("main")
    entry.components.append("contrib")
    entry.components.append("non-free")
    var files = render(_one(entry), "/scratch/dir", "/scratch/mirror")
    assert_true(
        files[0].bytes == _sources(_KOMIRA_URI, "only", "main contrib non-free", "/scratch/dir/a.gpg")
    )


# Proves entries in any order render in one order: the bytes of the names.
# Catches an order that follows the entries' order or compares names by
# anything but bytes ("a-b.gpg" sorts before "b-...").
def test_entries_render_sorted_by_file_name_whatever_their_order() raises:
    var a = repository("b")
    var b = repository("a-b")
    var want = List[String]()
    want.append("a-b-stable.sources")
    want.append("a-b-testing.sources")
    want.append("a-b.gpg")
    want.append("b-stable.sources")
    want.append("b-testing.sources")
    want.append("b.gpg")
    _assert_names(_names(render(_two(a, b), "/d", "/m")), want)
    _assert_names(_names(render(_two(b, a), "/d", "/m")), want)
    assert_true(len(render(List[Repository](), "/d", "/m")) == 0)


# Proves the digest is the SHA-256 of each file as its name, a zero byte, its
# length in eight big-endian bytes and its bytes, and does not depend on the
# entries' order. Catches a different framing, a digest of the entries instead
# of the files, and an order-dependent digest.
def test_the_digest_hashes_each_file_as_name_zero_length_bytes() raises:
    var one = repository("komira")
    var key = String("/etc/hostkeeper/repositories/komira.gpg")
    var buffer = List[UInt8]()
    _add_file(buffer, "komira-stable.sources", _sources(_KOMIRA_URI, "stable", "main", key))
    _add_file(buffer, "komira-testing.sources", _sources(_KOMIRA_URI, "testing", "main", key))
    _add_file(buffer, "komira.gpg", one.keyring.copy())
    var want = _sha256_hex(buffer)
    assert_equal(repositories_digest(_one(one)), want)
    assert_equal(len(want.as_bytes()), 64)
    var two = repository("other")
    assert_equal(repositories_digest(_two(one, two)), repositories_digest(_two(two, one)))
    assert_true(repositories_digest(_one(one)) != repositories_digest(_two(one, two)))


# Proves a change of a keyring, a uri, a suite or a component changes the
# digest, and a set of no entry has the digest of nothing. Catches a digest
# that leaves one of the four out, and an empty set hashed with a header.
def test_any_change_to_the_files_changes_the_digest() raises:
    var base = repository("komira")
    var changes = List[Repository]()
    var e = base.copy()
    e.keyring.append(0)
    changes.append(e^)
    e = base.copy()
    e.uri = "https://repo.example.com/other"
    changes.append(e^)
    e = base.copy()
    _ = e.suites.pop()
    changes.append(e^)
    e = base.copy()
    e.components.append("extra")
    changes.append(e^)
    var seen = List[String]()
    seen.append(repositories_digest(_one(base)))
    for i in range(len(changes)):
        var d = repositories_digest(_one(changes[i]))
        for j in range(len(seen)):
            assert_true(seen[j] != d, String("change ") + String(i) + " repeats a digest")
        seen.append(d)
    var nothing = _sha256_hex(List[UInt8]())
    assert_equal(nothing, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    assert_equal(repositories_digest(List[Repository]()), nothing)


# Proves the keyring's SHA-256 is lower-case hex. Catches upper-case hex and
# a digest of something other than the keyring bytes.
def test_the_keyring_sha256_is_lower_case_hex() raises:
    assert_equal(
        keyring_sha256(_bytes("abc")),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )
    assert_equal(keyring_sha256(_bytes("abc")), _sha256_hex(_bytes("abc")))
    assert_equal(
        keyring_sha256(List[UInt8]()),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
