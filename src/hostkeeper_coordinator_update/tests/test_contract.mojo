# =============================================================================
# test_contract.mojo -- this package's copy of the release contract.
# =============================================================================
#
# contract.mojo copies the few names of crates/xtask/src/release/contract.rs
# that the updater reads. Each name is held here to the text of contract.rs
# itself, read from `golden/contract.rs` (staged by the BUCK's `test_data`):
# the line `pub(crate) const NAME: &str = "...";` of the same name. The image's
# file name is held to the format of image_index.rs's `image_name`
# (`hostkeeper-coordinator-<X.Y.Z>-<platform>.image.tar`; that file is not
# staged, so the format is written out), and the platform names to contract.rs's
# `#[value(name = "...")]` lines. Then the behaviour of the types: versions,
# commits, a line of `SHA256SUMS`, the signer, and the refusal texts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Platform

from hostkeeper_coordinator_update.contract import (
    ARTIFACTS_WORKFLOW,
    BUNDLE_SUFFIX,
    BadValue,
    COORDINATOR,
    COORDINATOR_UPDATE,
    Commit,
    REPO,
    SIGNER_REF,
    SIGNER_WORKFLOW,
    SUMS,
    Signer,
    Version,
    bundle_of,
    image_name,
    linux_platform,
    sums_line,
)

comptime GOLDEN = "golden/contract.rs"


def _golden() raises -> String:
    var text: String
    with open(GOLDEN, "r") as f:
        text = f.read()
    return text^


def _const(name: String) raises -> String:
    """The text of `pub(crate) const <name>: &str = "...";` in contract.rs."""
    var text = _golden()
    var head = String("pub(crate) const ") + name + ": &str = \""
    var at = text.find(head).or_else(-1)
    if at < 0:
        raise Error("contract.rs has no " + head)
    var rest = String(text[byte = at + head.byte_length() :])
    var end = rest.find("\"").or_else(-1)
    if end < 0:
        raise Error("contract.rs: the constant " + name + " does not end")
    return String(rest[byte=:end])


def _bad_version(text: String) raises -> String:
    try:
        _ = Version.parse(text)
    except e:
        return String(e)
    raise Error("taken: " + text)


def _bad_commit(text: String) raises -> String:
    try:
        _ = Commit.parse(text)
    except e:
        return String(e)
    raise Error("taken: " + text)


def _version(text: String) raises -> Version:
    return Version.parse(text)


# Proves: every name of contract.mojo is the literal of contract.rs of the
# same name. Catches: a copy that drifted from the release contract (a
# renamed workflow, ref, asset stem or suffix).
def test_every_name_is_the_literal_of_contract_rs() raises:
    assert_equal(String(REPO), _const("REPO"))
    assert_equal(String(SIGNER_REF), _const("SIGNER_REF"))
    assert_equal(String(SIGNER_WORKFLOW), _const("SIGNER_WORKFLOW"))
    assert_equal(String(ARTIFACTS_WORKFLOW), _const("ARTIFACTS_WORKFLOW"))
    assert_equal(String(COORDINATOR), _const("COORDINATOR"))
    assert_equal(String(COORDINATOR_UPDATE), _const("COORDINATOR_UPDATE"))
    assert_equal(String(SUMS), _const("SUMS"))
    assert_equal(String(BUNDLE_SUFFIX), _const("BUNDLE_SUFFIX"))


# Proves: the platform spellings the updater takes are the `#[value(name)]`
# spellings of contract.rs's Linux platforms, and the macOS one is not taken.
# Catches: a spelling that drifted, a platform the coordinator has no image of.
def test_the_linux_platforms_are_those_of_contract_rs() raises:
    var text = _golden()
    assert_true(text.find("#[value(name = \"" + Platform.LINUX_X86_64.as_str() + "\")]").or_else(-1) >= 0)
    assert_true(text.find("#[value(name = \"" + Platform.LINUX_ARM64.as_str() + "\")]").or_else(-1) >= 0)
    assert_equal(linux_platform("linux-x86_64").value(), Platform.LINUX_X86_64)
    assert_equal(linux_platform("linux-arm64").value(), Platform.LINUX_ARM64)
    assert_false(Bool(linux_platform("macos-arm64")))
    assert_false(Bool(linux_platform("")))
    assert_false(Bool(linux_platform("Linux-x86_64")))


# Proves: the image tarball of a version and a platform is named
# `hostkeeper-coordinator-<X.Y.Z>-<platform>.image.tar`, and a bundle's name
# adds `.sigstore.json`. Catches: a name the release does not publish.
def test_the_image_and_bundle_names_have_the_release_format() raises:
    assert_equal(
        image_name(_version("1.2.3"), Platform.LINUX_X86_64),
        "hostkeeper-coordinator-1.2.3-linux-x86_64.image.tar",
    )
    assert_equal(
        image_name(_version("0.1.219"), Platform.LINUX_ARM64),
        "hostkeeper-coordinator-0.1.219-linux-arm64.image.tar",
    )
    assert_equal(bundle_of("a.image.tar"), "a.image.tar.sigstore.json")
    assert_equal(bundle_of(SUMS), "SHA256SUMS.sigstore.json")


