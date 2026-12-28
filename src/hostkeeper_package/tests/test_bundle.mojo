# =============================================================================
# test_bundle.mojo -- the attestation bundle, read for what the verifier is asked to confirm, before anything has
# verified it; and the commit and the ref it names (`CommitId`, `SourceRef` of `ports`).
# =============================================================================
#
# The port of crates/hostkeeper-package/src/bundle_tests.rs; every test is ported, with the same names. serde_json's `json!`
# is a text here: a bundle is built by joining the JSON of its parts, and the statement is the base64 of its text.
#
# File read, staged from //crates/hostkeeper-package:tests/fixtures under `fixtures`:
# fixtures/captured/gh-linux-amd64.sigstore.json (a bundle GitHub's own build produced).
#
# New in the Mojo port: the constants `MAX_BUNDLE_BYTES` and `BUNDLE_SUFFIX`, a bundle that is a JSON value other than
# an object, a certificate list that is empty, and the longest and the shortest of a commit and a ref.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.bundle import BUNDLE_SUFFIX, MAX_BUNDLE_BYTES, BundleInvalid, Facts, read
from hostkeeper_package.fakes import (
    BundleSpec,
    assert_strings,
    base64,
    bundle_json,
    bytes_of,
    certificate,
    statement,
)
from hostkeeper_package.ports import MAX_SOURCE_REF, CommitId, SourceRef
from hostkeeper_package._sys import read_file

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"
comptime OTHER = "fedcba9876543210fedcba9876543210fedcba98"
comptime DIGEST = "ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12"

comptime NO_PAYLOAD = "the bundle has no DSSE payload"
comptime BAD_PAYLOAD = "the DSSE payload is not a JSON statement in base64"
comptime BAD_COMMIT = "the provenance does not name exactly one commit of 40 or 64 hex digits"
comptime NO_CERTIFICATE = "the bundle has no certificate in base64"
comptime NO_REF = "the certificate names no source ref"


def _spec() -> BundleSpec:
    return BundleSpec(
        "example-org",
        "tool",
        ".github/workflows/artifacts.yml",
        "refs/heads/main",
        COMMIT,
        COMMIT,
        "github-hosted",
        "tool.tar",
        DIGEST,
    )


def _certificate_b64() -> String:
    return base64(certificate(_spec()))


def _subject_of(digest_json: String) -> String:
    """The JSON of a `subject` list of one subject whose digest member is `digest_json`."""
    return '[{"name":"tool.tar","digest":' + digest_json + "}]"


def _statement(subject: String, dependencies: String) -> String:
    """A statement of `subject` (the JSON of a list) and `dependencies` (the JSON of the resolved dependencies)."""
    return (
        '{"subject":'
        + subject
        + ',"predicate":{"buildDefinition":{"resolvedDependencies":'
        + dependencies
        + "}}}"
    )


def _statement_of(commits: List[String]) -> String:
    """A statement naming `commits` as the git commits of its resolved dependencies."""
    var dependencies = String("[")
    for i in range(len(commits)):
        if i > 0:
            dependencies += ","
        dependencies += '{"digest":{"gitCommit":"' + commits[i] + '"}}'
    dependencies += "]"
    return _statement(_subject_of('{"sha256":"' + DIGEST + '"}'), dependencies)


def _one(commit: String) -> List[String]:
    var out = List[String]()
    out.append(commit.copy())
    return out^


