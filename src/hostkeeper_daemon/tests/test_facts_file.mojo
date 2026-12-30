# =============================================================================
# test_facts_file.mojo -- the host's facts file: the bytes of the schema 1 object, the write (mode, owner, directory), the write
# only when the content changes, a restarted daemon, and the writes that fail.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/facts_file_tests.rs, all seven tests:
# the_file_is_the_schema_1_object_of_the_design, facts_are_written_whole_with_mode_0644_and_reported,
# the_file_is_rewritten_only_when_its_content_changes, a_restarted_daemon_finds_the_facts_already_written,
# a_file_of_the_wrong_mode_or_owner_is_replaced, a_directory_at_the_path_is_refused_and_the_generation_stays and
# a_write_that_fails_keeps_the_generation_before; and of crates/hostkeeper-daemon/tests/facts_file.rs the one test that does not need
# the heartbeat loop: the_shared_facts_file_is_what_this_writer_renders.
#
# Not ported (they run the heartbeat loop, `Links` and the fake link, which come with the link crate in step H18):
# a_host_writes_the_facts_of_a_reply_and_reports_their_generation, every_daemon_sets_ssh_up (ssh, H23, and the links),
# facts_without_the_advertised_feature_are_not_written and a_probe_source_in_the_links_is_reported_in_the_beats.
#
# Deviations from the Rust: the test that renders a label set builds it sorted by key (`PushedFacts.labels` is a list in key order
# where the Rust holds a `BTreeMap`); the JSON of the odd facts is read back with the package's JSON reader; the log is a `Notes`
# behind an `AlertSink`.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/shared/facts.json` from
# //crates/hostkeeper-daemon:tests/fixtures/shared (the same entry as test_facts_changed.mojo).
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.facts_file import FactsFile, render
from hostkeeper_daemon.link_seam import Label, LinkPlatform, PushedFacts
from hostkeeper_steps._json import parse, req_string
from hostkeeper_steps._sys import chmod, geteuid, join, list_names, lstat, mkdir, read_file, unlink, write_private
from hostkeeper_steps.fakes import Notes, scratch

comptime SHARED = "fixtures/shared/facts.json"
"""The facts file the Rust writer's test holds, staged from the Rust crate."""


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _linux() -> LinkPlatform:
    return LinkPlatform(LinkPlatform.LINUX_X86_64)


# The facts of host web-04 in group web, the labels `az` and `rack` (by key).
def _facts(generation: UInt64, rack: String) -> PushedFacts:
    var labels = List[Label]()
    labels.append(Label("az", "b"))
    labels.append(Label("rack", rack))
    return PushedFacts(generation, "web-04", "web", labels^)


# The inode of the file at `path`: a new one after each write, since a write renames a new file over it.
def _inode(path: String) raises -> UInt64:
    return UInt64(lstat(path).value().inode)


def _mode(path: String) raises -> Int:
    return Int(lstat(path).value().mode)


# Asserts the sink holds `facts` after `apply`; a failure carries what the sink logged.
def _applied(mut sink: FactsFile[AlertSink], log: Notes, facts: PushedFacts) raises:
    if not sink.apply(facts):
        var said = String()
        for line in log.lines():
            said += line + "; "
        raise Error("apply failed: " + said)


def _file_at(path: String, log: Notes) -> FactsFile[AlertSink]:
    return FactsFile(path, _linux(), AlertSink.into(log))


# Proves the file's bytes: the fields in the design's order, the platform the daemon names, the labels by key, and a newline; a
# string that JSON must escape is escaped, and a host with no labels has an empty object.
def test_the_file_is_the_schema_1_object_of_the_design() raises:
    assert_equal(
        _text(render(_facts(3, "r12"), _linux())),
        '{"schema":1,"host_id":"web-04","host_group":"web","platform":"linux-x86_64","labels":{"az":"b","rack":"r12"}}\n',
    )
    var odd = PushedFacts(1, 'a"b\\c', "g\n", List[Label]())
    assert_equal(
        _text(render(odd, LinkPlatform(LinkPlatform.DARWIN_ARM64))),
        '{"schema":1,"host_id":"a\\"b\\\\c","host_group":"g\\n","platform":"darwin-arm64","labels":{}}\n',
    )
    var parsed = parse(_text(render(odd, LinkPlatform(LinkPlatform.LINUX_ARM64))))
    assert_equal(req_string(parsed, "host_id"), 'a"b\\c')
    assert_equal(req_string(parsed, "platform"), "linux-arm64")


# Proves the first facts are written whole, mode 0644, owned by the daemon's user, in a directory the write makes (0755) when it is
# missing, leaving no temporary file; the sink reports no generation before and the generation it wrote after, and says so in its
# log.
def test_facts_are_written_whole_with_mode_0644_and_reported() raises:
    var dir0 = scratch(test_tmpdir(), "facts-write")
    var dir = join(dir0, "var/lib/hostkeeper")
    var path = dir + "/facts.json"
    var log = Notes()
    var sink = _file_at(path, log)
    assert_false(Bool(sink.generation()))
    assert_true(sink.apply(_facts(5, "r12")))
    assert_equal(sink.generation().value(), UInt64(5))
    assert_true(read_file(path) == render(_facts(5, "r12"), _linux()))
    assert_equal(_mode(path), 0o644)
    assert_equal(lstat(path).value().uid, geteuid())
    assert_equal(_mode(dir), 0o755)
    var names = list_names(dir)
    assert_equal(len(names), 1, "no temporary file is left")
    assert_equal(names[0], "facts.json", "no temporary file is left")
    var said = log.lines()
    assert_equal(len(said), 1)
    assert_equal(said[0], "facts generation 5: written to " + path)


