# =============================================================================
# test_bundle_fixtures.mojo -- the committed attestation bundles under tests/fixtures/ of the Rust crate: each is byte
# for byte what the generator of the tests (`fakes.bundle_json`) makes of its specification, each parses, and each is
# accepted or refused for the reason the fixtures' README names.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-package/src/fixtures_tests.rs,
# `fixture_bundles_parse_and_the_bad_ones_are_rejected_for_the_reason_the_readme_names`: the files, the generator, the
# reader and the README table. The verdict of the real verifier with a fake `gh` (its second half, and
# `gh_refuses_a_bundle_path_without_a_json_extension` and `no_repository_to_service_comparison_exists`) needs the `gh`
# adapter, which another test file ports with the adapter: the reason of a row that `gh` gives is checked here against the
# README alone, and the two rows that are refused before `gh` runs (the digest check and the ref check) are proved here
# with the reader and the configured signer.
#
# Files read, staged from //crates/hostkeeper-package:tests/fixtures under `fixtures`: README.md, good.tar.zst and the
# eight *.sigstore.json bundles.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import TrustedSigners

from hostkeeper_package.bundle import read
from hostkeeper_package.fakes import (
    BundleSpec,
    assert_strings,
    bundle_json,
    bytes_of,
    sha256_hex,
    signers,
)
from hostkeeper_package._sys import list_names, read_file, read_text

comptime ARCHIVE = "the archive the fixture bundles attest\n"
comptime ARCHIVE_SHA256 = "0945ab7be8afba90be37c6f80edcac4bc03ef09e31a0c4d616b19541e50de412"
comptime OTHER_SHA256 = "06731cc028fadef66cec9b104b1753ff425ebec9c04d181fd36cc8d5ceb679fc"
comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"
comptime OTHER_COMMIT = "89abcdef0123456789abcdef0123456789abcdef"
comptime WORKFLOW = ".github/workflows/artifacts.yml"

comptime DIGEST_CHECK = "the digest check before gh"
comptime REF_CHECK = "the ref refs/tags/v1.2.3 matches none of the trusted signer's refs"


struct Fixture(Copyable, Movable):
    """One fixture: its file, what it was made from, and the reason the README's last column gives."""

    var file: String
    var spec: BundleSpec
    var reason: String

    def __init__(out self, file: String, var spec: BundleSpec, reason: String):
        self.file = file.copy()
        self.spec = spec^
        self.reason = reason.copy()


def _good() -> BundleSpec:
    return BundleSpec(
        "example-org",
        "tool-a",
        WORKFLOW,
        "refs/heads/main",
        COMMIT,
        COMMIT,
        "github-hosted",
        "good.tar.zst",
        ARCHIVE_SHA256,
    )


def _fixtures() -> List[Fixture]:
    """Every fixture, in the order of their names. A new file needs a row here and in the README."""
    var out = List[Fixture]()

    var differs = _good()
    differs.provenance_commit = String(OTHER_COMMIT)
    out.append(Fixture("commit-differs.sigstore.json", differs^, "gh: --source-digest"))

    var tag = _good()
    tag.source_ref = "refs/tags/v1.2.3"
    out.append(Fixture("disallowed-ref.sigstore.json", tag^, REF_CHECK))

    var embedded = _good()
    embedded.workflow = ".github/workflows/artifacts.yml@other.example"
    out.append(Fixture("embedded-at-workflow.sigstore.json", embedded^, "gh: --cert-identity-regex"))

    out.append(Fixture("good.sigstore.json", _good(), "accepted"))

    var other_bytes = _good()
    other_bytes.subject_sha256 = String(OTHER_SHA256)
    out.append(Fixture("other-bytes.sigstore.json", other_bytes^, DIGEST_CHECK))

    var other_org = _good()
    other_org.organisation = "other-org"
    out.append(Fixture("other-organisation.sigstore.json", other_org^, "gh: --owner"))

    var other_workflow = _good()
    other_workflow.workflow = ".github/workflows/release.yml"
    out.append(Fixture("other-workflow.sigstore.json", other_workflow^, "gh: --cert-identity-regex"))

    var hosted = _good()
    hosted.runner = "self-hosted"
    out.append(Fixture("self-hosted.sigstore.json", hosted^, "gh: --deny-self-hosted-runners"))
    return out^


def _configured() -> TrustedSigners:
    """The configured signer of the fixtures' README."""
    var refs = List[String]()
    refs.append("refs/heads/main")
    return signers("example-org", WORKFLOW, refs)


