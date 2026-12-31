# =============================================================================
# test_stores_rules.mojo -- the rules a store of stores.toml breaks, and the credential files.
# =============================================================================
#
# The port of the second half of crates/hostkeeper-package/src/stores_tests.rs, with the same names:
# every_store_that_breaks_a_rule_is_refused_naming_the_store_and_the_rule,
# every_credential_file_that_breaks_a_rule_is_refused_naming_the_file_and_the_fault and
# a_credential_that_is_a_link_a_directory_relative_large_or_foreign_is_refused. The first of them is one test in Rust that
# loops over a table; here it is a test that loops over the same table, a case in a directory of its own.
#
# New in the Mojo port: the text of every `FileFault` and of every `Rule`, word for word (Rust's `thiserror` texts), the
# order the rules are checked in (the module's table), and the stores that are accepted at the edge of a rule.
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import bytes_of
from hostkeeper_package.stores import (
    MAX_CREDENTIAL_BYTES,
    FileFault,
    Rule,
    StoresError,
    Stores,
    credential_line,
    load,
)
from hostkeeper_package._sys import chmod, join, lstat, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import scratch


def _me(dir: String) raises -> UInt32:
    return lstat(dir).value().uid


def _put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    write_atomic(dir, name, Span(bytes))
    var path = join(dir, name)
    chmod(path, mode)
    return path^


def _load_text(dir: String, text: String) raises -> Stores:
    var path = _put(dir, "stores.toml", bytes_of(text), 0o644)
    return load(path, _me(dir))


def _refusal(dir: String, text: String) raises -> StoresError:
    """What loading `text` is refused with; raises when it loads."""
    var path = _put(dir, "stores.toml", bytes_of(text), 0o644)
    var owner = _me(dir)
    try:
        _ = load(path, owner)
    except e:
        return e.copy()
    raise Error("taken: the stores file was loaded: " + text)


def _refused(store: String, rule: Rule) -> StoresError:
    return StoresError.store(store, rule)


def _https(extra: String) -> String:
    """The store text of a valid `https` store named `a`, with `extra` lines after it."""
    return String('[[store]]\nname = "a"\nkind = "https"\nbase = "https://a.example/"\n') + extra + "\n"


def _oci(extra: String) -> String:
    """The store text of a valid `oci` store named `a`, with `extra` lines after it."""
    return String('[[store]]\nname = "a"\nkind = "oci"\nbase = "https://a.example/"\n') + extra + "\n"


def _store(name: String, kind: String, base: String) -> String:
    return '[[store]]\nname = "' + name + '"\nkind = "' + kind + '"\nbase = "' + base + '"\n'


def _expect(index: Int, label: String, text: String, expected: StoresError) raises:
    """Loading `text`, in a directory of its own, is refused as `expected`."""
    var dir = scratch(test_tmpdir(), "stores_rule_" + String(index))
    var refusal = _refusal(dir, text)
    assert_true(refusal == expected, label + ": " + String(refusal))


