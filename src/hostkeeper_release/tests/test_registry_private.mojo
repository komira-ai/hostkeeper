# =============================================================================
# test_registry_private.mojo -- the rules of a private repository.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/registry/private.rs: access
# "hosts" in check_repository, check_repository_set, for_host, is_private,
# mirror_uri, and the files and digest of a private entry. A refusal is checked
# by its kind constant and its full text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256
from hostkeeper_proto.release import Repository
from hostkeeper_release.registry import (
    ACCESS_HOSTS,
    ACCESS_PUBLIC,
    MAX_CREDENTIAL_PATH,
    MIRROR_DIR,
    REPOSITORIES_DIR,
    RepositoryError,
    RepositorySetError,
    check_repository,
    check_repository_set,
    for_host,
    is_private,
    mirror_uri,
)
from hostkeeper_release.registry_files import render, repositories_digest
from hostkeeper_testkit.release_registry import repository

comptime CREDENTIAL = "/etc/hostkeeper-coordinator/lab.credential"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _extend(mut out: List[UInt8], more: List[UInt8]):
    for i in range(len(more)):
        out.append(more[i])


def _strings(*texts: String) -> List[String]:
    var out = List[String]()
    for i in range(len(texts)):
        out.append(texts[i].copy())
    return out^


def _one(entry: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(entry.copy())
    return out^


def _private(name: String) raises -> Repository:
    """A valid private entry of the registry: suites testing and stable, naming
    its credential."""
    var e = repository(name)
    e.access = String(ACCESS_HOSTS)
    e.credential_file = String(CREDENTIAL)
    return e^


def _sent(name: String) raises -> Repository:
    """A valid private entry as a host is sent it: one suite, no credential."""
    var e = _private(name)
    e.credential_file = String()
    e.suites = _strings("stable")
    return e^


def _with_credential(path: String) raises -> Repository:
    var e = _private("lab")
    e.credential_file = path.copy()
    return e^


def _with_access(entry: Repository, access: String) -> Repository:
    var e = entry.copy()
    e.access = access.copy()
    return e^


def _same(a: Repository, b: Repository) -> Bool:
    return (
        a.name == b.name
        and a.kind == b.kind
        and a.uri == b.uri
        and a.suites == b.suites
        and a.components == b.components
        and a.fingerprints == b.fingerprints
        and a.keyring == b.keyring
        and a.access == b.access
        and a.credential_file == b.credential_file
        and a.descriptor == b.descriptor
        and a.base_uri == b.base_uri
    )


def _refused(entry: Repository) raises -> RepositoryError:
    var caught = Optional[RepositoryError]()
    try:
        check_repository(entry)
    except e:
        caught = Optional[RepositoryError](e)
    if not caught:
        raise Error(String("accepted: ") + entry.name)
    return caught.take()


def _is(error: RepositoryError, kind: Int, text: String, label: String = "") raises:
    assert_equal(error.kind, kind, msg=label)
    assert_equal(String(error), text, msg=label)


def _set_refused(entries: List[Repository]) raises -> RepositorySetError:
    var caught = Optional[RepositorySetError]()
    try:
        check_repository_set(entries)
    except e:
        caught = Optional[RepositorySetError](e)
    if not caught:
        raise Error("a set that was accepted")
    return caught.take()


def _set_entry_is(
    error: RepositorySetError,
    name: String,
    kind: Int,
    inner_text: String,
) raises:
    """The set refused entry `name`, for the entry error `kind` and `inner_text`."""
    assert_equal(error.kind, RepositorySetError.ENTRY)
    assert_equal(error.name, name)
    assert_equal(error.entry.value().kind, kind)
    assert_equal(String(error.entry.value()), inner_text)
    assert_equal(
        String(error), String("repository \"") + name + "\": " + inner_text
    )


# Proves the constants and the two small helpers: the names of the two accesses,
# the longest credential path, which entry is private, and the mirror URI of a
# name. Catches a changed access spelling, a public entry taken for private, and
# a mirror URI without the `file:` scheme.
def test_the_accesses_and_the_mirror_uri() raises:
    assert_equal(String(ACCESS_PUBLIC), "public")
    assert_equal(String(ACCESS_HOSTS), "hosts")
    assert_equal(MAX_CREDENTIAL_PATH, 4096)
    assert_equal(String(MIRROR_DIR), "/var/lib/hostkeeper/mirror")
    assert_true(is_private(_private("lab")))
    assert_false(is_private(repository("lab")))
    assert_false(is_private(_with_access(repository("lab"), "public")))
    assert_equal(mirror_uri("/m", "lab"), "file:/m/lab")
    assert_equal(
        mirror_uri(String(MIRROR_DIR), "lab"),
        "file:/var/lib/hostkeeper/mirror/lab",
    )


# Proves the registry accepts an empty and a "public" access without a
# credential, and a private entry naming a good credential path. Catches a
# public entry refused for its access.
def test_check_accepts_public_and_private_entries() raises:
    check_repository(repository("a"))
    check_repository(_with_access(repository("a"), "public"))
    check_repository(_private("a"))


# Proves an access that is not empty, "public" or "hosts" is refused, whatever
# else the entry holds, and the text names the value. Catches another case or a
# trailing space taken for an access.
def test_check_refuses_an_unknown_access() raises:
    var accesses = _strings("Hosts", "private", "hosts ", "PUBLIC")
    for i in range(len(accesses)):
        _is(
            _refused(_with_access(_private("a"), accesses[i])),
            RepositoryError.ACCESS,
            String('the access "') + accesses[i] + '" is not "public" or "hosts"',
        )
    _is(
        RepositoryError.access("private"),
        RepositoryError.ACCESS,
        'the access "private" is not "public" or "hosts"',
    )


# Proves a private entry without a credential file is refused, and the text says
# so. Catches a private entry no host could be given a mirror of.
def test_check_refuses_a_private_entry_without_a_credential() raises:
    var bad = _private("a")
    bad.credential_file = String()
    var text = 'a private repository (access "hosts") names no credential_file'
    _is(_refused(bad), RepositoryError.CREDENTIAL_ABSENT, text)
    _is(RepositoryError.credential_absent(), RepositoryError.CREDENTIAL_ABSENT, text)


# Proves a public entry (access empty or "public") that names a credential file
# is refused. Catches a credential path kept on an entry that is sent to every
# host.
def test_check_refuses_a_public_entry_with_a_credential() raises:
    var accesses = _strings("", "public")
    var text = 'a public repository names a credential_file: only access "hosts" takes one'
    for i in range(len(accesses)):
        var bad = _with_access(repository("a"), accesses[i])
        bad.credential_file = String(CREDENTIAL)
        _is(_refused(bad), RepositoryError.CREDENTIAL_PUBLIC, text)
    _is(RepositoryError.credential_public(), RepositoryError.CREDENTIAL_PUBLIC, text)


# Proves each way a credential path can be malformed is refused: relative, `/`
# alone, an empty component, `.`, `..`, a control character, and 4097 bytes.
# Catches a path that escapes its directory or holds a control character taken.
def test_check_refuses_a_bad_credential_path() raises:
    var long = String("/") + _repeat("a", MAX_CREDENTIAL_PATH)
    assert_equal(len(long.as_bytes()), MAX_CREDENTIAL_PATH + 1)
    var paths = _strings(
        "etc/cred",
        "cred",
        "/",
        "/etc//cred",
        "/etc/cred/",
        "/etc/./cred",
        "/etc/../cred",
        "/etc/cred/..",
        "/etc/.",
        "/etc/cr\ned",
        String("/etc/cr") + chr(0x7F) + "ed",
        String("/etc/cr") + chr(0) + "ed",
        long,
    )
    # The path as the text shows it: a control character is escaped.
    var shown = _strings(
        "etc/cred",
        "cred",
        "/",
        "/etc//cred",
        "/etc/cred/",
        "/etc/./cred",
        "/etc/../cred",
        "/etc/cred/..",
        "/etc/.",
        "/etc/cr\\ned",
        "/etc/cr\\u{7f}ed",
        "/etc/cr\\0ed",
        long,
    )
    for i in range(len(paths)):
        _is(
            _refused(_with_credential(paths[i])),
            RepositoryError.CREDENTIAL_PATH,
            String('the credential_file "')
            + shown[i]
            + '" is not an absolute path of at most 4096 bytes '
            + "with no control character and no empty, . or .. component",
            String(i),
        )


# Proves the longest path is accepted (exactly 4096 bytes), as are dotted names
# that are not the `.` or `..` component. Catches a limit one byte short, and a
# dotted file name taken for a dot component.
def test_check_accepts_a_credential_path_of_exactly_the_limit() raises:
    var longest = String("/") + _repeat("a", MAX_CREDENTIAL_PATH - 1)
    assert_equal(len(longest.as_bytes()), MAX_CREDENTIAL_PATH)
    check_repository(_with_credential(longest))
    check_repository(_with_credential("/etc/.cred/..cred/a.b"))


# Proves the text of a bad path names it and the rule, with a control character
# escaped. Catches a message that prints a raw newline.
def test_the_text_of_a_bad_credential_path() raises:
    _is(
        RepositoryError.credential_path("a\nb"),
        RepositoryError.CREDENTIAL_PATH,
        'the credential_file "a\\nb" is not an absolute path of at most 4096 bytes '
        + "with no control character and no empty, . or .. component",
    )


# Proves the access rules come after the earlier fields: an entry with a bad name
# and a bad access is refused for its name. Catches a check order that names the
# access first.
def test_the_access_is_judged_after_the_earlier_fields() raises:
    var bad = _with_access(repository("Bad Name"), "x")
    _is(
        _refused(bad),
        RepositoryError.NAME,
        'the name "Bad Name" is not 1 to 32 bytes of [a-z0-9-]',
    )


# Proves a host's set refuses an entry naming a credential file, public or
# private. Catches a credential path sent to a host.
def test_check_set_refuses_a_credential_file() raises:
    var public_with_credential = repository("a")
    public_with_credential.credential_file = String(CREDENTIAL)
    var bads = List[Repository]()
    bads.append(_private("a"))
    bads.append(public_with_credential^)
    for i in range(len(bads)):
        _set_entry_is(
            _set_refused(_one(bads[i])),
            "a",
            RepositoryError.CREDENTIAL_SENT,
            "an entry a host is sent names a credential_file",
        )
    _is(
        RepositoryError.credential_sent(),
        RepositoryError.CREDENTIAL_SENT,
        "an entry a host is sent names a credential_file",
    )


# Proves a private entry of a host's set has exactly one suite: two are refused,
# none is refused by the suite count rule that comes first, and one is accepted
# without a credential. Catches a host sent every suite of a private entry.
def test_check_set_wants_one_suite_of_a_private_entry() raises:
    var two = _sent("a")
    two.suites = _strings("testing", "stable")
    _set_entry_is(
        _set_refused(_one(two)),
        "a",
        RepositoryError.PRIVATE_SUITES,
        "a private entry a host is sent has 2 suites, not 1",
    )
    var none = _sent("a")
    none.suites.clear()
    _set_entry_is(
        _set_refused(_one(none)),
        "a",
        RepositoryError.SUITE_COUNT,
        "0 suites, not 1 to 8",
    )
    check_repository_set(_one(_sent("a")))
    _is(
        RepositoryError.private_suites(2),
        RepositoryError.PRIVATE_SUITES,
        "a private entry a host is sent has 2 suites, not 1",
    )
    _is(
        RepositoryError.private_suites(0),
        RepositoryError.PRIVATE_SUITES,
        "a private entry a host is sent has 0 suites, not 1",
    )


# Proves a public entry with several suites and no credential is still valid in
# a host's set, and an unknown access is refused there too. Catches the private
# rules applied to a public entry, and the access rule dropped from sets.
def test_check_set_keeps_the_public_and_access_rules() raises:
    check_repository_set(_one(repository("a")))
    _set_entry_is(
        _set_refused(_one(_with_access(_sent("a"), "x"))),
        "a",
        RepositoryError.ACCESS,
        'the access "x" is not "public" or "hosts"',
    )


# Proves a public entry is sent as it is with its credential cleared and every
# suite kept, whatever group the host is in. Catches a public entry cut to one
# suite, a public entry withheld from a group, and a stray credential path sent.
def test_for_host_sends_a_public_entry_whole() raises:
    var plain = repository("a")
    var got = for_host(plain, "web")
    assert_true(Bool(got))
    assert_true(_same(got.value(), plain))
    var in_testing = for_host(plain, "testing")
    assert_true(Bool(in_testing))
    assert_true(_same(in_testing.value(), plain))
    var explicit = _with_access(repository("a"), "public")
    var sent_explicit = for_host(explicit, "web")
    assert_true(Bool(sent_explicit))
    assert_true(_same(sent_explicit.value(), explicit))
    var stray = repository("a")
    stray.credential_file = String(CREDENTIAL)
    var cleared = for_host(stray, "web")
    assert_true(Bool(cleared))
    assert_true(_same(cleared.value(), repository("a")))
    assert_equal(len(cleared.value().suites), 2)
    assert_equal(cleared.value().suites[0], "testing")
    assert_equal(cleared.value().suites[1], "stable")


# Proves a private entry is sent to a host whose group is one of its suites, with
# that group as the one suite and no credential file, and to a host of another
# group not at all. Catches a private entry sent to every host, the wrong suite
# kept, and a credential path sent.
def test_for_host_sends_a_private_entry_to_the_listed_group_only() raises:
    var registry = _private("lab")
    var got = for_host(registry, "stable")
    assert_true(Bool(got))
    assert_true(_same(got.value(), _sent("lab")))
    assert_equal(len(got.value().suites), 1)
    assert_equal(got.value().suites[0], "stable")
    assert_equal(got.value().credential_file, "")
    assert_equal(got.value().access, "hosts")
    check_repository_set(_one(got.value()))
    var first = for_host(registry, "testing")
    assert_true(Bool(first))
    assert_equal(len(first.value().suites), 1)
    assert_equal(first.value().suites[0], "testing")
    assert_false(Bool(for_host(registry, "web")))
    assert_false(Bool(for_host(registry, "")))


def _mirrored(uri: String, suite: String) -> List[UInt8]:
    return _bytes(
        String("Types: deb\nURIs: ")
        + uri
        + "\nSuites: "
        + suite
        + "\nComponents: main\n"
        + "Signed-By: /etc/hostkeeper/repositories/lab.gpg\n"
    )


# Proves a private entry renders its URIs as `file:<mirror>/<name>`, byte for
# byte, with the rest of the file as for a public entry, and a public entry keeps
# its own URI. Catches a private entry that still points at the remote URI, and a
# changed file layout.
def test_render_writes_a_private_entry_at_its_mirror() raises:
    var files = render(_one(_sent("lab")), String(REPOSITORIES_DIR), "/scratch/mirror")
    assert_equal(len(files), 2)
    assert_equal(files[0].name, "lab-stable.sources")
    assert_equal(files[1].name, "lab.gpg")
    assert_true(files[0].bytes == _mirrored("file:/scratch/mirror/lab", "stable"))
    assert_true(
        files[0].bytes
        == _bytes(
            String("Types: deb\nURIs: file:/scratch/mirror/lab\nSuites: stable\n")
            + "Components: main\n"
            + "Signed-By: /etc/hostkeeper/repositories/lab.gpg\n"
        )
    )
    var public = repository("lab")
    public.suites = _strings("stable")
    var public_files = render(_one(public), String(REPOSITORIES_DIR), "/scratch/mirror")
    assert_true(
        public_files[0].bytes
        == _mirrored("https://repo.example.com/debian", "stable")
    )


def _be8(n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for shift in range(7, -1, -1):
        out.append(UInt8((n >> (8 * shift)) & 0xFF))
    return out^


# Proves the digest of a private entry is the SHA-256 over its files rendered at
# the production directories (names, zero byte, eight-byte length, bytes), and
# differs from the digest of the same entry public. Catches a digest that leaves
# out the access, the mirror path or the file framing.
def test_the_digest_of_a_private_entry_is_over_its_mirror_files() raises:
    var entry = _sent("lab")
    var uri = String("file:") + String(MIRROR_DIR) + "/lab"
    var names = _strings("lab-stable.sources", "lab.gpg")
    var contents = List[List[UInt8]]()
    contents.append(_mirrored(uri, "stable"))
    contents.append(entry.keyring.copy())
    var framed = List[UInt8]()
    for i in range(len(names)):
        _extend(framed, _bytes(names[i]))
        framed.append(0)
        _extend(framed, _be8(len(contents[i])))
        _extend(framed, contents[i])
    var want = hex_lower_array_32(sha256(framed))
    assert_equal(repositories_digest(_one(entry)), want)
    var public = entry.copy()
    public.access = String()
    assert_true(repositories_digest(_one(public)) != want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
