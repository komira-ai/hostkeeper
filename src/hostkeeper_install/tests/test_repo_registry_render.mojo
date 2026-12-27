# =============================================================================
# test_repo_registry_render.mojo -- `hostkeeper_release.render` against the loader.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/registry_render.rs (its one test, under the same
# name): the files the coordinator's set renders for a host are a directory
# `load_with_keyrings` accepts (packages-repositories.md sections 3.1 and 3.2), so a pushed set
# the daemon writes is one it loads. `render` is `hostkeeper_release.render`, the entry is the
# generated `hostkeeper_proto.release.Repository`.
#
# New in the Mojo port: nothing.
#
# No fixture file is read.
# =============================================================================

from hostkeeper_proto.release import Repository
from hostkeeper_release import MIRROR_DIR, render
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_config import load_with_keyrings


def _bytes(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _entry(name: String, suites: List[String], keyring: List[UInt8]) -> Repository:
    var components = List[String]()
    components.append("main")
    components.append("contrib")
    return Repository(
        name,
        "apt",
        "https://repo.example.com/debian",
        suites.copy(),
        components^,
        List[String](),
        keyring.copy(),
        String(),
        String(),
        List[UInt8](),
        String(),
    )


def _write_rendered(dir: String, entries: List[Repository]) raises:
    for file in render(entries, dir, MIRROR_DIR):
        var path = join(dir, file.name)
        write_private(path, Span(file.bytes))
        chmod(path, 0o644)


# Proves the files `render` makes, written 0644 in a 0755 directory its owner owns, load: each
# suite is an entry named `<name>-<suite>`, its components in order, its keyring under the
# directory `render` was given, and the bytes the loader read are the entry's keyring.
# Catches a renderer and a loader that disagree on the file names, the Signed-By path or the
# order of the components, so a set the daemon wrote would stop its next start.
def test_rendered_files_load_as_one_entry_per_channel_with_the_entrys_keyring() raises:
    var dir = join(scratch(test_tmpdir(), "registry_render"), "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    var komira_suites = List[String]()
    komira_suites.append("testing")
    komira_suites.append("stable")
    var other_suites = List[String]()
    other_suites.append("main")
    var komira = _entry("komira", komira_suites, _bytes([0x99, 0x01, 0x0D, 0x04, 0x00]))
    var other = _entry("other", other_suites, _bytes([0x98, 0x0A, 0xFF, 0x01]))
    var entries = List[Repository]()
    entries.append(komira.copy())
    entries.append(other.copy())
    _write_rendered(dir, entries)
    var loaded = load_with_keyrings(dir, dir, geteuid())
    var names = List[String]()
    names.append("komira-stable")
    names.append("komira-testing")
    names.append("other-main")
    assert_equal(len(loaded.repositories.names()), 3)
    for name in names:
        var found = loaded.repositories.get(name).value().copy()
        var stem = name.split("-")[0]
        assert_equal(found.keyring, join(dir, String(stem) + ".gpg"))
        assert_equal(found.uri, "https://repo.example.com/debian")
        assert_equal(len(found.components), 2)
        assert_equal(found.components[0], "main")
        assert_equal(found.components[1], "contrib")
    assert_true(not Bool(loaded.repositories.get("komira")))
    assert_equal(len(loaded.keyrings), 2)
    assert_equal(loaded.keyrings[0].path, join(dir, "komira.gpg"))
    assert_true(loaded.keyrings[0].bytes == komira.keyring)
    assert_equal(loaded.keyrings[1].path, join(dir, "other.gpg"))
    assert_true(loaded.keyrings[1].bytes == other.keyring)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