# Proves a store that breaks one rule is refused naming the store and the rule it breaks. Catches a store that breaks a
# rule being accepted, or refused for another rule or without its name.
def test_every_store_that_breaks_a_rule_is_refused_naming_the_store_and_the_rule() raises:
    var long = String("x") * 33
    _expect(0, "a name in capitals", _store("Up", "https", "https://a.example/"), _refused("Up", Rule.name()))
    _expect(1, "an empty name", _store("", "https", "https://a.example/"), _refused("", Rule.name()))
    _expect(2, "a name of 33 bytes", _store(long, "https", "https://a.example/"), _refused(long, Rule.name()))
    _expect(3, "a name with an underscore", _store("a_b", "https", "https://a.example/"), _refused("a_b", Rule.name()))
    _expect(4, "two stores of one name", _https("") + _https(""), _refused("a", Rule.duplicate_name()))
    _expect(
        5,
        "the kind of the coordinator",
        _store("a", "coordinator", "https://a.example/"),
        _refused("a", Rule.unknown_kind("coordinator")),
    )
    _expect(6, "an unknown kind", _store("a", "ftp", "https://a.example/"), _refused("a", Rule.unknown_kind("ftp")))
    _expect(7, "a base with http", _store("a", "https", "http://a.example/"), _refused("a", Rule.base()))
    _expect(8, "a base with another scheme", _store("a", "https", "ftp://a.example/"), _refused("a", Rule.base()))
    _expect(9, "a base with a user name", _store("a", "https", "https://u:p@a.example/"), _refused("a", Rule.base()))
    _expect(10, "a base with a query", _store("a", "https", "https://a.example/?x=1"), _refused("a", Rule.base()))
    _expect(11, "a base with a fragment", _store("a", "https", "https://a.example/#x"), _refused("a", Rule.base()))
    _expect(12, "a base without a closing slash", _store("a", "https", "https://a.example"), _refused("a", Rule.base()))
    _expect(13, "a base that is not a URL", _store("a", "https", "not a url/"), _refused("a", Rule.base()))
    _expect(14, "redirects over 5 on an https store", _https("redirects = 6"), _refused("a", Rule.redirects_over(6)))
    _expect(15, "redirects on an oci store", _oci("redirects = 1"), _refused("a", Rule.redirects_on_oci()))
    _expect(16, "a mirror that is an https store", _https("mirror = true"), _refused("a", Rule.mirror_on_https()))
    _expect(
        17,
        "a repository on an https store",
        _https('repository = "r"'),
        _refused("a", Rule.repository_on_https()),
    )
    _expect(
        18,
        "an oci mirror with no repository",
        _oci("mirror = true"),
        _refused("a", Rule.mirror_without_repository()),
    )
    _expect(
        19,
        "an oci repository that is not a locator",
        _oci('mirror = true\nrepository = "a//b"'),
        _refused("a", Rule.repository()),
    )
    _expect(
        20,
        "both credential keys",
        _https('basic_auth_file = "/x"\nbearer_file = "/y"'),
        _refused("a", Rule.two_credentials()),
    )


# Proves the rules are checked in the order of the module's table, so a store that breaks several is always refused for
# the same one: the name before the others, a repeated name before the kind, the kind before the base, the base before the
# redirects, the redirects before the mirror, the mirror before the credential. Catches a check moved in the order.
def test_a_store_that_breaks_several_rules_is_refused_for_the_first_of_the_table() raises:
    _expect(
        0,
        "the name before the kind",
        _store("Up", "ftp", "https://a.example/"),
        _refused("Up", Rule.name()),
    )
    _expect(
        1,
        "a repeated name before the kind of the second",
        _https("") + _store("a", "ftp", "https://a.example/"),
        _refused("a", Rule.duplicate_name()),
    )
    _expect(2, "the kind before the base", _store("a", "ftp", "http://a.example/"), _refused("a", Rule.unknown_kind("ftp")))
    _expect(
        3,
        "the base before the redirects",
        _store("a", "https", "http://a.example/") + "redirects = 9\n",
        _refused("a", Rule.base()),
    )
    _expect(
        4,
        "redirects on an oci store before the mirror",
        _oci("redirects = 0\nmirror = true"),
        _refused("a", Rule.redirects_on_oci()),
    )
    _expect(
        5,
        "redirects over 5 before the mirror",
        _https("redirects = 6\nmirror = true"),
        _refused("a", Rule.redirects_over(6)),
    )
    _expect(
        6,
        "a repository that is no locator before the credential",
        _oci('repository = "a//b"\nbearer_file = "relative"'),
        _refused("a", Rule.repository()),
    )
    _expect(
        7,
        "two credentials before either is read",
        _https('basic_auth_file = "/absent/x"\nbearer_file = "/absent/y"'),
        _refused("a", Rule.two_credentials()),
    )


# Proves the stores at the edge of a rule are accepted: 5 redirects and none, `mirror = false` on an https store, an oci
# store with a repository that is not a mirror (it keeps the repository and has no mirror URL), and a name of 1 and of 32
# bytes. Catches a rule that refuses what the file may say.
def test_a_store_at_the_edge_of_a_rule_is_accepted() raises:
    var dir = scratch(test_tmpdir(), "stores_edges")
    var five = _load_text(dir, _https("redirects = 5"))
    assert_equal(five.get("a").value().redirects(), UInt32(5))
    var none = _load_text(dir, _https("redirects = 0\nmirror = false"))
    assert_equal(none.get("a").value().redirects(), UInt32(0))
    assert_false(none.get("a").value().is_mirror())

    var kept = _load_text(dir, _oci('repository = "releases"')).get("a").value().copy()
    assert_equal(kept.repository().value(), "releases")
    assert_false(kept.is_mirror())
    assert_false(Bool(kept.mirror_url(String("0") * 64)))

    var longest = String("x") * 32
    var names = _load_text(dir, _store("a", "https", "https://a.example/") + _store(longest, "https", "https://b.example/"))
    assert_equal(len(names.all()), 2)
    assert_true(Bool(names.get(longest)))