struct _Row(Copyable, Movable):
    var file: String
    var reason: String

    def __init__(out self, file: String, reason: String):
        self.file = file.copy()
        self.reason = reason.copy()


def _readme_rows() raises -> List[_Row]:
    """The rows of the fixtures' README table: each file and its last column."""
    var text = read_text("fixtures/README.md")
    var out = List[_Row]()
    for line in text.split("\n"):
        var row = String(line)
        if not row.startswith("| `"):
            continue
        var cells = row[byte=3:].split(" | ")
        var first = String(cells[0])
        var last = String(cells[len(cells) - 1])
        if not first.endswith("`") or not last.endswith(" |"):
            continue
        out.append(
            _Row(
                String(first[byte=0 : first.byte_length() - 1]),
                String(last[byte=0 : last.byte_length() - 2]),
            )
        )
    return out^


# Proves the archive of the fixtures is the 39 bytes the README names, with the SHA-256 the tests use for it and for the
# other bytes. Catches an archive or a digest that changed under the bundles that attest it.
def test_the_fixture_archive_is_the_one_the_bundles_attest() raises:
    var archive = read_file("fixtures/good.tar.zst")
    assert_equal(len(archive), 39)
    assert_equal(read_text("fixtures/good.tar.zst"), ARCHIVE)
    assert_equal(sha256_hex(archive), ARCHIVE_SHA256)
    assert_equal(sha256_hex(bytes_of("other bytes than the archive\n")), OTHER_SHA256)


# Proves each fixture is byte for byte the generator's output for its specification, parses, and says what its
# specification says: the commit of the provenance, the ref, the subject. Catches a fixture that no longer is what the
# generator makes, and a reader that disagrees with the generator.
def test_each_fixture_is_the_generators_output_and_parses_to_its_specification() raises:
    var fixtures = _fixtures()
    for i in range(len(fixtures)):
        var file = fixtures[i].file.copy()
        var text = read_text("fixtures/" + file)
        assert_equal(text, bundle_json(fixtures[i].spec), file)
        var facts = read(read_file("fixtures/" + file))
        assert_equal(facts.commit.as_str(), fixtures[i].spec.provenance_commit, file)
        assert_equal(facts.source_ref.as_str(), fixtures[i].spec.source_ref, file)
        var subjects = List[String]()
        subjects.append(fixtures[i].spec.subject_sha256.copy())
        assert_strings(facts.subjects, subjects)


# Proves the two bad bundles that are refused before `gh` runs are refused by the check the README names: the bundle of
# other bytes does not list the archive's digest (the digest check), and the bundle made on a tag has a ref the configured
# signer does not allow; every other bundle passes both checks. Catches a fixture that stands for one defect and shows
# another.
def test_the_checks_before_gh_hold_for_exactly_the_rows_that_name_them() raises:
    var fixtures = _fixtures()
    var signer = _configured()
    for i in range(len(fixtures)):
        var file = fixtures[i].file.copy()
        var facts = read(read_file("fixtures/" + file))
        var lists = facts.lists(ARCHIVE_SHA256)
        var allowed = signer.allows_ref(facts.source_ref.as_str())
        assert_equal(lists, fixtures[i].reason != DIGEST_CHECK, file)
        assert_equal(allowed, fixtures[i].reason != REF_CHECK, file)


# Proves the README's table has one row for each fixture with the reason the tests expect, and the directory holds no
# bundle the table and the tests do not name. Catches a README line missing for a new fixture, a fixture missing for a
# line, and a reason that drifted from the table.
def test_the_readme_names_every_fixture_with_its_reason() raises:
    var fixtures = _fixtures()
    var rows = _readme_rows()
    assert_equal(len(rows), len(fixtures))
    for i in range(len(fixtures)):
        var found = False
        for j in range(len(rows)):
            if rows[j].file == fixtures[i].file:
                found = True
                assert_equal(rows[j].reason, fixtures[i].reason, fixtures[i].file)
        assert_true(found, fixtures[i].file)

    var on_disk = List[String]()
    var names = list_names("fixtures")
    for i in range(len(names)):
        if names[i].endswith(".sigstore.json"):
            on_disk.append(names[i].copy())
    var named = List[String]()
    for i in range(len(fixtures)):
        named.append(fixtures[i].file.copy())
    assert_strings(on_disk, named)


# Proves the README table reader takes the first and the last cell of a row and leaves every other line. Catches a table
# reader that fails on the prose around the table.
def test_the_readme_has_prose_around_the_table() raises:
    var text = read_text("fixtures/README.md")
    assert_true(text.startswith("# Attestation bundle fixtures"))
    assert_false(len(_readme_rows()) == 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
