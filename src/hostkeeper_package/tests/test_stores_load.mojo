# =============================================================================
# test_stores_load.mojo -- stores.toml: what a good file gives, the URL of a blob in each kind, no file, the implicit
# store of the coordinator, and the refusals of the file itself.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-package/src/stores_tests.rs (the second half, the rules a store breaks and
# its credential, is test_stores_rules.mojo). Ported here, with the same names: no_file_gives_no_store,
# a_good_file_gives_its_stores_in_order_and_their_urls, credentials_never_appear_in_debug_output (`Store` and `Stores`
# write `Secret(<redacted>)` where Rust's `Debug` does), an_empty_file_defines_no_store,
# text_that_is_not_a_stores_file_is_a_syntax_error (the text of a syntax error is komira `toml`'s, so only the kind is
# asserted, but for the text of a file that is not UTF-8, which is the package's own),
# a_stores_file_that_is_unsafe_or_unreadable_is_refused, error_messages_name_the_store_the_rule_and_the_file,
# the_coordinator_store_is_there_with_and_without_a_stores_file and a_files_own_store_named_coordinator_is_kept_and_found_first.
#
# New in the Mojo port: the limits of the module (`MAX_STORES_BYTES` and the rest) and a file that holds only a comment.
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import bytes_of
from hostkeeper_package.stores import (
    COORDINATOR_STORE,
    MAX_CREDENTIAL_BYTES,
    MAX_REDIRECTS,
    MAX_STORES_BYTES,
    OCI_REDIRECTS,
    FileFault,
    Kind,
    Rule,
    Store,
    Stores,
    StoresError,
    load,
    parse,
)
from hostkeeper_package._sys import chmod, join, lstat, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

comptime DIGEST = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _me(dir: String) raises -> UInt32:
    """The user that owns the scratch directories the tests make."""
    return lstat(dir).value().uid


def _put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    """Writes `bytes` to `dir/name` with `mode`; the path."""
    write_atomic(dir, name, Span(bytes))
    var path = join(dir, name)
    chmod(path, mode)
    return path^


def _put_text(dir: String, name: String, text: String, mode: Int) raises -> String:
    return _put(dir, name, bytes_of(text), mode)


def _load_text(dir: String, text: String) raises -> Stores:
    """Loads `text` as the stores file of the directory `dir`, as its owner."""
    var path = _put_text(dir, "stores.toml", text, 0o644)
    return load(path, _me(dir))


def _refusal(dir: String, text: String) raises -> StoresError:
    """What loading `text` is refused with; raises when it loads."""
    var path = _put_text(dir, "stores.toml", text, 0o644)
    var owner = _me(dir)
    try:
        _ = load(path, owner)
    except e:
        return e.copy()
    raise Error("taken: the stores file was loaded: " + text)


def _file_refusal(path: String, owner: UInt32) raises -> StoresError:
    """What loading the file `path` as `owner`'s is refused with; raises when it loads."""
    try:
        _ = load(path, owner)
    except e:
        return e.copy()
    raise Error("taken: the stores file was loaded: " + path)


def _https(extra: String) -> String:
    """The store text of a valid `https` store named `a`, with `extra` lines after it."""
    return String('[[store]]\nname = "a"\nkind = "https"\nbase = "https://a.example/"\n') + extra + "\n"


def _names(stores: List[Store]) -> List[String]:
    var out = List[String]()
    for i in range(len(stores)):
        out.append(stores[i].name())
    return out^


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves a host without a file has no store, and no store of any name. Catches a host without a file getting a store.
def test_no_file_gives_no_store() raises:
    var dir = scratch(test_tmpdir(), "stores_none")
    var stores = load(join(dir, "stores.toml"), 0)
    assert_equal(len(stores.all()), 0)
    assert_false(Bool(stores.get("channel")))
    assert_equal(len(stores.mirrors()), 0)
    var by_default = Stores()
    assert_equal(len(by_default.all()), 0)
    assert_true(Bool(by_default.get(COORDINATOR_STORE)))