# Proves: a version is three decimal numbers without a leading zero, ordered
# number by number, with a tag `v<X.Y.Z>` that round-trips and a written form
# `X.Y.Z`; the largest u64 is taken and the next number is refused. Catches:
# a text ordering (1.2.10 before 1.2.9), a leading zero taken, a wrapped
# number.
def test_a_version_is_three_plain_numbers_in_order() raises:
    var v = _version("1.2.3")
    assert_equal(v.major, 1)
    assert_equal(v.minor, 2)
    assert_equal(v.patch, 3)
    assert_equal(String(v), "1.2.3")
    assert_equal(v.tag(), "v1.2.3")
    assert_equal(Version.of_tag("v1.2.3").value(), v)
    assert_false(Bool(Version.of_tag("1.2.3")))
    assert_false(Bool(Version.of_tag("nightly")))
    assert_false(Bool(Version.of_tag("v1.2")))
    assert_false(Bool(Version.of_tag("")))
    assert_true(_version("1.2.9") < _version("1.2.10"))
    assert_true(_version("1.9.9") < _version("1.10.0"))
    assert_true(_version("0.99.99") < _version("1.0.0"))
    assert_true(_version("1.2.3") <= _version("1.2.3"))
    assert_true(_version("1.2.3") >= _version("1.2.3"))
    assert_true(_version("2.0.0") > _version("1.99.99"))
    assert_true(_version("0.0.0") == Version(0, 0, 0))
    assert_true(_version("1.2.3") != _version("1.2.4"))
    assert_equal(_version("18446744073709551615.0.0").major, UInt64.max)
    _ = _bad_version("18446744073709551616.0.0")


# Proves: the texts a version refuses, each with the Rust text exactly.
# Catches: a refusal text that drifted, a shape that is taken.
def test_a_version_refuses_what_is_not_x_y_z() raises:
    var bad: List[String] = [
        "1.2",
        "192.0.2.1",
        "01.2.3",
        "1.02.3",
        "1.2.03",
        "v1.2.3",
        "1.2.x",
        "1..3",
        "",
        "-1.2.3",
        "+1.2.3",
        "1.2.3 ",
        "18446744073709551616.0.0",
    ]
    for i in range(len(bad)):
        assert_equal(
            _bad_version(bad[i]),
            "not a version: \"" + bad[i] + "\" (expected X.Y.Z, decimal numbers without a leading zero)",
        )
    assert_equal(String(_version("0.0.0")), "0.0.0")
    assert_equal(String(BadValue(BadValue.VERSION, "x")), String(_bad_version("x")))


# Proves: a commit is exactly 40 lowercase hex digits, written back as given;
# anything else is refused with the Rust text. Catches: an upper-case or
# short id taken for a commit.
def test_a_commit_is_forty_lowercase_hex_digits() raises:
    var digits = String("0123456789abcdef0123456789abcdef01234567")
    var commit = Commit.parse(digits)
    assert_equal(commit.as_str(), digits)
    assert_equal(String(commit), digits)
    assert_true(commit == Commit(unchecked=digits))
    assert_true(commit != Commit(unchecked=String("a") * 40))
    var bad: List[String] = [
        "",
        "abc",
        String("a") * 39,
        String("a") * 41,
        String("A") * 40,
        String("g") * 40,
        " " + String("a") * 39,
    ]
    for i in range(len(bad)):
        assert_equal(
            _bad_commit(bad[i]),
            "not a commit: \"" + bad[i] + "\" (expected 40 lowercase hex digits)",
        )


# Proves: a line of SHA256SUMS is `<64 lowercase hex>  <name>` (two spaces),
# split at the first two spaces so that a name may hold more; any other shape
# is none. Catches: a digest of another length or case taken, a single space
# taken for the separator, an empty name taken.
def test_a_sums_line_is_a_digest_two_spaces_and_a_name() raises:
    var digest = String("0123456789abcdef") * 4
    var line = sums_line(digest + "  hostkeeper-coordinator-1.2.3-linux-x86_64.image.tar").value().copy()
    assert_equal(line.digest, digest)
    assert_equal(line.name, "hostkeeper-coordinator-1.2.3-linux-x86_64.image.tar")
    assert_equal(sums_line(digest + "  a  b").value().name, "a  b")
    assert_false(Bool(sums_line(digest + " a")))
    assert_false(Bool(sums_line(digest + "  ")))
    assert_false(Bool(sums_line(digest)))
    assert_false(Bool(sums_line("")))
    assert_false(Bool(sums_line(String("0123456789ABCDEF") * 4 + "  a")))
    assert_false(Bool(sums_line(String("a") * 63 + "  a")))
    assert_false(Bool(sums_line(String("a") * 65 + "  a")))
    assert_false(Bool(sums_line(String("g") * 64 + "  a")))


# Proves: the signer of hostkeeper's releases is `SIGNER_WORKFLOW` of `REPO`
# on the one ref `SIGNER_REF`, on a hosted runner, under the organisation of
# `REPO`, the workflow's path in the repository, and that its one ref is
# exact (no glob). Catches: a signer that trusts another workflow, ref or
# runner, an exact ref taken from a glob.
def test_the_hostkeeper_signer_is_the_artifacts_workflow_on_main() raises:
    var signer = Signer.hostkeeper()
    assert_equal(signer.repo, "komira-ai/hostkeeper")
    assert_equal(signer.workflow, "komira-ai/hostkeeper/.github/workflows/artifacts.yml")
    assert_equal(signer.signers.organisation, "komira-ai")
    assert_equal(signer.signers.workflow, ".github/workflows/artifacts.yml")
    assert_true(signer.signers.hosted_runner)
    assert_equal(len(signer.signers.refs), 1)
    assert_equal(signer.signers.refs[0], "refs/heads/main")
    assert_equal(signer.exact_ref().value(), "refs/heads/main")
    assert_equal(signer.refs_text(), "refs/heads/main")
    signer.signers.refs.append("refs/tags/*")
    assert_false(Bool(signer.exact_ref()))
    assert_equal(signer.refs_text(), "refs/heads/main or refs/tags/*")
    var glob = Signer.hostkeeper()
    glob.signers.refs[0] = "refs/heads/*"
    assert_false(Bool(glob.exact_ref()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
