# =============================================================================
# test_registry_descriptor.mojo -- the descriptor and base URI of an entry.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/registry/descriptor.rs: the
# `descriptor` and `base_uri` of a `Repository` are set together, agree with the
# entry's other fields and are never sent to a host.
# =============================================================================

from hostkeeper_proto.release import Repository
from hostkeeper_release import (
    ACCESS_HOSTS,
    DescriptorError,
    MIRROR_DIR,
    REPOSITORIES_DIR,
    RepositoryError,
    check_repository,
    check_repository_set,
    for_host,
    render,
    repositories_digest,
)
from hostkeeper_testkit.release_registry import REAL_PRIMARY, REAL_SUBKEY, repository
from std.testing import TestSuite, assert_equal, assert_true


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _one_text(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _two_text(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _one(entry: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(entry.copy())
    return out^


def _text() -> String:
    """The descriptor text of the entry `_added` makes."""
    return (
        String('{"version":1,"channels":["testing","stable"],')
        + '"key":{"keyring":"debian/key.gpg","fingerprints":["'
        + REAL_PRIMARY
        + '"]},"formats":{"apt":{"path":"debian","components":["main"]}}}'
    )


def _added() raises -> Repository:
    """An entry as `Add` makes it: the base `https://repo.example.com`, apt under `debian`."""
    var e = repository("komira")
    e.uri = "https://repo.example.com/debian"
    e.base_uri = "https://repo.example.com"
    e.descriptor = _bytes(_text())
    return e^


def _refusal(entry: Repository) raises -> RepositoryError:
    """The error `entry` is refused with; raises when it passes."""
    var caught = Optional[RepositoryError]()
    try:
        check_repository(entry)
    except e:
        caught = Optional[RepositoryError](e)
    if not caught:
        raise Error("the entry was not refused")
    return caught.take()


def _expect(entry: Repository, kind: Int, text: String) raises:
    var e = _refusal(entry)
    assert_equal(e.kind, kind)
    assert_equal(String(e), text)


def _same(a: Repository, b: Repository) raises:
    assert_equal(a.name, b.name)
    assert_equal(a.kind, b.kind)
    assert_equal(a.uri, b.uri)
    assert_true(a.suites == b.suites)
    assert_true(a.components == b.components)
    assert_true(a.fingerprints == b.fingerprints)
    assert_true(a.keyring == b.keyring)
    assert_equal(a.access, b.access)
    assert_equal(a.credential_file, b.credential_file)
    assert_true(a.descriptor == b.descriptor)
    assert_equal(a.base_uri, b.base_uri)


def _without_descriptor() raises -> Repository:
    var e = _added()
    e.descriptor = List[UInt8]()
    e.base_uri = String()
    return e^


# Proves an entry added from a descriptor passes, and a descriptor that names a
# fingerprint the entry lists among others (the subkey too) passes. Catches an
# agreement check that refuses an entry listing more fingerprints than the
# descriptor.
def test_an_entry_that_agrees_with_its_descriptor_passes() raises:
    check_repository(_added())
    var both = _added()
    both.fingerprints = _two_text(REAL_PRIMARY, REAL_SUBKEY)
    check_repository(both)


# Proves the two fields are set together: one without the other is refused by
# its own message. Catches a base URI accepted with no descriptor, and the
# reverse.
def test_the_descriptor_and_the_base_uri_are_set_together() raises:
    var no_descriptor = _added()
    no_descriptor.descriptor = List[UInt8]()
    _expect(
        no_descriptor,
        RepositoryError.BASE_WITHOUT_DESCRIPTOR,
        "the entry names a base_uri and no descriptor",
    )
    var no_base = _added()
    no_base.base_uri = String()
    _expect(
        no_base,
        RepositoryError.DESCRIPTOR_WITHOUT_BASE,
        "the entry holds a descriptor and names no base_uri",
    )
    assert_equal(
        String(RepositoryError.base_without_descriptor()),
        "the entry names a base_uri and no descriptor",
    )
    assert_equal(
        String(RepositoryError.descriptor_without_base()),
        "the entry holds a descriptor and names no base_uri",
    )


# Proves the base URI is judged: a trailing `/`, `http://`, and over 512 bytes
# are refused. Catches a base URI that skips the https rule, the trailing slash
# rule or the length bound.
def test_the_base_uri_is_an_https_uri_with_no_trailing_slash() raises:
    var bases = List[String]()
    bases.append("https://repo.example.com/")
    bases.append("http://repo.example.com")
    bases.append(String("https://repo.example.com/") + _repeat("a", 512))
    for i in range(len(bases)):
        var e = _added()
        e.base_uri = bases[i]
        _expect(
            e,
            RepositoryError.BASE_URI,
            String("the base_uri \"")
            + bases[i]
            + "\" is not https://, a host, an optional :port and an optional path, with no trailing /",
        )


# Proves a descriptor that is no descriptor is refused, naming the rule it
# breaks. Catches a descriptor error lost or reworded on its way into the
# entry's error.
def test_a_broken_descriptor_is_refused_naming_its_rule() raises:
    var e = _added()
    e.descriptor = _bytes("{}")
    var refused = _refusal(e)
    assert_equal(refused.kind, RepositoryError.DESCRIPTOR)
    assert_true(Bool(refused.descriptor))
    assert_equal(refused.descriptor.value().kind, DescriptorError.VERSION)
    assert_equal(
        String(refused),
        "the descriptor is not valid: the descriptor's version is missing or not a whole number from 1",
    )


# Proves each field the descriptor decides must be the descriptor's: the apt
# root, the suites (a public repository's), the components, and the
# fingerprints it claims. Catches a field left out of the agreement check.
def test_the_entry_must_agree_with_its_descriptor() raises:
    var fields = List[String]()
    var entries = List[Repository]()
    fields.append("uri")
    var e = _added()
    e.uri = "https://repo.example.com/other"
    entries.append(e^)
    fields.append("suites")
    e = _added()
    e.suites = _one_text("testing")
    entries.append(e^)
    fields.append("components")
    e = _added()
    e.components = _two_text("main", "extra")
    entries.append(e^)
    fields.append("fingerprints")
    e = _added()
    e.fingerprints = _one_text(REAL_SUBKEY)
    entries.append(e^)
    for i in range(len(fields)):
        _expect(
            entries[i],
            RepositoryError.DESCRIPTOR_DISAGREES,
            String("the ") + fields[i] + " of the entry is not the descriptor's",
        )
    assert_equal(
        String(RepositoryError.descriptor_disagrees("uri")),
        "the uri of the entry is not the descriptor's",
    )


# Proves a private repository's suites are host groups', so they need not be
# the descriptor's channels. Catches the suites rule applied to a private entry.
def test_a_private_repository_takes_host_groups_as_its_suites() raises:
    var hosts_entry = _added()
    hosts_entry.access = String(ACCESS_HOSTS)
    hosts_entry.credential_file = "/etc/hostkeeper/cred"
    hosts_entry.suites = _one_text("web")
    check_repository(hosts_entry)


# Proves a host is never sent the descriptor or the base URI: `for_host` clears
# both, and the entry it makes is judged by the host's rules whatever the
# registry holds. Catches a descriptor or base URI leaking to a host.
def test_a_host_is_sent_neither_the_descriptor_nor_the_base_uri() raises:
    var made = for_host(_added(), "web")
    assert_true(Bool(made))
    var sent = made.take()
    assert_true(len(sent.descriptor) == 0)
    assert_equal(len(sent.base_uri.as_bytes()), 0)
    check_repository_set(_one(sent))
    _same(sent, _without_descriptor())


# Proves the descriptor does not change what a host holds: the rendered files
# and the digest of an entry holding a descriptor are those of the same entry
# put without one. Catches a descriptor or base URI folded into the host's
# files or their digest.
def test_the_descriptor_changes_neither_the_rendered_files_nor_the_digest() raises:
    var without = _without_descriptor()
    assert_equal(repositories_digest(_one(_added())), repositories_digest(_one(without)))
    var with_descriptor = render(_one(_added()), REPOSITORIES_DIR, MIRROR_DIR)
    var plain = render(_one(without), REPOSITORIES_DIR, MIRROR_DIR)
    assert_equal(len(with_descriptor), len(plain))
    for i in range(len(plain)):
        assert_equal(with_descriptor[i].name, plain[i].name)
        assert_true(with_descriptor[i].bytes == plain[i].bytes)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
