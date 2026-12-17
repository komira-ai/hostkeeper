# =============================================================================
# test_names.mojo -- the grammars of service names, versions and paths. The path
# cases are those imported from kbf's `update-rights` (MIGRATION.md); the
# service-name and version cases are the rules of design section 11.8. The
# first half of crates/hostkeeper-config/tests/names.rs (the unit names are in
# test_unit_names.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import (
    MAX_NAME,
    MAX_PATH,
    NameError,
    PathError,
    SERVICE_NAME_RULE,
    ServiceName,
    VERSION_RULE,
    Version,
    check_path,
    check_relative,
    debug_str,
    is_service_name,
    is_version,
    is_within,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _accepted_by_both() -> List[String]:
    """Strings both rules of design 11.8 accept: a service name and a version."""
    var out = List[String]()
    out.append("tierstore")
    out.append("Tierstore_2")
    out.append("kbf-proxy")
    out.append("0.3.2")
    out.append("v1.2")
    out.append("1.0.0-rc.1")
    out.append("_a")
    out.append("a")
    out.append("a.")
    out.append(_repeat("a", MAX_NAME))
    out.append(String("1.") + _repeat("0", MAX_NAME - 2))
    return out^


def _refused_by_both() -> List[String]:
    """Strings both rules refuse: empty, too long, a leading `-` or `.`, a path
    separator, white space, a control character, a non-ASCII letter and the
    characters bash gives a meaning."""
    var out = List[String]()
    out.append("")
    out.append("-x")
    out.append(".hidden")
    out.append(".")
    out.append("..")
    out.append("a/b")
    out.append("a b")
    out.append("1.0~rc1")
    out.append("a$b")
    out.append("a*b")
    out.append("a?b")
    out.append("a\nb")
    out.append("a\tb")
    out.append(String("a") + chr(0) + "b")
    out.append(String("caf") + chr(0xE9))
    out.append(chr(0xE9))
    out.append('a"b')
    out.append("a'b")
    out.append("a:b")
    out.append("a@b")
    out.append("~a")
    out.append(_repeat("a", MAX_NAME + 1))
    out.append(String("+") + _repeat("a", MAX_NAME))
    return out^


def _plus() -> List[String]:
    """Strings with a `+`: a version, never a service name."""
    var out = List[String]()
    out.append("1.4.0+g1a2b3c")
    out.append("a+b")
    out.append("+a")
    out.append("a+")
    return out^


def _service_refusal(text: String) raises -> NameError:
    var caught = Optional[NameError]()
    try:
        _ = ServiceName.parse(text)
    except e:
        caught = Optional[NameError](e)
    if not caught:
        raise Error(String("read as a service name: ") + text)
    return caught.take()


def _version_refusal(text: String) raises -> NameError:
    var caught = Optional[NameError]()
    try:
        _ = Version.parse(text)
    except e:
        caught = Optional[NameError](e)
    if not caught:
        raise Error(String("read as a version: ") + text)
    return caught.take()


def _path_refusal(path: String) raises -> PathError:
    """The error `path` is refused with by check_path; raises when it passes."""
    var caught = Optional[PathError]()
    try:
        check_path(path)
    except e:
        caught = Optional[PathError](e)
    if not caught:
        raise Error(String("the path passed: ") + path)
    return caught.take()


def _relative_refusal(path: String) raises -> PathError:
    """The error `path` is refused with by check_relative; raises when it passes."""
    var caught = Optional[PathError]()
    try:
        check_relative(path)
    except e:
        caught = Optional[PathError](e)
    if not caught:
        raise Error(String("the relative path passed: ") + path)
    return caught.take()


def _expect_path(path: String, kind: Int, text: String) raises:
    var refused = _path_refusal(path)
    assert_equal(refused.kind, kind, path)
    assert_equal(String(refused), text, path)


def _expect_relative(path: String, kind: Int, text: String) raises:
    var refused = _relative_refusal(path)
    assert_equal(refused.kind, kind, path)
    assert_equal(String(refused), text, path)