def _two(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _bundle_of(statement_text: String, certificate: String) -> List[UInt8]:
    """A v0.3 bundle holding `statement_text` and the certificate `certificate` (base64)."""
    var payload = base64(bytes_of(statement_text))
    return bytes_of(
        '{"verificationMaterial":{"certificate":{"rawBytes":"'
        + certificate
        + '"}},"dsseEnvelope":{"payload":"'
        + payload
        + '"}}'
    )


def _refusal(bytes: List[UInt8]) raises -> BundleInvalid:
    """What `read` of `bytes` is refused with; raises when it is read."""
    try:
        _ = read(bytes)
    except e:
        return e.copy()
    raise Error("taken: the bundle was read")


def _refused(bytes: List[UInt8], text: String) raises:
    """`read` of `bytes` is refused with the text `text`, the whole of it."""
    assert_equal(String(_refusal(bytes)), text)


# Proves a bundle of the synthetic spec yields its commit, ref and subject digest. Catches a reader that takes the commit
# from the certificate or loses the subjects.
def test_a_bundle_yields_its_commit_ref_and_subjects() raises:
    var facts = read(bytes_of(bundle_json(_spec())))
    assert_true(facts.commit == CommitId.new(COMMIT).value())
    assert_true(facts.source_ref == SourceRef.new("refs/heads/main").value())
    assert_strings(facts.subjects, _one(DIGEST))


# Proves subject digests are lower-cased, and `lists` matches the lower-case digest only. Catches a comparison that is
# case sensitive on the bundle's side or matches any digest.
def test_subject_digests_are_lowered_and_listed() raises:
    var upper = String(DIGEST).upper()
    var spec = _spec()
    spec.subject_sha256 = upper.copy()
    var facts = read(bytes_of(bundle_json(spec)))
    assert_strings(facts.subjects, _one(DIGEST))
    assert_true(facts.lists(DIGEST))
    assert_false(facts.lists(String("0") * 64))
    assert_false(facts.lists(upper))


# Proves the certificate is read from the chain of a v0.1 or v0.2 bundle, and the chain is the fallback when the v0.3
# place does not hold text. Catches a reader that knows only the v0.3 location.
def test_the_certificate_is_read_from_the_older_chain_location() raises:
    var payload = base64(bytes_of(statement(_spec())))
    var chain = (
        '{"verificationMaterial":{"x509CertificateChain":{"certificates":[{"rawBytes":"'
        + _certificate_b64()
        + '"}]}},"dsseEnvelope":{"payload":"'
        + payload
        + '"}}'
    )
    var facts = read(bytes_of(chain))
    assert_equal(facts.source_ref.as_str(), "refs/heads/main")

    var both = (
        '{"verificationMaterial":{"certificate":{"rawBytes":5},"x509CertificateChain":{"certificates":[{"rawBytes":"'
        + _certificate_b64()
        + '"}]}},"dsseEnvelope":{"payload":"'
        + payload
        + '"}}'
    )
    var fallback = read(bytes_of(both))
    assert_equal(fallback.commit.as_str(), COMMIT)


# Proves text that is not JSON is refused. Catches a reader that fails some other way or reports a later, misleading
# reason.
def test_text_that_is_not_json_is_refused() raises:
    _refused(bytes_of("not json"), "the bundle is not JSON")


# Proves a bundle with no DSSE payload string is refused. Catches a reader that treats a missing or non-text payload as an
# empty statement.
def test_a_bundle_without_a_payload_is_refused() raises:
    _refused(bytes_of("{}"), NO_PAYLOAD)
    _refused(bytes_of('{"dsseEnvelope":{"payload":5}}'), NO_PAYLOAD)
    _refused(bytes_of("[1]"), NO_PAYLOAD)


# Proves a payload that is not base64, or not JSON once decoded, is refused. Catches a reader that accepts an undecodable
# statement.
def test_a_payload_that_is_not_a_base64_json_statement_is_refused() raises:
    _refused(bytes_of('{"dsseEnvelope":{"payload":"!!!"}}'), BAD_PAYLOAD)
    _refused(bytes_of('{"dsseEnvelope":{"payload":"' + base64(bytes_of("plain text")) + '"}}'), BAD_PAYLOAD)


# Proves a statement with no resolved dependencies, none with a commit, or two different commits has no one commit.
# Catches a reader that picks the first of several commits or invents one.
def test_a_statement_without_exactly_one_commit_is_refused() raises:
    var certificate = _certificate_b64()
    _refused(_bundle_of('{"subject":[]}', certificate), BAD_COMMIT)
    _refused(_bundle_of(_statement_of(List[String]()), certificate), BAD_COMMIT)
    var odd = _statement(
        _subject_of('{"sha256":"' + DIGEST + '"}'),
        '[{"uri":"x"},{"digest":{"gitCommit":5}}]',
    )
    _refused(_bundle_of(odd, certificate), BAD_COMMIT)
    _refused(_bundle_of(_statement_of(_two(COMMIT, OTHER)), certificate), BAD_COMMIT)


# Proves the same commit named twice is one commit, and dependencies without a commit are ignored. Catches a reader that
# counts entries rather than distinct commits.
def test_the_same_commit_twice_is_accepted() raises:
    var twice = _statement(
        _subject_of('{"sha256":"' + DIGEST + '"}'),
        '[{"digest":{"gitCommit":"'
        + COMMIT
        + '"}},{"digest":{"gitCommit":"'
        + COMMIT
        + '"}},{"uri":"no digest"}]',
    )
    var facts = read(_bundle_of(twice, _certificate_b64()))
    assert_equal(facts.commit.as_str(), COMMIT)


# Proves a commit that is not 40 or 64 lower-case hex digits is refused and a 64-digit one is accepted. Catches a reader
# that passes a malformed commit on to the verifier.
def test_a_commit_that_is_not_lower_case_hex_is_refused() raises:
    var certificate = _certificate_b64()
    var bad = List[String]()
    bad.append(String(COMMIT).upper())
    bad.append("abc")
    bad.append(String(COMMIT[byte=1:]))
    bad.append("zz")
    for i in range(len(bad)):
        _refused(_bundle_of(_statement_of(_one(bad[i])), certificate), BAD_COMMIT)
    var long = String("a") * 64
    var facts = read(_bundle_of(_statement_of(_one(long)), certificate))
    assert_equal(facts.commit.as_str(), long)


# Proves a bundle with no certificate, or one that is not base64, is refused. Catches a reader that goes on without a
# certificate.
def test_a_missing_or_undecodable_certificate_is_refused() raises:
    var statement_text = _statement_of(_one(COMMIT))
    var payload = base64(bytes_of(statement_text))
    _refused(bytes_of('{"dsseEnvelope":{"payload":"' + payload + '"}}'), NO_CERTIFICATE)
    _refused(_bundle_of(statement_text, "!!!"), NO_CERTIFICATE)
    var empty_chain = (
        '{"verificationMaterial":{"x509CertificateChain":{"certificates":[]}},"dsseEnvelope":{"payload":"' + payload + '"}}'
    )
    _refused(bytes_of(empty_chain), NO_CERTIFICATE)


# Proves a certificate with no source ref extension, or with a ref that is not a valid ref, is refused. Catches a reader
# that passes an unchecked ref on to the verifier as an argument.
def test_a_certificate_without_a_valid_ref_is_refused() raises:
    var statement_text = _statement_of(_one(COMMIT))
    _refused(_bundle_of(statement_text, base64(bytes_of("junk"))), NO_REF)
    var bad = List[String]()
    bad.append("refs/heads/../x")
    bad.append("main")
    for i in range(len(bad)):
        var spec = _spec()
        spec.source_ref = bad[i].copy()
        _refused(_bundle_of(statement_text, base64(certificate(spec))), NO_REF)


# Proves a statement with no subject list gives no subjects and is still read, and subjects without a text SHA-256 are
# left out. Catches a reader that refuses a statement for lacking subjects or lists a non-digest.
def test_a_statement_without_subjects_still_reads() raises:
    var dependencies = '[{"digest":{"gitCommit":"' + COMMIT + '"}}]'
    var odd = _statement('[{"name":"a"},{"digest":{"sha256":7}}]', dependencies)
    var facts = read(_bundle_of(odd, _certificate_b64()))
    assert_equal(len(facts.subjects), 0)

    var none = (
        '{"predicate":{"buildDefinition":{"resolvedDependencies":' + dependencies + "}}}"
    )
    var without = read(_bundle_of(none, _certificate_b64()))
    assert_equal(len(without.subjects), 0)
    assert_false(without.lists(DIGEST))


# Proves commits of 40 and 64 lower-case hex digits are accepted and anything else is refused. Catches a length or
# alphabet check that is off by one.
def test_commit_ids_are_40_or_64_lower_case_hex_digits() raises:
    var good = List[String]()
    good.append(COMMIT)
    good.append(String("9") * 64)
    for i in range(len(good)):
        assert_equal(CommitId.new(good[i]).value().as_str(), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append(String(COMMIT[byte=1:]))
    bad.append(String(COMMIT) + "0")
    bad.append(String(COMMIT).upper())
    bad.append(String("g") * 40)
    bad.append(String("a") * 63)
    bad.append(String("a") * 65)
    for i in range(len(bad)):
        assert_false(Bool(CommitId.new(bad[i])), bad[i])


# Proves plain refs under `refs/` are accepted, with the length limit at 256 bytes. Catches a ref grammar that refuses a
# real tag or branch, or a limit that is off by one.
def test_plain_refs_are_accepted() raises:
    assert_equal(MAX_SOURCE_REF, 256)
    var longest = "refs/" + String("a") * 251
    assert_equal(longest.byte_length(), 256)
    var good = List[String]()
    good.append("refs/tags/v1.2.3")
    good.append("refs/heads/release/1.2")
    good.append("refs/tags/v1+build")
    good.append("refs/heads/a_b-c")
    good.append(longest)
    for i in range(len(good)):
        assert_equal(SourceRef.new(good[i]).value().as_str(), good[i])


# Proves text that could be a path trick, an option, or not a ref is refused. Catches a ref passed to the verifier as an
# argument that could mean something else.
def test_refs_that_could_mean_something_else_are_refused() raises:
    var too_long = "refs/" + String("a") * 252
    var bad = List[String]()
    bad.append("")
    bad.append("refs/")
    bad.append("refs//a")
    bad.append("refs/a/")
    bad.append("refs/./a")
    bad.append("refs/../a")
    bad.append("heads/main")
    bad.append("-refs/x")
    bad.append("refs/a b")
    bad.append("refs/a\nb")
    bad.append("refs")
    bad.append(too_long)
    for i in range(len(bad)):
        assert_false(Bool(SourceRef.new(bad[i])), bad[i])


# Proves a bundle captured from GitHub for a public release asset (`cli/cli` v2.103.3, the Linux amd64 archive) yields its
# recorded commit, the certificate's source ref and the asset's digest among its subjects, read offline from a v0.3 bundle
# that no hostkeeper code produced. Catches a reader that agrees only with the synthetic bundles of the tests' helpers,
# such as one that expects a certificate or provenance layout the real producer does not write.
def test_a_captured_github_bundle_yields_its_commit_ref_and_subjects() raises:
    var captured = read_file("fixtures/captured/gh-linux-amd64.sigstore.json")
    var facts = read(captured)
    assert_equal(facts.commit.as_str(), "63837fb778d6a39f02be0ce76ff89f2bc8d74bdc")
    assert_equal(facts.source_ref.as_str(), "refs/heads/trunk")
    assert_equal(len(facts.subjects), 21)
    assert_true(facts.lists("4c806978ffce1cec70853302a56d70ac6da4f19bae7adca4e1a8ab00633dd91d"))
    assert_false(facts.lists(DIGEST))


# Proves what a bundle lacks is shown as the text that names it, for the log of a caller outside this package. Catches a
# refusal shown as its type's name instead of the part the bundle lacks.
def test_a_bundle_refusal_shows_the_part_it_lacks() raises:
    var refusal = _refusal(bytes_of("not json"))
    assert_equal(String(refusal), "the bundle is not JSON")
    assert_true(refusal == BundleInvalid("the bundle is not JSON"))
    assert_false(refusal == BundleInvalid(NO_PAYLOAD))


# Proves a bundle is at most a mebibyte and a package's bundle is at its URL with `.sigstore.json` appended. Catches a
# limit or a suffix changed by accident (one constant, so another place is one change).
def test_the_bundle_limit_and_suffix() raises:
    assert_equal(MAX_BUNDLE_BYTES, UInt64(1048576))
    assert_equal(BUNDLE_SUFFIX, ".sigstore.json")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