# Proves two stores keep file order, the https one defaults to no redirect and no credential, the oci one to 3 redirects,
# a mirror is found by `mirrors`, a lookup by name finds one store, and each kind makes its URL. Catches a stores file read
# wrongly.
def test_a_good_file_gives_its_stores_in_order_and_their_urls() raises:
    var dir = scratch(test_tmpdir(), "stores_good")
    _ = _put_text(dir, "lan.basic", "user:secret\n", 0o600)
    _ = _put_text(dir, "gh.token", "tok-123", 0o600)
    var text = (
        String('[[store]]\nname = "github"\nkind = "https"\nbase = "https://GitHub.com/"\nredirects = 5\n')
        + 'bearer_file = "' + dir + '/gh.token"\n'
        + '[[store]]\nname = "lan"\nkind = "oci"\nbase = "https://mirror.example:443/pre/"\nmirror = true\n'
        + 'repository = "releases"\nbasic_auth_file = "' + dir + '/lan.basic"\n'
        + '[[store]]\nname = "plain"\nkind = "https"\nbase = "https://plain.example/"\n'
        + '[[store]]\nname = "reg"\nkind = "oci"\nbase = "https://reg.example/"\n'
    )
    var stores = _load_text(dir, text)
    var expected = List[String]()
    expected.append("github")
    expected.append("lan")
    expected.append("plain")
    expected.append("reg")
    _same(_names(stores.all()), expected)
    var mirrors = List[String]()
    mirrors.append("lan")
    _same(_names(stores.mirrors()), mirrors)
    assert_false(Bool(stores.get("nope")))

    var github = stores.get("github").value().copy()
    assert_true(github.kind() == Kind.HTTPS)
    assert_equal(github.redirects(), UInt32(5))
    assert_equal(github.origin(), "https://github.com:443")
    assert_equal(github.base(), "https://GitHub.com/")
    assert_equal(github.authorization().value(), "Bearer tok-123")
    assert_equal(
        github.blob_url("o/r/releases/download/v1/a.tar.zst", DIGEST).as_str(),
        "https://GitHub.com/o/r/releases/download/v1/a.tar.zst",
    )
    assert_false(Bool(github.mirror_url(DIGEST)))
    assert_false(github.is_mirror())
    assert_false(Bool(github.repository()))

    var lan = stores.get("lan").value().copy()
    assert_true(lan.kind() == Kind.OCI)
    assert_equal(lan.redirects(), OCI_REDIRECTS)
    assert_true(lan.is_mirror())
    assert_equal(lan.repository().value(), "releases")
    assert_equal(lan.authorization().value(), "Basic dXNlcjpzZWNyZXQ=")
    assert_equal(
        lan.mirror_url(DIGEST).value().as_str(),
        "https://mirror.example:443/pre/v2/releases/blobs/sha256:" + DIGEST,
    )
    assert_equal(
        lan.blob_url("team/app", DIGEST).as_str(),
        "https://mirror.example:443/pre/v2/team/app/blobs/sha256:" + DIGEST,
    )

    var plain = stores.get("plain").value().copy()
    assert_equal(plain.redirects(), UInt32(0))
    assert_false(Bool(plain.authorization()))
    var reg = stores.get("reg").value().copy()
    assert_false(Bool(reg.mirror_url(DIGEST)))
    assert_equal(reg.redirects(), OCI_REDIRECTS)


# Proves neither the secret nor the header built from it appears in the written form of a store or of the stores. Catches
# a credential that shows in debug output.
def test_credentials_never_appear_in_debug_output() raises:
    var dir = scratch(test_tmpdir(), "stores_debug")
    _ = _put_text(dir, "lan.basic", "user:hunter2\n", 0o600)
    var text = (
        String('[[store]]\nname = "lan"\nkind = "https"\nbase = "https://lan.example/"\n')
        + 'basic_auth_file = "' + dir + '/lan.basic"\n'
    )
    var stores = _load_text(dir, text)
    var shown = String(stores) + " " + String(stores.all()[0])
    assert_true("Secret(<redacted>)" in shown, shown)
    var secrets = List[String]()
    secrets.append("hunter2")
    secrets.append("dXNlcjpodW50ZXIy")
    secrets.append("Basic")
    for i in range(len(secrets)):
        assert_false(secrets[i] in shown, shown)