# Proves a service name or a version outside design 11.8 is refused and the
# rest taken: the POSIX portable filename characters, 1 to 255 bytes, not
# beginning with `-` or `.`, and `+` in a version only; the checks and the
# constructors answer each string alike, and a refusal carries the full text.
# Catches a rule loosened or tightened, a length edge moved by one, or a check
# and its constructor disagreeing.
def test_service_names_and_versions_keep_their_rules() raises:
    assert_equal(MAX_NAME, 255)
    var good = _accepted_by_both()
    for i in range(len(good)):
        assert_true(is_service_name(good[i]), good[i])
        assert_true(is_version(good[i]), good[i])
        assert_equal(ServiceName.parse(good[i]).as_str(), good[i])
        assert_equal(Version.parse(good[i]).as_str(), good[i])
    var bad = _refused_by_both()
    for i in range(len(bad)):
        assert_false(is_service_name(bad[i]), bad[i])
        assert_false(is_version(bad[i]), bad[i])
        var service = _service_refusal(bad[i])
        assert_equal(service.kind, NameError.SERVICE)
        assert_equal(service.text, bad[i])
        assert_equal(String(service), debug_str(bad[i]) + " " + SERVICE_NAME_RULE)
        var version = _version_refusal(bad[i])
        assert_equal(version.kind, NameError.VERSION)
        assert_equal(version.text, bad[i])
        assert_equal(String(version), debug_str(bad[i]) + " " + VERSION_RULE)
    var plus = _plus()
    for i in range(len(plus)):
        assert_false(is_service_name(plus[i]), plus[i])
        var service = _service_refusal(plus[i])
        assert_equal(service.kind, NameError.SERVICE)
        assert_equal(service.text, plus[i])
        assert_equal(
            String(service), String('"') + plus[i] + '" ' + SERVICE_NAME_RULE
        )
        assert_true(is_version(plus[i]), plus[i])
        assert_equal(Version.parse(plus[i]).as_str(), plus[i])


# Proves a refusal states its rule word for word, a name prints as itself, and
# both rules name the 255-byte bound. Catches a refusal that does not state its
# rule, and a name that does not print as itself.
def test_a_refused_name_states_the_rule() raises:
    assert_equal(
        String(_service_refusal("a+b")),
        '"a+b" is not a service name: 1 to 255 bytes of A-Z, a-z, 0-9, `.`, `_` and `-`, not beginning with `-` or `.`',
    )
    assert_equal(
        String(_version_refusal("-1")),
        '"-1" is not a version: 1 to 255 bytes of A-Z, a-z, 0-9, `.`, `_`, `+` and `-`, not beginning with `-` or `.`',
    )
    assert_equal(String(ServiceName.parse("web")), "web")
    assert_equal(String(Version.parse("1.5.0")), "1.5.0")
    assert_true(String("1 to ") + String(MAX_NAME) + " bytes" in SERVICE_NAME_RULE)
    assert_true(String("1 to ") + String(MAX_NAME) + " bytes" in VERSION_RULE)


# Proves a path systemd would read as something else is refused, each for its
# own reason with its full text: a `-`, `+` or `!` prefix, a relative path,
# white space, a specifier, an escape, a `..`, and a path past 1024 bytes with
# the edge exact. Catches a path that systemd would read as something else.
def test_paths_refused_and_accepted() raises:
    var good = List[String]()
    good.append("/")
    good.append("/a")
    good.append("/usr/sbin/nft")
    good.append("/var/lib/x-y_z.d/a@b+c")
    good.append("/a/b.c")
    for i in range(len(good)):
        check_path(good[i])
    _expect_path("-/a", PathError.SYSTEMD_PREFIX, "starts with '-', a systemd prefix")
    _expect_path("+/a", PathError.SYSTEMD_PREFIX, "starts with '+', a systemd prefix")
    _expect_path("!/a", PathError.SYSTEMD_PREFIX, "starts with '!', a systemd prefix")
    assert_equal(_path_refusal("-/a").char, "-")
    assert_equal(_path_refusal("+/a").char, "+")
    assert_equal(_path_refusal("!/a").char, "!")
    _expect_path("a/b", PathError.NOT_ABSOLUTE, "is not absolute")
    _expect_path("", PathError.NOT_ABSOLUTE, "is not absolute")
    _expect_path("./a", PathError.NOT_ABSOLUTE, "is not absolute")
    var outside = ", which is outside the characters a path may use"
    _expect_path("/a b", PathError.BAD_CHAR, "holds ' '" + outside)
    _expect_path("/a%i", PathError.BAD_CHAR, "holds '%'" + outside)
    _expect_path("/a\\x20", PathError.BAD_CHAR, "holds '\\\\'" + outside)
    _expect_path("/a:b", PathError.BAD_CHAR, "holds ':'" + outside)
    _expect_path("/a\n", PathError.BAD_CHAR, "holds '\\n'" + outside)
    _expect_path(String("/") + chr(0xE9), PathError.BAD_CHAR, String("holds '") + chr(0xE9) + "'" + outside)
    assert_equal(_path_refusal("/a b").char, " ")
    assert_equal(_path_refusal("/a%i").char, "%")
    assert_equal(_path_refusal("/a\\x20").char, "\\")
    assert_equal(_path_refusal("/a:b").char, ":")
    assert_equal(_path_refusal("/a\n").char, "\n")
    assert_equal(_path_refusal(String("/") + chr(0xE9)).char, chr(0xE9))
    var empty = "has an empty component (a doubled or a trailing slash)"
    _expect_path("/a//b", PathError.EMPTY_COMPONENT, empty)
    _expect_path("/a/", PathError.EMPTY_COMPONENT, empty)
    _expect_path("//a", PathError.EMPTY_COMPONENT, empty)
    var dots = "has a `.` or `..` component"
    _expect_path("/a/../b", PathError.DOT_COMPONENT, dots)
    _expect_path("/..", PathError.DOT_COMPONENT, dots)
    _expect_path("/a/./b", PathError.DOT_COMPONENT, dots)
    assert_equal(MAX_PATH, 1024)
    var long = String("/") + _repeat("a", MAX_PATH)
    _expect_path(long, PathError.TOO_LONG, "is longer than 1024 bytes")
    check_path(String("/") + _repeat("a", MAX_PATH - 1))


