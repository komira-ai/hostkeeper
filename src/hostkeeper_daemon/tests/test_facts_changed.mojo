# =============================================================================
# test_facts_changed.mojo -- facts.json is written only when its bytes change, and its bytes are the ones the Rust writer
# renders (the shared fixture).
# =============================================================================
#
# New in the Mojo port (design 2.2, step H20: "facts.json written only when its bytes change", "shared fixtures read by both
# languages"). The Rust daemon holds the same in crates/hostkeeper-daemon/src/facts_file_tests.rs
# (`the_file_is_rewritten_only_when_its_content_changes`, `a_restarted_daemon_finds_the_facts_already_written`), which test_facts_file.mojo
# ports; these tests hold the rule on its own, by what the disk shows (the inode of the file, which a write replaces by renaming a new
# file over it) and by what the sink logs, and read the fixture
# `crates/hostkeeper-daemon/tests/fixtures/shared/facts.json`, which the Rust test
# `the_shared_facts_file_is_what_this_writer_renders` (tests/facts_file.rs) holds to the Rust writer byte for byte.
#
# Ported: the three tests below, all new: the_shared_facts_fixture_is_what_this_writer_renders,
# facts_are_written_only_when_their_bytes_change, a_file_the_rust_writer_left_is_not_written_again. Not ported: nothing.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/shared/facts.json` from
# //crates/hostkeeper-daemon:tests/fixtures/shared.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink, Log
from hostkeeper_daemon.facts_file import FactsFile, render
from hostkeeper_daemon.link_seam import Label, LinkPlatform, PushedFacts

from hostkeeper_steps._sys import chmod, join, lstat, read_file
from hostkeeper_steps.fakes import Notes, scratch

comptime SHARED = "fixtures/shared/facts.json"
"""The facts file the Rust writer's test holds, staged from the Rust crate."""


def _platform() -> LinkPlatform:
    return LinkPlatform(LinkPlatform.LINUX_X86_64)


def _facts(generation: UInt64, rack: String) -> PushedFacts:
    """The facts of host web-04 in group web, with the labels `rack` and `az`, as the Rust tests build them."""
    var labels = List[Label]()
    labels.append(Label("az", "b"))
    labels.append(Label("rack", rack))
    return PushedFacts(generation, "web-04", "web", labels^)


def _applied[L: Log](mut sink: FactsFile[L], log: Notes, facts: PushedFacts) raises:
    """Asserts the sink holds `facts` after `apply`; a failure carries what the sink logged, so the cause is seen."""
    if not sink.apply(facts):
        var said = String()
        for line in log.lines():
            said += line + "; "
        raise Error("apply failed: " + said)


def _inode(path: String) raises -> UInt64:
    """The inode of the file at `path`: a new one after each write."""
    return UInt64(lstat(path).value().inode)


# Proves the bytes the Mojo writer renders for the facts of the shared fixture are the bytes of the fixture the Rust writer's test
# holds (schema 1, the design's field order, the labels by key, a line feed at the end), and that a file the sink writes holds the
# same bytes. Catches a writer whose bytes drift from the other implementation's: a reordered field, an unsorted label, a missing
# line feed.
def test_the_shared_facts_fixture_is_what_this_writer_renders() raises:
    var fixture = read_file(SHARED)
    assert_true(render(_facts(3, "r12"), _platform()) == fixture)
    assert_equal(String(unsafe_from_utf8=Span(fixture)), '{"schema":1,"host_id":"web-04","host_group":"web","platform":"linux-x86_64","labels":{"az":"b","rack":"r12"}}\n')

    var dir = scratch(test_tmpdir(), "facts_shared")
    var path = join(dir, "facts.json")
    var said = Notes()
    var sink = FactsFile(path, _platform(), AlertSink.into(said))
    _applied(sink, said, _facts(3, "r12"))
    assert_true(read_file(path) == fixture)


# Proves the file is written only when its bytes change: the same facts sent again with another generation leave the file as it is
# (the same inode, nothing logged) while the sink reports the new generation, and changed values replace it with the rendered bytes
# and log the write. Catches a sink that rewrites a file whose bytes are the same, or leaves one whose bytes differ.
def test_facts_are_written_only_when_their_bytes_change() raises:
    var dir = scratch(test_tmpdir(), "facts_changed")
    var path = join(dir, "facts.json")
    var log = Notes()
    var sink = FactsFile(path, _platform(), AlertSink.into(log))
    assert_false(Bool(sink.generation()))
    _applied(sink, log, _facts(1, "r12"))
    var first = _inode(path)
    assert_equal(len(log.lines()), 1)
    assert_equal(log.lines()[0], "facts generation 1: written to " + path)

    _applied(sink, log, _facts(2, "r12"))
    assert_equal(_inode(path), first)
    assert_equal(sink.generation().value(), UInt64(2))
    assert_equal(len(log.lines()), 1)
    assert_true(read_file(path) == render(_facts(1, "r12"), _platform()))

    _applied(sink, log, _facts(3, "r13"))
    assert_true(_inode(path) != first)
    assert_true(read_file(path) == render(_facts(3, "r13"), _platform()))
    assert_equal(sink.generation().value(), UInt64(3))
    assert_equal(len(log.lines()), 2)
    assert_equal(log.lines()[1], "facts generation 3: written to " + path)


# Proves a daemon that starts beside a file holding the bytes of the shared fixture (as the Rust daemon left it) writes nothing when
# those facts are sent: the sink reports no generation until then, and the generation sent after, the inode and the bytes are
# those of the file found, and nothing is logged; facts that differ replace it. Catches a restarted daemon that rewrites the file
# a daemon of the other language wrote.
def test_a_file_the_rust_writer_left_is_not_written_again() raises:
    var dir = scratch(test_tmpdir(), "facts_found")
    var path = join(dir, "facts.json")
    var fixture = read_file(SHARED)
    with open(path, "w") as f:
        f.write(String(unsafe_from_utf8=Span(fixture)))
    chmod(path, 0o644)
    var found = _inode(path)

    var log = Notes()
    var sink = FactsFile(path, _platform(), AlertSink.into(log))
    assert_false(Bool(sink.generation()))
    _applied(sink, log, _facts(9, "r12"))
    assert_equal(sink.generation().value(), UInt64(9))
    assert_equal(_inode(path), found)
    assert_true(read_file(path) == fixture)
    assert_equal(len(log.lines()), 0)

    _applied(sink, log, _facts(10, "r99"))
    assert_true(_inode(path) != found)
    assert_equal(len(log.lines()), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
