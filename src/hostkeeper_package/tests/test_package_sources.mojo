# =============================================================================
# test_package_sources.mojo -- no signer is written into the code.
# =============================================================================
#
# The port of `no_signer_constant_exists_in_the_crate` of crates/hostkeeper-package/src/crate_tests.rs, with the same name.
# The Rust test scans every non-test source of the crate; this one scans the modules of this package that are the
# subject of this file: failure, der, stores, stage, entry, ports and bundle (the network and `gh` adapters add their own
# modules to a scan of their own, in their own test file). The check is also run on a text that breaks it.
#
# Files read, staged from the package's own sources under sources/<module>.mojo (target
# //src/hostkeeper_package:hostkeeper_package/<module>.mojo): the seven modules above.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import read_text


def _modules() -> List[String]:
    var out = List[String]()
    out.append("failure")
    out.append("der")
    out.append("stores")
    out.append("stage")
    out.append("entry")
    out.append("ports")
    out.append("bundle")
    return out^


def _literals() -> List[String]:
    """The strings that would pin a signer in the code."""
    var out = List[String]()
    out.append("komira-ai")
    out.append(".github/workflows")
    return out^


def _signer_literals(text: String) -> List[String]:
    """The signer strings `text` holds."""
    var out = List[String]()
    var literals = _literals()
    for i in range(len(literals)):
        if literals[i] in text:
            out.append(literals[i].copy())
    return out^


# Proves no source of the package holds an organisation, a repository or a workflow, so the signer is only ever the
# daemon config's, and that the check itself finds a source that does. Catches a signer written into the code.
def test_no_signer_constant_exists_in_the_package() raises:
    var modules = _modules()
    for i in range(len(modules)):
        var text = read_text("sources/" + modules[i] + ".mojo")
        assert_true(text.byte_length() > 0, modules[i] + ": the scan saw no source")
        assert_equal(len(_signer_literals(text)), 0, modules[i])
    var pinned = String('comptime REPO = "komira-ai/kbf"\ncomptime W = "x/.github/workflows/a.yml"\n')
    var found = _signer_literals(pinned)
    var literals = _literals()
    assert_equal(len(found), 2)
    assert_equal(found[0], literals[0])
    assert_equal(found[1], literals[1])
    assert_equal(len(_signer_literals("a source with neither")), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
