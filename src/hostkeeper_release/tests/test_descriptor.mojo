# =============================================================================
# test_descriptor.mojo -- the rules of the repository descriptor.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/descriptor.rs (docs/deploy/
# package-repositories.md, "Structure of a repository"): the komira example
# parses, and each rule refuses with its own kind and message. A descriptor is
# JSON text; each case below is the komira text with one snippet replaced.
# =============================================================================

from hostkeeper_release import (
    DESCRIPTOR_VERSION,
    DescriptorError,
    MAX_DESCRIPTOR_BYTES,
    check_descriptor,
)
from std.testing import TestSuite, assert_equal, assert_true

comptime _PRIMARY = "CB09CF205649494A92DFC22C70D1F2A25906CB22"
comptime _SUBKEY = "F767235D83B0410CFAF4779E8738AD1BE061EEDD"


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


def _join(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += String("|") + items[i]
    return out^


def _strs1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _strs2(a: String, b: String) -> List[String]:
    var out = _strs1(a)
    out.append(b)
    return out^


def _strs3(a: String, b: String, c: String) -> List[String]:
    var out = _strs2(a, b)
    out.append(c)
    return out^


def _assert_strs(got: List[String], want: List[String]) raises:
    assert_equal(_join(got), _join(want))


def _apt() -> String:
    return '"apt":{"path":"apt","components":["main"],"architectures":["amd64","arm64"]}'


def _rpm() -> String:
    return '"rpm":{"path":"rpm","architectures":["x86_64","aarch64"]}'


def _packages() -> String:
    return '"packages":{"hello":{"dir":"hostkeeper"},"hostkeeper":{"dir":"hostkeeper"}}'


def _mac() -> String:
    return '"macos-pkg":{"path":"pkg","platforms":["macos-arm64"],' + _packages() + "}"


def _key() -> String:
    return (
        String('"key":{"keyring":"apt/komira-archive-keyring.gpg","fingerprints":["')
        + _PRIMARY
        + '","'
        + _SUBKEY
        + '"]}'
    )


def _formats() -> String:
    return String('"formats":{') + _apt() + "," + _rpm() + "," + _mac() + "}"


def _komira() -> String:
    """The descriptor packages.komira.ai serves, as compact JSON."""
    return (
        String('{"version":1,"name":"komira","description":"komira-ai packages",')
        + '"channels":["testing","stable"],'
        + _key()
        + ","
        + _formats()
        + "}"
    )


def _with(old: String, new: String) raises -> List[UInt8]:
    """The komira descriptor with the snippet `old` replaced by `new`; raises when `old` is not in it."""
    var text = _komira()
    if old not in text:
        raise Error(String("the komira descriptor has no ") + old)
    return _bytes(text.replace(old, new))


def _refusal(raw: List[UInt8]) raises -> DescriptorError:
    """The error the descriptor is refused with; raises when it passes."""
    var caught = Optional[DescriptorError]()
    try:
        _ = check_descriptor(raw)
    except e:
        caught = Optional[DescriptorError](e)
    if not caught:
        raise Error("the descriptor was not refused")
    return caught.take()


def _expect(raw: List[UInt8], kind: Int, text: String) raises:
    var e = _refusal(raw)
    assert_equal(e.kind, kind)
    assert_equal(String(e), text)


def _expect_rule(raw: List[UInt8], text: String) raises:
    _expect(raw, DescriptorError.RULE, text)


def _expect_field(raw: List[UInt8], name: String) raises:
    _expect(raw, DescriptorError.FIELD, name + " is missing or of the wrong type")


# Proves the example the organisation serves parses into every field, derives
# its platforms and the apt root, and maps hello's installers to hostkeeper's
# directory. Catches a field dropped or misread, a platform list in the wrong
# order, and a package directory that ignores the descriptor's mapping.
def test_the_komira_example_parses() raises:
    var parsed = check_descriptor(_bytes(_komira()))
    assert_equal(parsed.name, "komira")
    assert_equal(parsed.description, "komira-ai packages")
    _assert_strs(parsed.channels, _strs2("testing", "stable"))
    assert_equal(parsed.keyring, "apt/komira-archive-keyring.gpg")
    _assert_strs(parsed.fingerprints, _strs2(_PRIMARY, _SUBKEY))
    assert_equal(parsed.apt.path, "apt")
    _assert_strs(parsed.apt.components, _strs1("main"))
    _assert_strs(parsed.apt.architectures, _strs2("amd64", "arm64"))
    assert_true(Bool(parsed.rpm))
    assert_equal(parsed.rpm.value().path, "rpm")
    assert_equal(len(parsed.rpm.value().architectures), 2)
    assert_true(Bool(parsed.macos_pkg))
    var mac = parsed.macos_pkg.value().copy()
    assert_equal(mac.path, "pkg")
    _assert_strs(mac.platforms, _strs1("macos-arm64"))
    assert_equal(mac.dir("hello"), "hostkeeper")
    assert_equal(mac.dir("tierstore"), "tierstore")
    _assert_strs(parsed.platforms(), _strs3("linux-x86_64", "linux-arm64", "macos-arm64"))
    assert_equal(parsed.apt_uri("https://packages.komira.ai"), "https://packages.komira.ai/apt")


# Proves the smallest descriptor of version 1 (apt only, no name, no
# description, no architectures) parses, serves both Linux platforms and no
# macOS one. Catches a field that is required but should be optional.
def test_the_smallest_descriptor_is_apt_only_and_serves_both_linux_platforms() raises:
    var raw = _bytes(
        String('{"version":1,"channels":["stable"],')
        + '"key":{"keyring":"key.gpg","fingerprints":["'
        + _PRIMARY
        + '"]},"formats":{"apt":{"path":"debian","components":["main"]}}}'
    )
    var parsed = check_descriptor(raw)
    assert_equal(parsed.name, "")
    assert_equal(parsed.description, "")
    assert_true(not parsed.rpm)
    assert_true(not parsed.macos_pkg)
    _assert_strs(parsed.platforms(), _strs2("linux-x86_64", "linux-arm64"))


# Proves the apt architectures pick the Linux platforms: `arm64` alone serves
# `linux-arm64`. Catches platforms that ignore the architectures.
def test_the_apt_architectures_pick_the_linux_platforms() raises:
    var text = _komira()
    text = text.replace('"architectures":["amd64","arm64"]', '"architectures":["arm64"]')
    text = text.replace("," + _mac(), "")
    var parsed = check_descriptor(_bytes(text))
    _assert_strs(parsed.platforms(), _strs1("linux-arm64"))


# Proves a key the version 1 reader does not know, at any level, is ignored.
# Catches a reader that refuses unknown data, which would break a newer
# descriptor of the same version.
def test_unknown_keys_are_ignored_at_every_level() raises:
    var text = _komira()
    text = text.replace('{"version":1,', '{"later":{"x":1},"version":1,')
    text = text.replace('"key":{"keyring"', '"key":{"rotation":"soon","keyring"')
    text = text.replace('"apt":{"path":"apt"', '"apt":{"pool":"pool","path":"apt"')
    text = text.replace('"hello":{"dir"', '"hello":{"note":"x","dir"')
    text = text.replace('"formats":{', '"formats":{"oci":{"path":"oci"},')
    var parsed = check_descriptor(_bytes(text))
    _assert_strs(parsed.channels, _strs2("testing", "stable"))


# Proves the size limit: the descriptor at the limit is read as JSON, one byte
# over is refused by size, with the exact message. Catches a bound off by one.
def test_a_descriptor_over_64_kib_is_refused_by_size() raises:
    var big = _bytes(_komira())
    while len(big) < MAX_DESCRIPTOR_BYTES:
        big.append(32)
    assert_equal(len(big), MAX_DESCRIPTOR_BYTES)
    assert_equal(check_descriptor(big).name, "komira")
    big.append(32)
    _expect(big, DescriptorError.TOO_LARGE, "the descriptor is 65537 bytes, at most 65536")


# Proves text that is not JSON, or JSON that is not an object, is refused with
# its own message. Catches a parse failure reported as the wrong kind.
def test_text_that_is_not_a_json_object_is_refused() raises:
    var not_json = _refusal(_bytes("nope"))
    assert_equal(not_json.kind, DescriptorError.NOT_JSON)
    assert_true(String(not_json).startswith("the descriptor is not JSON: "))
    # The reason is komira json's message, held whole so a change of it is seen.
    _expect(
        _bytes("trux"),
        DescriptorError.NOT_JSON,
        "the descriptor is not JSON: JsonError: malformed literal (expected 'true') at line 1, byte column 1",
    )
    _expect(_bytes("[1]"), DescriptorError.NOT_OBJECT, "the descriptor is not a JSON object")


# Proves the version rules: missing, zero, negative, fractional and text are
# refused as no version, a higher one as newer than this coordinator reads.
# Catches a version of the wrong type or value read as 1.
def test_the_version_is_a_whole_number_from_one_and_no_higher() raises:
    var versions = List[String]()
    versions.append("null")
    versions.append("0")
    versions.append("-1")
    versions.append("1.5")
    versions.append('"1"')
    for i in range(len(versions)):
        _expect(
            _with('"version":1', '"version":' + versions[i]),
            DescriptorError.VERSION,
            "the descriptor's version is missing or not a whole number from 1",
        )
    _expect(
        _with('"version":1,', ""),
        DescriptorError.VERSION,
        "the descriptor's version is missing or not a whole number from 1",
    )
    _expect(
        _with('"version":1', '"version":2'),
        DescriptorError.NEWER,
        "the descriptor is version 2, newer than this coordinator reads (1)",
    )
    assert_equal(DESCRIPTOR_VERSION, UInt64(1))


# Proves the name and the description rules, each by its message, and a name
# of the wrong type. Catches a bound moved by one (32 and 200 bytes) and a
# wrong-typed name accepted.
def test_the_name_and_the_description_are_bounded() raises:
    _expect_rule(
        _with('"name":"komira"', '"name":"Komira"'),
        'name: "Komira" is not 1 to 32 bytes of [a-z0-9-]',
    )
    var long_name = _repeat("a", 33)
    _expect_rule(
        _with('"name":"komira"', '"name":"' + long_name + '"'),
        'name: "' + long_name + '" is not 1 to 32 bytes of [a-z0-9-]',
    )
    _expect_field(_with('"name":"komira"', '"name":7'), "name")
    _expect_rule(
        _with('"description":"komira-ai packages"', '"description":"' + _repeat("d", 201) + '"'),
        "description: 201 bytes, at most 200",
    )
    var ok = _with('"description":"komira-ai packages"', '"description":"' + _repeat("d", 200) + '"')
    assert_equal(len(check_descriptor(ok).description.as_bytes()), 200)


# Proves the channels: 1 to 8, each a suite name, none twice, an array of
# texts. Catches a count bound moved, a suite name rule dropped (31 bytes is the
# most), a duplicate accepted, and a wrong type or a missing key not named.
def test_the_channels_are_one_to_eight_distinct_suite_names() raises:
    var old = String('"channels":["testing","stable"]')
    var values = List[String]()
    var texts = List[String]()
    values.append("[]")
    texts.append("channels: 0 entries, not 1 to 8")
    values.append('["a","b","c","d","e","f","g","h","i"]')
    texts.append("channels: 9 entries, not 1 to 8")
    values.append('["Testing"]')
    texts.append('channels: "Testing" breaks the rule of its form')
    values.append('["' + _repeat("a", 32) + '"]')
    texts.append('channels: "' + _repeat("a", 32) + '" breaks the rule of its form')
    values.append('["a","a"]')
    texts.append('channels: "a" is listed twice')
    for i in range(len(values)):
        _expect_rule(_with(old, '"channels":' + values[i]), texts[i])
    _expect_field(_with(old, '"channels":[1]'), "channels")
    _expect_field(_with(old, '"channels":"testing"'), "channels")
    _expect_field(_with(old + ",", ""), "channels")


# Proves the key: the keyring is a locator (no absolute path, no `..`, no
# scheme, no empty text), the fingerprints are 1 to 8 distinct upper-case hex
# strings of 40 or 64 characters. Catches a keyring path that escapes its
# directory, a lower-case or short fingerprint accepted, and a duplicate.
def test_the_key_is_a_relative_keyring_and_well_formed_fingerprints() raises:
    var old_keyring = String('"keyring":"apt/komira-archive-keyring.gpg"')
    var keyrings = List[String]()
    var texts = List[String]()
    keyrings.append("/apt/key.gpg")
    texts.append("key.keyring has an empty segment (a leading, trailing or doubled `/`)")
    keyrings.append("apt/../key.gpg")
    texts.append("key.keyring has a `.` or `..` segment")
    keyrings.append("https://example.com/key.gpg")
    texts.append("key.keyring has an empty segment (a leading, trailing or doubled `/`)")
    keyrings.append("")
    texts.append("key.keyring is empty")
    for i in range(len(keyrings)):
        _expect(
            _with(old_keyring, '"keyring":"' + keyrings[i] + '"'),
            DescriptorError.PATH,
            texts[i],
        )
    var old_prints = String('"fingerprints":["') + _PRIMARY + '","' + _SUBKEY + '"]'
    var lower = String("cb09cf205649494a92dfc22c70d1f2a25906cb22")
    var prints = List[String]()
    var messages = List[String]()
    prints.append("[]")
    messages.append("key.fingerprints: 0 entries, not 1 to 8")
    prints.append('["' + lower + '"]')
    messages.append('key.fingerprints: "' + lower + '" breaks the rule of its form')
    prints.append('["ABCD"]')
    messages.append('key.fingerprints: "ABCD" breaks the rule of its form')
    prints.append('["' + _PRIMARY + '","' + _PRIMARY + '"]')
    messages.append('key.fingerprints: "' + _PRIMARY + '" is listed twice')
    for i in range(len(prints)):
        _expect_rule(_with(old_prints, '"fingerprints":' + prints[i]), messages[i])
    var v6 = _repeat("A", 64)
    var ok = check_descriptor(_with(old_prints, '"fingerprints":["' + v6 + '"]'))
    _assert_strs(ok.fingerprints, _strs1(v6))
    _expect_field(_with(_key() + ",", ""), "key")
    _expect_field(_with(old_keyring, '"keyring":3'), "key.keyring")


# Proves version 1 needs an apt format, with its path a locator and its
# components 1 to 16 well-formed distinct names, its architectures well-formed.
# Catches an apt-less descriptor accepted, and each bound or form rule dropped.
def test_the_apt_format_is_required_and_judged() raises:
    _expect(
        _with(_apt() + ",", ""),
        DescriptorError.NO_APT,
        "formats.apt is required: version 1 describes an apt repository",
    )
    assert_equal(String(DescriptorError.no_apt()), "formats.apt is required: version 1 describes an apt repository")
    _expect(
        _with('"path":"apt"', '"path":"../apt"'),
        DescriptorError.PATH,
        "formats.apt.path has a `.` or `..` segment",
    )
    _expect_rule(
        _with('"components":["main"]', '"components":[]'),
        "formats.apt.components: 0 entries, not 1 to 16",
    )
    _expect_rule(
        _with('"components":["main"]', '"components":["a b"]'),
        'formats.apt.components: "a b" breaks the rule of its form',
    )
    _expect_rule(
        _with('"architectures":["amd64","arm64"]', '"architectures":["AMD"]'),
        'formats.apt.architectures: "AMD" breaks the rule of its form',
    )
    var seventeen = String("[")
    for i in range(17):
        if i > 0:
            seventeen += ","
        seventeen += '"a"'
    seventeen += "]"
    _expect_rule(
        _with('"architectures":["amd64","arm64"]', '"architectures":' + seventeen),
        "formats.apt.architectures: 17 entries, not 0 to 16",
    )
    _expect(
        _with(_formats(), '"formats":{}'),
        DescriptorError.NO_APT,
        "formats.apt is required: version 1 describes an apt repository",
    )
    _expect_field(_with("," + _formats(), ""), "formats")


# Proves the rpm format, listed for display, is judged: a locator path and
# well-formed architectures. Catches an rpm path or architecture list that is
# stored unchecked.
def test_the_rpm_format_is_judged() raises:
    _expect(
        _with('"path":"rpm"', '"path":"rpm//x"'),
        DescriptorError.PATH,
        "formats.rpm.path has an empty segment (a leading, trailing or doubled `/`)",
    )
    _expect_field(
        _with('"architectures":["x86_64","aarch64"]', '"architectures":"x86_64"'),
        "formats.rpm.architectures",
    )


# Proves the macOS format: platforms are Mac platforms (a Linux one or a made
# up one is refused), the path is a locator, the packages are well-formed names
# mapped to well-formed directories, at most 64. Catches a Linux platform
# accepted for a package, a package name or directory left unchecked, the
# 64-package bound moved, and packages required when they are optional.
def test_the_macos_format_is_judged() raises:
    var old_platforms = String('"platforms":["macos-arm64"]')
    _expect_rule(
        _with(old_platforms, '"platforms":["linux-arm64"]'),
        'formats.macos-pkg.platforms: "linux-arm64" breaks the rule of its form',
    )
    _expect_rule(
        _with(old_platforms, '"platforms":["macos-x86"]'),
        'formats.macos-pkg.platforms: "macos-x86" breaks the rule of its form',
    )
    _expect_rule(
        _with(old_platforms, '"platforms":[]'),
        "formats.macos-pkg.platforms: 0 entries, not 1 to 3",
    )
    _expect(
        _with('"path":"pkg"', '"path":"pkg?x"'),
        DescriptorError.PATH,
        "formats.macos-pkg.path holds `?`; a locator has no query",
    )
    _expect_field(_with(_packages(), '"packages":[]'), "formats.macos-pkg.packages")
    _expect_rule(
        _with('"packages":{', '"packages":{"Bad":{"dir":"x"},'),
        'formats.macos-pkg.packages: the package "Bad" is not 1 to 64 bytes of [a-z0-9-]',
    )
    _expect_rule(
        _with('"packages":{', '"packages":{"web":{"dir":"A/b"},'),
        'formats.macos-pkg.packages: the dir "A/b" of web is not 1 to 64 bytes of [a-z0-9-]',
    )
    _expect_field(
        _with('"packages":{', '"packages":{"web":{},'),
        "formats.macos-pkg.packages.web.dir",
    )
    var many = String('"packages":{')
    for n in range(65):
        if n > 0:
            many += ","
        many += String('"p') + String(n) + '":{"dir":"d"}'
    many += "}"
    _expect_rule(
        _with(_packages(), many),
        "formats.macos-pkg.packages: 65 packages, at most 64",
    )
    var none = check_descriptor(_with("," + _packages(), ""))
    assert_true(Bool(none.macos_pkg))
    assert_equal(none.macos_pkg.value().dir("hello"), "hello")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