# Proves the file is rewritten only when its content changes: facts sent again with another generation and the same values leave the
# file as it is (the same inode, nothing logged) while the sink reports the new generation; changed values replace it.
def test_the_file_is_rewritten_only_when_its_content_changes() raises:
    var dir0 = scratch(test_tmpdir(), "facts-unchanged")
    var path = join(dir0, "facts.json")
    var log = Notes()
    var sink = _file_at(path, log)
    assert_true(sink.apply(_facts(1, "r12")))
    var first = _inode(path)
    assert_true(sink.apply(_facts(2, "r12")))
    assert_equal(_inode(path), first, "the same content is not written again")
    assert_equal(sink.generation().value(), UInt64(2))
    assert_equal(len(log.lines()), 1)

    assert_true(sink.apply(_facts(3, "r13")))
    assert_true(_inode(path) != first)
    assert_true(read_file(path) == render(_facts(3, "r13"), _linux()))
    assert_equal(sink.generation().value(), UInt64(3))
    assert_equal(log.lines()[1], "facts generation 3: written to " + path)


# Proves a daemon that starts beside a file already holding the facts writes nothing when they are sent again: it reports no
# generation until then, and the generation sent after.
def test_a_restarted_daemon_finds_the_facts_already_written() raises:
    var dir0 = scratch(test_tmpdir(), "facts-restart")
    var path = join(dir0, "facts.json")
    var before_log = Notes()
    var before = _file_at(path, before_log)
    assert_true(before.apply(_facts(4, "r12")))
    var first = _inode(path)
    var log = Notes()
    var after = _file_at(path, log)
    assert_false(Bool(after.generation()))
    assert_true(after.apply(_facts(9, "r12")))
    assert_equal(after.generation().value(), UInt64(9))
    assert_equal(_inode(path), first)
    assert_equal(len(log.lines()), 0)


# Proves a file with the same bytes but another mode, or owned by another user than the one the sink writes as, is replaced, so the
# file always ends 0644 and the daemon's.
def test_a_file_of_the_wrong_mode_or_owner_is_replaced() raises:
    var dir0 = scratch(test_tmpdir(), "facts-mode")
    var path = join(dir0, "facts.json")
    var log = Notes()
    var sink = _file_at(path, log)
    assert_true(sink.apply(_facts(1, "r12")))
    chmod(path, 0o600)
    var first = _inode(path)
    assert_true(sink.apply(_facts(1, "r12")))
    assert_true(_inode(path) != first)
    assert_equal(_mode(path), 0o644)
    assert_equal(len(log.lines()), 2)

    var other = FactsFile.owned_by(path, _linux(), geteuid() + 1, AlertSink.into(log))
    var second = _inode(path)
    assert_true(other.apply(_facts(1, "r12")))
    assert_true(_inode(path) != second, "a file another user owns is not left")


# Proves something other than a file at the path is not replaced: the write fails with a line naming the generation, the path and why,
# and the sink keeps reporting the generation before.
def test_a_directory_at_the_path_is_refused_and_the_generation_stays() raises:
    var dir0 = scratch(test_tmpdir(), "facts-dir")
    var path = join(dir0, "facts.json")
    var log = Notes()
    var sink = _file_at(path, log)
    mkdir(path)
    assert_false(sink.apply(_facts(2, "r12")))
    assert_false(Bool(sink.generation()))
    var said = log.lines()
    assert_equal(len(said), 1)
    assert_equal(said[0], "error: facts generation 2 is not written to " + path + ": something other than a file is at its path")
    assert_true(lstat(path).value().kind == FileKind.DIRECTORY)


# Proves a write that fails on the filesystem (the directory cannot be made, a file being where it goes) is logged with the system's
# reason and leaves the generation the sink reported, so the coordinator sends the facts again; the next write that can succeed does.
def test_a_write_that_fails_keeps_the_generation_before() raises:
    var dir0 = scratch(test_tmpdir(), "facts-io")
    var blocker = join(dir0, "lib")
    var path = blocker + "/facts.json"
    var log = Notes()
    var sink = _file_at(path, log)
    write_private(blocker, Span(_bytes("not a directory")))
    assert_false(sink.apply(_facts(3, "r12")))
    assert_false(Bool(sink.generation()))
    var said = log.lines()
    assert_equal(len(said), 1)
    var prefix = "error: facts generation 3 is not written to " + path + ": "
    assert_true(said[0].startswith(prefix), said[0])
    assert_true(said[0].byte_length() > prefix.byte_length(), "the reason is named")

    unlink(blocker)
    assert_true(sink.apply(_facts(4, "r12")))
    assert_equal(sink.generation().value(), UInt64(4))


# Proves the bytes of the committed facts file `tests/fixtures/shared/facts.json`, which the Rust daemon's test reads too, are exactly
# what this writer renders for those facts: the schema 1 object in the design's field order, the labels by key, a line feed at the
# end. Catches a writer whose bytes drift from the file the other implementation is held to.
def test_the_shared_facts_file_is_what_this_writer_renders() raises:
    assert_true(render(_facts(3, "r12"), _linux()) == read_file(SHARED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