# Proves a credential file that is not what the design requires is refused with the store, the file's path and the fault,
# and nothing of the content. Catches a credential file read without its checks.
def test_every_credential_file_that_breaks_a_rule_is_refused_naming_the_file_and_the_fault() raises:
    var names = List[String]()
    var contents = List[String]()
    var modes = List[Int]()
    var written = List[Bool]()
    var faults = List[FileFault]()
    names.append("absent")
    contents.append("")
    modes.append(0)
    written.append(False)
    faults.append(FileFault.missing())
    names.append("cred")
    contents.append("user:secret\n")
    modes.append(0o640)
    written.append(True)
    faults.append(FileFault.not_private(0o640))
    names.append("cred")
    contents.append("user:secret\n")
    modes.append(0o400)
    written.append(True)
    faults.append(FileFault.not_private(0o400))
    names.append("cred")
    contents.append("")
    modes.append(0o600)
    written.append(True)
    faults.append(FileFault.empty())
    names.append("cred")
    contents.append("\n")
    modes.append(0o600)
    written.append(True)
    faults.append(FileFault.empty())
    names.append("cred")
    contents.append("user:secret\nmore\n")
    modes.append(0o600)
    written.append(True)
    faults.append(FileFault.not_one_line())
    names.append("cred")
    contents.append("user:secret\r\n")
    modes.append(0o600)
    written.append(True)
    faults.append(FileFault.not_one_line())
    for i in range(len(names)):
        var dir = scratch(test_tmpdir(), "stores_cred_" + String(i))
        if written[i]:
            _ = _put(dir, names[i], bytes_of(contents[i]), modes[i])
        var path = join(dir, names[i])
        var text = _https('bearer_file = "' + path + '"')
        var refusal = _refusal(dir, text)
        assert_true(refusal == _refused("a", Rule.credential(path, faults[i])), String(i) + ": " + String(refusal))
        assert_false("secret" in String(refusal))

    var dir = scratch(test_tmpdir(), "stores_cred_binary")
    var not_text = List[UInt8]()
    not_text.append(0xFF)
    not_text.append(0xFE)
    var path = _put(dir, "cred", not_text, 0o600)
    var refusal = _refusal(dir, _https('bearer_file = "' + path + '"'))
    assert_true(refusal == _refused("a", Rule.credential(path, FileFault.not_one_line())))


# Proves a credential that is a link, a directory, a path relative to the working directory, longer than the cap or owned
# by another user is refused, and a link is never followed; the line of a good one is read without its newline. Catches a
# credential read through a link or from an unsafe place.
def test_a_credential_that_is_a_link_a_directory_relative_large_or_foreign_is_refused() raises:
    var dir = scratch(test_tmpdir(), "stores_cred_kinds")
    _ = _put(dir, "real", bytes_of("user:secret\n"), 0o600)
    symlink(join(dir, "real"), join(dir, "link"))
    mkdir(join(dir, "folder"))
    _ = _put(dir, "big", bytes_of(String("x") * 4097), 0o600)
    var names = List[String]()
    var faults = List[FileFault]()
    names.append("link")
    faults.append(FileFault.link())
    names.append("folder")
    faults.append(FileFault.not_regular())
    names.append("big")
    faults.append(FileFault.too_large(MAX_CREDENTIAL_BYTES))
    for i in range(len(names)):
        var path = join(dir, names[i])
        var refusal = _refusal(dir, _https('basic_auth_file = "' + path + '"'))
        assert_true(refusal == _refused("a", Rule.credential(path, faults[i])), names[i])

    var relative = _refusal(dir, _https('bearer_file = "relative/token"'))
    assert_true(relative == _refused("a", Rule.credential("relative/token", FileFault.not_absolute())))

    var me = _me(dir)
    var foreign: Optional[FileFault] = None
    try:
        _ = credential_line(join(dir, "real"), me + 1)
    except e:
        foreign = e.copy()
    assert_true(foreign.value() == FileFault.wrong_owner(me, me + 1))
    assert_equal(credential_line(join(dir, "real"), me), "user:secret")