# Proves an empty file defines no store, and so does one of a comment. Catches an empty file being refused or giving a
# store of its own.
def test_an_empty_file_defines_no_store() raises:
    var dir = scratch(test_tmpdir(), "stores_empty")
    assert_equal(len(_load_text(dir, "").all()), 0)
    assert_equal(len(_load_text(dir, "# no store here\n").all()), 0)


# Proves text that is not TOML, a key no store has, a key of the wrong type, a missing key, a negative count and bytes that
# are not text are all `Syntax`, and the text of bytes that are not text is "not UTF-8 text". Catches a file that is not a
# stores file being read as one.
def test_text_that_is_not_a_stores_file_is_a_syntax_error() raises:
    var cases = List[String]()
    cases.append("this = = that")
    cases.append(_https('colour = "red"'))
    cases.append("stores = 3\n")
    cases.append("[[store]]\nname = 3\n")
    cases.append('[[store]]\nname = "a"\nbase = "https://a.example/"\n')
    cases.append(_https("redirects = -1"))
    for i in range(len(cases)):
        var dir = scratch(test_tmpdir(), "stores_syntax_" + String(i))
        var refusal = _refusal(dir, cases[i])
        assert_true(refusal.kind == StoresError.SYNTAX, cases[i])

    var dir = scratch(test_tmpdir(), "stores_binary")
    var binary = List[UInt8]()
    binary.append(0xFF)
    binary.append(0xFE)
    binary.append(UInt8(ord("\n")))
    var path = _put(dir, "stores.toml", binary, 0o644)
    var refusal = _file_refusal(path, _me(dir))
    assert_true(refusal == StoresError.syntax("not UTF-8 text"))
    assert_equal(String(refusal), "stores.toml is not a valid stores file: not UTF-8 text")

    var parsed = List[UInt8]()
    parsed.append(0xC0)
    var direct: Optional[StoresError] = None
    try:
        _ = parse(parsed, 0)
    except e:
        direct = e.copy()
    assert_true(direct.value() == StoresError.syntax("not UTF-8 text"))


# Proves a stores file is not trusted when it should not be: a link, a directory, a file group- or other-writable, another
# owner's, over 64 KiB, or under a path that is not a directory is refused with its path; a file that only others can read
# is fine. Catches a stores file trusted by its name alone.
def test_a_stores_file_that_is_unsafe_or_unreadable_is_refused() raises:
    var dir = scratch(test_tmpdir(), "stores_file")
    var owner = _me(dir)
    var body = bytes_of(_https(""))
    var real = _put(dir, "real.toml", body, 0o644)
    symlink(real, join(dir, "link.toml"))
    mkdir(join(dir, "dir.toml"))
    _ = _put(dir, "group.toml", body, 0o664)
    _ = _put(dir, "other.toml", body, 0o646)
    _ = _put(dir, "tight.toml", body, 0o600)
    _ = _put(dir, "big.toml", bytes_of(String("#") * 65537), 0o644)
    _ = _put_text(dir, "plain", "x", 0o644)

    assert_true(_file_refusal(join(dir, "link.toml"), owner) == StoresError.file(join(dir, "link.toml"), FileFault.link()))
    assert_true(
        _file_refusal(join(dir, "dir.toml"), owner) == StoresError.file(join(dir, "dir.toml"), FileFault.not_regular())
    )
    assert_true(
        _file_refusal(join(dir, "group.toml"), owner)
        == StoresError.file(join(dir, "group.toml"), FileFault.writable_by_others(0o664))
    )
    assert_true(
        _file_refusal(join(dir, "other.toml"), owner)
        == StoresError.file(join(dir, "other.toml"), FileFault.writable_by_others(0o646))
    )
    assert_true(
        _file_refusal(join(dir, "real.toml"), owner + 1)
        == StoresError.file(join(dir, "real.toml"), FileFault.wrong_owner(owner, owner + 1))
    )
    assert_true(
        _file_refusal(join(dir, "big.toml"), owner)
        == StoresError.file(join(dir, "big.toml"), FileFault.too_large(MAX_STORES_BYTES))
    )
    var under = _file_refusal(join(dir, "plain/stores.toml"), owner)
    assert_true(under.kind == StoresError.FILE)
    assert_true(under.fault.kind == FileFault.UNREADABLE)
    assert_equal(under.path, join(dir, "plain/stores.toml"))
    assert_equal(len(load(join(dir, "real.toml"), owner).all()), 1)
    assert_equal(len(load(join(dir, "tight.toml"), owner).all()), 1)


