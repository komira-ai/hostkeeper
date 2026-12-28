# =============================================================================
# test_repo_config_stanza.mojo -- the rules of a repository entry's stanza: what `load`
# refuses a `.sources` file for, and `parse` of a stanza's text.
# =============================================================================
#
# The port of the second half of crates/hostkeeper-install/tests/repositories.rs (from
# `two_stanzas_or_none_are_refused` to `parse_reads_a_stanza_without_the_file_checks`, under
# their names). The Rust `rule_of` helper takes a closure that builds the text from the
# directory; here the test builds the text from `_good(dir)` and gives it to `_rule_in`.
# The Display of each `Rule` is asserted in full, behind the path of the file.
#
# New in the Mojo port: a value with a colon in it, and a stanza that a blank line ends before
# its continuation.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_config import RepositoriesError, Rule, load, parse


def _keyring() -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x04)
    out.append(0x00)
    out.append(0xFF)
    out.append(0x0A)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    var path = join(dir, name)
    write_private(path, Span(bytes))
    chmod(path, mode)
    return path^


def _repo_dir(name: String) raises -> String:
    """A repository directory (mode 0755) in a new scratch directory, holding the keyring `k.gpg`."""
    var dir = join(scratch(test_tmpdir(), "cfg_stanza_" + name), "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    _ = _put(dir, "k.gpg", _keyring(), 0o644)
    return dir^


def _good(dir: String) -> String:
    return (
        "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
        + dir
        + "/k.gpg\n"
    )


def _changed(dir: String, old: String, new: String) raises -> String:
    """`_good(dir)` with `old` replaced by `new`, which must occur in it."""
    var text = _good(dir)
    assert_true(old in text, old + " is in the valid stanza")
    return text.replace(old, new)


def _q(text: String) -> String:
    """The text as Rust's `{:?}` writes a plain one."""
    return '"' + text + '"'


def _rule_in(dir: String, text: String) raises -> Rule:
    """The rule `load` refuses `text` as `a.sources` of `dir` for, with the file named and the Display text."""
    var path = _put(dir, "a.sources", _bytes(text), 0o644)
    try:
        _ = load(dir, geteuid())
    except e:
        assert_true(e.kind == RepositoriesError.STANZA, "a stanza refusal was expected: " + String(e))
        assert_equal(e.path, path)
        assert_equal(String(e), path + ": " + String(e.rule))
        return e.rule.copy()
    raise Error("the start was not refused")


def _rule_of(name: String, text: String) raises -> Rule:
    """The rule of a text that needs no directory."""
    return _rule_in(_repo_dir(name), text)


# Proves two stanzas, and a file with comments, blank lines or nothing at all, are refused.
# Catches a second stanza that is ignored (a second trust root), or an empty entry that loads.
def test_two_stanzas_or_none_are_refused() raises:
    var dir = _repo_dir("two")
    var rule = _rule_in(dir, _good(dir) + "\n" + _good(dir))
    assert_true(rule == Rule.stanzas(2))
    assert_equal(String(rule), "holds 2 stanzas, not one")
    var names = List[String]()
    var bodies = List[String]()
    names.append("comments")
    bodies.append("# only a comment\n# and another\n")
    names.append("empty")
    bodies.append("")
    names.append("blank")
    bodies.append("\n  \n\n")
    for i in range(len(names)):
        var none = _rule_of(names[i], bodies[i])
        assert_true(none == Rule.no_stanza(), names[i])
        assert_equal(String(none), "holds no stanza")


# Proves a line with no colon, a continuation as the first line or after a blank line, a key
# with a space and an empty key are refused with the line's number.
# Catches a malformed line that is skipped, or a line number that is off by one.
def test_a_syntax_error_is_refused_with_its_line_number() raises:
    var names = List[String]()
    var bodies = List[String]()
    var lines = List[Int]()
    names.append("nocolon")
    bodies.append("Types: deb\nURIs https://x.example/y\n")
    lines.append(2)
    names.append("first")
    bodies.append(" continued: deb\nTypes: deb\n")
    lines.append(1)
    names.append("spacekey")
    bodies.append("Types: deb\nBad Key: x\n")
    lines.append(2)
    names.append("nokey")
    bodies.append("# c\n: deb\n")
    lines.append(2)
    # A continuation after a blank line belongs to no field.
    names.append("afterblank")
    bodies.append("Types: deb\n\n  deb\n")
    lines.append(3)
    for i in range(len(names)):
        var rule = _rule_of(names[i], bodies[i])
        assert_true(rule == Rule.syntax(lines[i]), names[i])
        assert_equal(String(rule), "line " + String(lines[i]) + " is neither a field, a continuation nor a comment")


# Proves `deb deb-src`, `deb-src` and an empty Types are refused.
# Catches a source entry taken for a binary one.
def test_a_type_other_than_deb_is_refused() raises:
    var names = List[String]()
    var types = List[String]()
    names.append("both")
    types.append("deb deb-src")
    names.append("src")
    types.append("deb-src")
    names.append("empty")
    types.append("")
    for i in range(len(names)):
        var dir = _repo_dir("types_" + names[i])
        var rule = _rule_in(dir, _changed(dir, "Types: deb", "Types: " + types[i]))
        assert_true(rule == Rule.types(types[i]), names[i])
        assert_equal(String(rule), "has Types " + _q(types[i]) + ', not exactly "deb"')


# Proves two URIs, no URI, `http://`, a bare `file:`, `file:/`, `https://`, a relative file URI
# and another scheme are refused.
# Catches a plain-http repository, or a URI with nothing after its scheme.
def test_a_uri_must_be_one_https_or_file_uri() raises:
    var dir = _repo_dir("two_uris")
    var two = _rule_in(dir, _changed(dir, "https://repo.example.com/debian", "https://a.example/x file:/srv/y"))
    assert_true(two == Rule.uris(2))
    assert_equal(String(two), "has 2 URIs, not one")
    var dir0 = _repo_dir("no_uris")
    var none = _rule_in(dir0, _changed(dir0, "URIs: https://repo.example.com/debian", "URIs:"))
    assert_true(none == Rule.uris(0))
    assert_equal(String(none), "has 0 URIs, not one")
    var names = List[String]()
    var uris = List[String]()
    names.append("http")
    uris.append("http://repo.example.com/debian")
    names.append("file_empty")
    uris.append("file:")
    names.append("file_slash")
    uris.append("file:/")
    names.append("https_empty")
    uris.append("https://")
    names.append("relative")
    uris.append("file:srv/repo")
    names.append("ftp")
    uris.append("ftp://repo.example.com/")
    for i in range(len(names)):
        var d = _repo_dir("uri_" + names[i])
        var rule = _rule_in(d, _changed(d, "https://repo.example.com/debian", uris[i]))
        assert_true(rule == Rule.scheme(uris[i]), uris[i])
        assert_equal(String(rule), "has the URI " + _q(uris[i]) + ", neither https:// nor file:/")


# Proves two suites, no suite and no component are refused.
# Catches an entry that names several suites (several trust decisions in one) or none.
def test_a_suite_must_be_one_and_a_component_at_least_one() raises:
    var dir = _repo_dir("two_suites")
    var two = _rule_in(dir, _changed(dir, "Suites: stable", "Suites: stable testing"))
    assert_true(two == Rule.suites(2))
    assert_equal(String(two), "has 2 suites, not one")
    var dir0 = _repo_dir("no_suite")
    var none = _rule_in(dir0, _changed(dir0, "Suites: stable", "Suites:"))
    assert_true(none == Rule.suites(0))
    var dirc = _repo_dir("no_component")
    var component = _rule_in(dirc, _changed(dirc, "Components: main", "Components:"))
    assert_true(component == Rule.no_component())
    assert_equal(String(component), "has no component")


# Proves a relative Signed-By, one outside the directory, a `.sources` file, a hidden name, a
# deeper path and the directory itself are refused.
# Catches a keyring that is read from outside the directory the daemon checks.
def test_a_signed_by_that_is_not_a_keyring_in_the_directory_is_refused() raises:
    var names = List[String]()
    names.append("relative")
    names.append("outside")
    names.append("sources")
    names.append("hidden")
    names.append("deeper")
    names.append("the_directory")
    for i in range(len(names)):
        var dir = _repo_dir("signed_by_" + names[i])
        var shown = String()
        if i == 0:
            shown = "k.gpg"
        elif i == 1:
            shown = "/etc/other/k.gpg"
        elif i == 2:
            shown = dir + "/b.sources"
        elif i == 3:
            shown = dir + "/.k.gpg"
        elif i == 4:
            shown = dir + "/sub/k.gpg"
        else:
            shown = dir
        var text = _changed(dir, "Signed-By: " + dir + "/k.gpg", "Signed-By: " + shown)
        var rule = _rule_in(dir, text)
        assert_true(rule == Rule.signed_by(shown), names[i])
        assert_equal(
            String(rule),
            "has the Signed-By " + _q(shown) + ", not an absolute path of a keyring in its directory",
        )


# Proves an inline key, as continuation lines or as `-----BEGIN` on the line, is refused.
# Catches a key block taken for a path.
def test_an_inline_key_in_signed_by_is_refused() raises:
    var names = List[String]()
    var values = List[String]()
    names.append("continued")
    values.append(
        "Signed-By:\n -----BEGIN PGP PUBLIC KEY BLOCK-----\n .\n mQINBF\n -----END PGP PUBLIC KEY BLOCK-----"
    )
    names.append("begin")
    values.append("Signed-By: -----BEGIN PGP PUBLIC KEY BLOCK-----")
    for i in range(len(names)):
        var dir = _repo_dir("inline_" + names[i])
        var rule = _rule_in(dir, _changed(dir, "Signed-By: " + dir + "/k.gpg", values[i]))
        assert_true(rule == Rule.inline_key(), names[i])
        assert_equal(String(rule), "has a Signed-By that is an inline key, not a path")


# Proves Trusted, Allow-Insecure, Allow-Weak and Allow-Downgrade-To-Insecure are refused in
# any case of the key and with any value.
# Catches a key that turns off apt's checks being accepted, whatever its spelling.
def test_each_key_that_turns_off_a_check_is_refused_in_any_case() raises:
    var keys = List[String]()
    keys.append("Trusted")
    keys.append("TRUSTED")
    keys.append("Allow-Insecure")
    keys.append("allow-insecure")
    keys.append("Allow-Weak")
    keys.append("aLLow-wEAK")
    keys.append("Allow-Downgrade-To-Insecure")
    for i in range(len(keys)):
        var dir = _repo_dir("weak_" + String(i))
        var rule = _rule_in(dir, _good(dir) + keys[i] + ": yes\n")
        var lower = keys[i].lower()
        assert_true(rule == Rule.weakening(lower), keys[i])
        assert_equal(String(rule), "has the key " + _q(lower) + ", which turns off a check of apt's")
    # Whatever its value: `no` does not make it harmless.
    var dir = _repo_dir("weak_no")
    assert_true(_rule_in(dir, _good(dir) + "Trusted: no\n") == Rule.weakening("trusted"))


# Proves `Check-Valid-Until` with `no`, empty or another value is refused and `yes` is accepted.
# Catches an index that is accepted after its Valid-Until passed.
def test_check_valid_until_is_accepted_only_as_yes() raises:
    var values = List[String]()
    values.append("no")
    values.append("")
    values.append("false")
    for i in range(len(values)):
        var dir = _repo_dir("until_" + String(i))
        var rule = _rule_in(dir, _good(dir) + "Check-Valid-Until: " + values[i] + "\n")
        assert_true(rule == Rule.valid_until(values[i]), values[i])
        assert_equal(String(rule), "has `Check-Valid-Until: " + values[i] + "`; only `yes` is accepted")
    var dir = _repo_dir("until_yes")
    _ = _put(dir, "a.sources", _bytes(_good(dir) + "check-valid-until: yes\n"), 0o644)
    assert_equal(len(load(dir, geteuid()).names()), 1)


# Proves a key outside the allowed ones and a key given twice (also in another case) are refused.
# Catches an unknown key that is ignored, which an operator then believes is in force.
def test_an_unknown_key_and_a_duplicate_key_are_refused() raises:
    var dir = _repo_dir("unknown")
    var unknown = _rule_in(dir, _good(dir) + "Architectures: amd64\n")
    assert_true(unknown == Rule.unknown_key("architectures"))
    assert_equal(String(unknown), 'has the unknown key "architectures"')
    var dup = _repo_dir("duplicate")
    var twice = _rule_in(dup, _good(dup) + "Suites: stable\n")
    assert_true(twice == Rule.duplicate("suites"))
    assert_equal(String(twice), 'has the key "suites" twice')
    # Keys differing only in case are the same key.
    var upper = _repo_dir("duplicate_case")
    assert_true(_rule_in(upper, _good(upper) + "SUITES: testing\n") == Rule.duplicate("suites"))


# Proves each of the five required keys, left out, is refused naming it.
# Catches an entry with a field defaulted instead of refused.
def test_each_required_key_missing_is_refused() raises:
    var keys = List[String]()
    keys.append("types")
    keys.append("uris")
    keys.append("suites")
    keys.append("components")
    keys.append("signed-by")
    var lines = List[String]()
    lines.append("Types: deb\n")
    lines.append("URIs: https://repo.example.com/debian\n")
    lines.append("Suites: stable\n")
    lines.append("Components: main\n")
    lines.append("")
    for i in range(len(keys)):
        var dir = _repo_dir("missing_" + keys[i])
        var line = lines[i]
        if line == "":
            line = "Signed-By: " + dir + "/k.gpg\n"
        var rule = _rule_in(dir, _changed(dir, line, ""))
        assert_true(rule == Rule.missing(keys[i]), keys[i])
        assert_equal(String(rule), "has no " + _q(keys[i]))


# Proves `parse` reads a stanza text for a directory with no file system, and refuses a
# missing key. Catches a parse that reads a file, or one that defaults a field.
def test_parse_reads_a_stanza_without_the_file_checks() raises:
    var dir = "/etc/hostkeeper/repositories"
    var text = (
        "Types: deb\nURIs: https://r.example/x\nSuites: s\nComponents: a b\nSigned-By: " + dir + "/k.gpg\n"
    )
    var found = parse("r", text, dir)
    assert_equal(found.name, "r")
    assert_equal(found.keyring, dir + "/k.gpg")
    assert_equal(len(found.components), 2)
    assert_equal(found.components[0], "a")
    assert_equal(found.components[1], "b")
    assert_equal(found.text, text)
    var refused = False
    try:
        _ = parse("r", "Types: deb\n", dir)
    except e:
        refused = e == Rule.missing("uris")
    assert_true(refused)


# New in the Mojo port. Proves a value is what follows the first colon (it may hold more), and a
# `Signed-By` with a trailing slash or a sub-path is not a keyring of the directory.
# Catches a key split at the last colon.
def test_a_value_with_a_colon_is_read_whole_and_a_directory_path_is_no_keyring() raises:
    var dir = "/etc/hostkeeper/repositories"
    var text = (
        "Types: deb\nURIs: https://r.example:8443/x\nSuites: s\nComponents: a\nSigned-By: " + dir + "/k.gpg\n"
    )
    assert_equal(parse("r", text, dir).uri, "https://r.example:8443/x")
    var bad = text.replace("/k.gpg", "/")
    var refused = False
    try:
        _ = parse("r", bad, dir)
    except e:
        refused = e == Rule.signed_by(dir + "/")
    assert_true(refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