# Proves a credential of exactly the cap is read and one byte over is not, and a line without a final newline is the
# line. Catches a size cap that is off by one.
def test_a_credential_of_exactly_the_cap_is_read() raises:
    var dir = scratch(test_tmpdir(), "stores_cred_cap")
    var line = String("x") * 4096
    var path = _put(dir, "cap", bytes_of(line), 0o600)
    assert_equal(credential_line(path, _me(dir)), line)
    var over = _put(dir, "over", bytes_of(String("x") * 4097), 0o600)
    var refused: Optional[FileFault] = None
    var owner = _me(dir)
    try:
        _ = credential_line(over, owner)
    except e:
        refused = e.copy()
    assert_true(refused.value() == FileFault.too_large(MAX_CREDENTIAL_BYTES))


# Proves the text of every fault of a file, word for word. Catches a text that drifted from the one the logs and the
# operators' notes quote.
def test_every_file_fault_reads_as_the_rust_text() raises:
    assert_equal(String(FileFault.not_absolute()), "is not an absolute path")
    assert_equal(String(FileFault.missing()), "does not exist")
    assert_equal(String(FileFault.link()), "is a link")
    assert_equal(String(FileFault.not_regular()), "is not a regular file")
    assert_equal(String(FileFault.wrong_owner(1000, 0)), "is owned by user 1000, not 0")
    assert_equal(String(FileFault.not_private(0o644)), "has mode 0644, not 0600")
    assert_equal(String(FileFault.not_private(0o7)), "has mode 0007, not 0600")
    assert_equal(String(FileFault.writable_by_others(0o666)), "has mode 0666, which group or others can write")
    assert_equal(String(FileFault.too_large(4096)), "is over 4096 bytes")
    assert_equal(String(FileFault.empty()), "is empty")
    assert_equal(String(FileFault.not_one_line()), "is not one line of text")
    assert_equal(String(FileFault.unreadable("boom")), "cannot be read: boom")
    assert_true(FileFault.link() == FileFault.link())
    assert_true(FileFault.link() != FileFault.missing())
    assert_true(FileFault.not_private(0o600) != FileFault.not_private(0o640))


# Proves the text of every rule a store breaks, word for word. Catches a text that drifted from the Rust.
def test_every_rule_reads_as_the_rust_text() raises:
    assert_equal(String(Rule.name()), "its name is not 1 to 32 bytes of a-z, 0-9 and -")
    assert_equal(String(Rule.duplicate_name()), "another store has this name")
    assert_equal(String(Rule.unknown_kind("ftp")), 'its kind "ftp" is not https or oci')
    assert_equal(
        String(Rule.base()),
        "its base is not an https:// URL without a user name, a query or a fragment, ending in /",
    )
    assert_equal(String(Rule.redirects_on_oci()), "`redirects` is for an https store; an oci store follows 3")
    assert_equal(String(Rule.redirects_over(6)), "`redirects` 6 is over 5")
    assert_equal(
        String(Rule.mirror_on_https()),
        "`mirror` is for an oci store: an https store has no blob address of its own",
    )
    assert_equal(String(Rule.repository_on_https()), "`repository` is for an oci mirror")
    assert_equal(String(Rule.mirror_without_repository()), "an oci mirror needs a `repository`")
    assert_equal(String(Rule.repository()), "its `repository` is not a locator")
    assert_equal(String(Rule.two_credentials()), "it has both `basic_auth_file` and `bearer_file`")
    assert_equal(
        String(Rule.credential("/x/lan.basic", FileFault.empty())),
        "its credential file /x/lan.basic: is empty",
    )
    assert_true(Rule.unknown_kind("a") == Rule.unknown_kind("a"))
    assert_true(Rule.unknown_kind("a") != Rule.unknown_kind("b"))
    assert_true(Rule.redirects_over(6) != Rule.redirects_over(7))
    assert_true(Rule.credential("/x", FileFault.empty()) != Rule.credential("/y", FileFault.empty()))
    assert_true(Rule.credential("/x", FileFault.empty()) != Rule.credential("/x", FileFault.link()))
    assert_true(Rule.name() != Rule.duplicate_name())
    assert_true(
        StoresError.store("a", Rule.name()) != StoresError.store("b", Rule.name()),
    )
    assert_true(StoresError.file("/a", FileFault.link()) != StoresError.syntax("/a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
