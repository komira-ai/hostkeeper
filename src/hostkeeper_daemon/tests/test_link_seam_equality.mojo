# =============================================================================
# test_link_seam_equality.mojo -- what a host reports of the repositories it holds: two reports are equal when the generation, the
# digest and the refused set are.
# =============================================================================
#
# Behaviour tests of `RepositoryRefusal` and `RepositoriesReport` of link_seam.mojo, the stand-ins of crates/hostkeeper-link's
# types (derived `PartialEq` there; H18's constructors replace them, komira-ai/hostkeeper#709).
#
# Not ported: none (the Rust derives the equality).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.link_seam import LinkPlatform, RepositoriesReport, RepositoryRefusal


def _report(generation: UInt64, digest: String, refused: Optional[RepositoryRefusal]) -> RepositoriesReport:
    return RepositoriesReport(generation, digest, refused.copy())


# Proves two refusals are equal only when the generation, the digest and the reason all are, and `!=` says the opposite. Catches
# an equality that compares the generation alone, which would tell a coordinator that a set was refused for the reason of another.
def test_refusals_are_equal_when_every_part_is() raises:
    var base = RepositoryRefusal(UInt64(4), "sha256:aa", "not a repository set")
    assert_true(base == RepositoryRefusal(UInt64(4), "sha256:aa", "not a repository set"))
    assert_false(base != RepositoryRefusal(UInt64(4), "sha256:aa", "not a repository set"))
    assert_true(base != RepositoryRefusal(UInt64(5), "sha256:aa", "not a repository set"))
    assert_true(base != RepositoryRefusal(UInt64(4), "sha256:bb", "not a repository set"))
    assert_true(base != RepositoryRefusal(UInt64(4), "sha256:aa", "another reason"))


# Proves two reports are equal when their generation, digest and refusal are, and unequal when any one differs: a refusal held by
# one and not the other, or two different refusals, make them unequal. Catches a report whose refusal is left out of the compare,
# so a newly refused set is never reported again.
def test_reports_are_equal_when_generation_digest_and_refusal_are() raises:
    var refusal = Optional[RepositoryRefusal](RepositoryRefusal(UInt64(5), "sha256:bb", "bad key"))
    var none = Optional[RepositoryRefusal]()
    assert_true(_report(UInt64(4), "sha256:aa", none) == _report(UInt64(4), "sha256:aa", none))
    assert_true(_report(UInt64(4), "sha256:aa", refusal) == _report(UInt64(4), "sha256:aa", refusal))

    assert_true(_report(UInt64(4), "sha256:aa", none) != _report(UInt64(5), "sha256:aa", none))
    assert_true(_report(UInt64(4), "sha256:aa", none) != _report(UInt64(4), "sha256:bb", none))
    assert_true(_report(UInt64(4), "sha256:aa", none) != _report(UInt64(4), "sha256:aa", refusal))
    assert_true(_report(UInt64(4), "sha256:aa", refusal) != _report(UInt64(4), "sha256:aa", none))
    var other = Optional[RepositoryRefusal](RepositoryRefusal(UInt64(5), "sha256:bb", "another key"))
    assert_true(_report(UInt64(4), "sha256:aa", refusal) != _report(UInt64(4), "sha256:aa", other))
    assert_false(_report(UInt64(4), "sha256:aa", refusal) != _report(UInt64(4), "sha256:aa", refusal))


# Proves the link names its three platforms as the coordinator spells them, and the platforms compare by kind. Catches a Mac
# named `macos-arm64` as the config spells it, which the coordinator does not know.
def test_the_link_spells_its_platforms_as_the_coordinator_does() raises:
    assert_equal(LinkPlatform(LinkPlatform.LINUX_X86_64).as_str(), "linux-x86_64")
    assert_equal(LinkPlatform(LinkPlatform.LINUX_ARM64).as_str(), "linux-arm64")
    assert_equal(LinkPlatform(LinkPlatform.DARWIN_ARM64).as_str(), "darwin-arm64")
    assert_true(LinkPlatform(LinkPlatform.LINUX_ARM64) == LinkPlatform(LinkPlatform.LINUX_ARM64))
    assert_true(LinkPlatform(LinkPlatform.LINUX_ARM64) != LinkPlatform(LinkPlatform.DARWIN_ARM64))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