# Proves a path within a package that escapes it or is empty is refused, with
# the full text of each reason. Catches an escaping or empty relative path.
def test_relative_paths() raises:
    check_relative("tierstore")
    check_relative("bin/tierstore")
    check_relative("-x")
    _expect_relative("", PathError.EMPTY, "is empty")
    _expect_relative("../x", PathError.DOT_COMPONENT, "has a `.` or `..` component")
    _expect_relative("a/../x", PathError.DOT_COMPONENT, "has a `.` or `..` component")
    var empty = "has an empty component (a doubled or a trailing slash)"
    _expect_relative("/x", PathError.EMPTY_COMPONENT, empty)
    _expect_relative("x/", PathError.EMPTY_COMPONENT, empty)
    _expect_relative(
        "a b",
        PathError.BAD_CHAR,
        "holds ' ', which is outside the characters a path may use",
    )
    assert_equal(_relative_refusal("a b").char, " ")


# Proves a prefix is compared on whole components: /usr2/x is not below /usr.
# Catches a prefix compared on characters.
def test_within_is_by_whole_components() raises:
    assert_true(is_within("/usr", "/usr"))
    assert_true(is_within("/usr/bin/x", "/usr"))
    assert_true(is_within("/usr/bin", "/usr/"))
    assert_false(is_within("/usr2/x", "/usr"))
    assert_false(is_within("/us", "/usr"))
    assert_false(is_within("/var/libx", "/var/lib"))


# Proves every path refusal says why in a non-empty sentence, with the exact
# words of each. Catches an error that reads as nothing.
def test_path_errors_read_as_sentences() raises:
    var all = List[PathError]()
    all.append(PathError.systemd_prefix("-"))
    all.append(PathError.not_absolute())
    all.append(PathError.too_long())
    all.append(PathError.bad_char("%"))
    all.append(PathError.empty_component())
    all.append(PathError.dot_component())
    all.append(PathError.empty())
    var texts = List[String]()
    texts.append("starts with '-', a systemd prefix")
    texts.append("is not absolute")
    texts.append("is longer than 1024 bytes")
    texts.append("holds '%', which is outside the characters a path may use")
    texts.append("has an empty component (a doubled or a trailing slash)")
    texts.append("has a `.` or `..` component")
    texts.append("is empty")
    for i in range(len(all)):
        assert_true(len(String(all[i]).as_bytes()) > 0)
        assert_equal(String(all[i]), texts[i])
    assert_equal(all[0].kind, PathError.SYSTEMD_PREFIX)
    assert_equal(all[1].kind, PathError.NOT_ABSOLUTE)
    assert_equal(all[2].kind, PathError.TOO_LONG)
    assert_equal(all[3].kind, PathError.BAD_CHAR)
    assert_equal(all[4].kind, PathError.EMPTY_COMPONENT)
    assert_equal(all[5].kind, PathError.DOT_COMPONENT)
    assert_equal(all[6].kind, PathError.EMPTY)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