# Proves the full text of one error of each shape: it names the store, the rule and the file, and carries no secret.
# Catches an error message that hides which store broke which rule.
def test_error_messages_name_the_store_the_rule_and_the_file() raises:
    var store = StoresError.store("lan", Rule.unknown_kind("ftp"))
    assert_equal(String(store), 'store "lan": its kind "ftp" is not https or oci')
    var credential = StoresError.store(
        "lan",
        Rule.credential("/etc/hostkeeper/stores/lan.basic", FileFault.not_private(0o644)),
    )
    assert_equal(
        String(credential),
        'store "lan": its credential file /etc/hostkeeper/stores/lan.basic: has mode 0644, not 0600',
    )
    var file = StoresError.file("/etc/hostkeeper/stores.toml", FileFault.writable_by_others(0o666))
    assert_equal(
        String(file),
        "/etc/hostkeeper/stores.toml: the file has mode 0666, which group or others can write",
    )
    assert_equal(String(StoresError.syntax("bad")), "stores.toml is not a valid stores file: bad")


# Proves every host has the `coordinator` store, with or without a stores file, and a file does not list it among the
# stores it defines: its blob URL is `/` and the locator, it has no credential, no redirect and no mirror. Catches a host
# without the store, a file that has to define it, and a URL with a base.
def test_the_coordinator_store_is_there_with_and_without_a_stores_file() raises:
    var dir = scratch(test_tmpdir(), "stores_coordinator")
    var none = load(join(dir, "stores.toml"), 0)
    var file = _load_text(dir, _https(""))
    var both = List[Stores]()
    both.append(none^)
    both.append(file.copy())
    for i in range(len(both)):
        var store = both[i].get(COORDINATOR_STORE).value().copy()
        assert_equal(store.name(), "coordinator")
        assert_true(store.kind() == Kind.COORDINATOR)
        assert_equal(store.redirects(), UInt32(0))
        assert_false(store.is_mirror())
        assert_false(Bool(store.authorization()))
        assert_false(Bool(store.repository()))
        assert_false(Bool(store.mirror_url(DIGEST)))
        assert_equal(
            store.blob_url("repositories/acme/pool/g/a.pkg", DIGEST).as_str(),
            "/repositories/acme/pool/g/a.pkg",
        )
        for j in range(len(both[i].all())):
            assert_true(both[i].all()[j].name() != COORDINATOR_STORE)
    assert_equal(len(file.all()), 1)


# Proves a stores file of the release before may name a store `coordinator`: it still loads, and that store, not the
# implicit one, is the one its name finds, so the host fetches from it as before. Catches a file the previous release read
# being refused, and a file's store shadowed.
def test_a_files_own_store_named_coordinator_is_kept_and_found_first() raises:
    var dir = scratch(test_tmpdir(), "stores_coordinator_named")
    var text = '[[store]]\nname = "coordinator"\nkind = "https"\nbase = "https://a.example/"\n'
    var stores = _load_text(dir, text)
    var store = stores.get(COORDINATOR_STORE).value().copy()
    assert_true(store.kind() == Kind.HTTPS)
    assert_equal(store.blob_url("a/b.pkg", DIGEST).as_str(), "https://a.example/a/b.pkg")
    assert_equal(len(stores.all()), 1)


# Proves the limits of the module are the design's: 64 KiB of stores file, 4 KiB of credential, 5 redirects of an https
# store, 3 of an oci store, and the implicit store's name. Catches a limit changed by accident.
def test_the_limits_of_the_module() raises:
    assert_equal(MAX_STORES_BYTES, UInt64(65536))
    assert_equal(MAX_CREDENTIAL_BYTES, UInt64(4096))
    assert_equal(MAX_REDIRECTS, UInt32(5))
    assert_equal(OCI_REDIRECTS, UInt32(3))
    assert_equal(COORDINATOR_STORE, "coordinator")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
