# =============================================================================
# test_repo_edges.mojo -- the edges of the repository installer's values and readers the other tests of it do not reach: what
# makes two runs, outputs, stanzas or drifts unequal, a host with no mirror, a record whose member has the wrong type, a dpkg
# status line with no field, a configuration entry given twice, and the numbers and paths of the readers.
# =============================================================================
#
# New in the Mojo port: the Rust crate derives equality and `serde`'s errors, which Mojo's types write out by hand; each case here
# is a case of the Rust behaviour those stand for.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.apt_parse import _parse_u64
from hostkeeper_install.fakes import VersionRig
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_announce import installed_apt
from hostkeeper_install.repository_backend import Stanza
from hostkeeper_install.repository_config import Repositories, Repository, Rule, _in_dir, _octal4, _stanzas
from hostkeeper_install.repository_installer import NoMirror
from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_install.repository_policy import TEXT, _is_ours
from hostkeeper_install.repository_record import PackageRecord
from hostkeeper_install.repository_tools import Run, Tool, ToolOutput
from hostkeeper_install.version_fs import HostFs


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _output(code: Optional[Int], stdout: String, cut: Bool) -> ToolOutput:
    return ToolOutput(code, _bytes(stdout), List[UInt8](), cut)


def _record_error(text: String) raises -> String:
    try:
        _ = PackageRecord.from_json(text)
    except e:
        return String(e)
    raise Error("taken: from_json accepted a bad record")


def _entry(name: String, uri: String) -> Repository:
    return Repository(name, uri, "stable", List[String](), "/keys/" + name + ".gpg", "text")


# Proves two runs are equal only when the tool, the arguments, the network, the writable paths, the directory, the environment and
# the bound all are. Catches an equality that ignores one of them, so a run is looked up as another.
def test_runs_differ_by_each_of_their_parts() raises:
    var base = Run.offline(Tool.APT_GET, ["update"], 5)
    assert_true(base == Run.offline(Tool.APT_GET, ["update"], 5))
    assert_true(base != Run.offline(Tool.DPKG, ["update"], 5))
    assert_true(base != Run.offline(Tool.APT_GET, ["install"], 5))
    assert_true(base != Run.offline(Tool.APT_GET, ["update", "x"], 5))
    assert_true(base != Run.offline(Tool.APT_GET, ["update"], 6))
    assert_true(base != base.fetching())
    assert_true(base != base.writing(["/a"]))
    assert_true(base.writing(["/a"]) == base.writing(["/a"]))
    assert_true(base.writing(["/a"]) != base.writing(["/b"]))
    assert_true(base.writing(["/a"]) != base.writing(["/a", "/b"]))
    assert_true(base != base.in_dir("/d"))
    assert_true(base.in_dir("/d") == base.in_dir("/d"))
    assert_true(base.in_dir("/d") != base.in_dir("/e"))
    assert_true(base != base.with_env("A", "1"))


# Proves two outputs are equal only when the exit code, both streams and the cut flag are. Catches an equality that ignores the
# cut flag, the presence of a code or its value.
def test_outputs_differ_by_code_streams_and_cut() raises:
    var base = _output(Optional[Int](0), "out", False)
    assert_true(base == _output(Optional[Int](0), "out", False))
    assert_true(base != _output(Optional[Int](0), "out", True))
    assert_true(base != _output(Optional[Int](0), "other", False))
    assert_true(base != _output(Optional[Int](), "out", False))
    assert_true(base != _output(Optional[Int](1), "out", False))
    assert_true(_output(Optional[Int](), "", False) == ToolOutput.empty())


# Proves two stanzas are equal only when the digest, the size and the file name are. Catches an equality that ignores the file
# name or its presence.
def test_stanzas_differ_by_digest_size_and_file_name() raises:
    var base = Stanza("aa", 1, Optional[String]("pool/a.deb"))
    assert_true(base == Stanza("aa", 1, Optional[String]("pool/a.deb")))
    assert_true(base != Stanza("bb", 1, Optional[String]("pool/a.deb")))
    assert_true(base != Stanza("aa", 2, Optional[String]("pool/a.deb")))
    assert_true(base != Stanza("aa", 1, Optional[String]()))
    assert_true(base != Stanza("aa", 1, Optional[String]("pool/b.deb")))
    assert_true(Stanza("aa", 1, Optional[String]()) == Stanza("aa", 1, Optional[String]()))


# Proves two drifts are equal only when the version found and the version recorded are. Catches an equality that ignores which
# side is missing.
def test_drifts_differ_by_what_was_found_and_what_was_recorded() raises:
    var base = Drift(Optional[String]("1"), Optional[String]("2"))
    assert_true(base == Drift(Optional[String]("1"), Optional[String]("2")))
    assert_true(base != Drift(Optional[String](), Optional[String]("2")))
    assert_true(base != Drift(Optional[String]("1"), Optional[String]()))
    assert_true(base != Drift(Optional[String]("9"), Optional[String]("2")))
    assert_true(base != Drift(Optional[String]("1"), Optional[String]("9")))


# Proves a host with no mirror answers both the index and a package as unreachable. Catches a host with no mirror that pretends
# to have one.
def test_a_host_with_no_mirror_answers_unreachable() raises:
    var repository = _entry("main", "https://example.invalid/")
    var mirror = NoMirror()
    var index = False
    try:
        mirror.index(repository, "amd64")
    except e:
        index = e.kind == MirrorError.UNREACHABLE
    assert_true(index)
    var pool = False
    try:
        mirror.pool(repository, "pool/a.deb", "aa", 1)
    except e:
        pool = e.kind == MirrorError.UNREACHABLE
    assert_true(pool)


# Proves a record whose member has the wrong type is refused naming the member. Catches a record read with a `links` that is no
# list, a link that is no text, a `pending` that is no boolean, or a package that is no text.
def test_a_package_record_whose_member_has_the_wrong_type_is_refused_naming_it() raises:
    var head = '{"installer":"apt","package":"p","version":"1","repository":"r"'
    assert_equal(_record_error(head + ',"links":5}'), "the installed record: invalid type: `links` is not a sequence")
    assert_equal(_record_error(head + ',"links":[1]}'), "the installed record: invalid type: a link is not a string")
    assert_equal(
        _record_error(head + ',"pending":"yes"}'), "the installed record: invalid type: `pending` is not a boolean"
    )
    assert_equal(
        _record_error('{"installer":"apt","package":3,"version":"1","repository":"r"}'),
        "the installed record: invalid type: `package` is not a string, expected a string",
    )


# Proves a dpkg status line with no `: ` in it (a continuation line of a description) is skipped and the stanza read on. Catches a
# line with no field stopping the read.
def test_a_status_line_with_no_field_is_skipped() raises:
    var dir = scratch(test_tmpdir(), "edge-status")
    var text = "Package: apt\nStatus: install ok installed\nDescription: x\n a continuation line\nVersion: 2.6.1\n"
    write_atomic(dir, "status", text.as_bytes())
    assert_equal(installed_apt(join(dir, "status")).value(), "2.6.1")


# Proves a package path that starts with a `.` is not a plain path. Catches a leading `.` taken for a name below the root.
def test_a_package_path_that_starts_with_a_dot_is_refused() raises:
    var rig = VersionRig.new(test_tmpdir(), "edge_fs")
    var host = rig.host()
    var kind = -1
    try:
        _ = host.exists("./a")
    except e:
        kind = e.kind
    assert_equal(kind, IoError.INVALID_INPUT)


# Proves a number is read as Rust's `u64::from_str` reads it: a lone `+` is none, and a number past the last is none. Catches a
# lone `+` read as zero, or a number that wraps.
def test_a_number_is_read_as_rusts_u64_reads_it() raises:
    assert_false(Bool(_parse_u64("+")))
    assert_false(Bool(_parse_u64("")))
    assert_false(Bool(_parse_u64("18446744073709551616")))
    assert_equal(_parse_u64("18446744073709551615").value(), UInt64(0xFFFFFFFFFFFFFFFF))
    assert_equal(_parse_u64("+7").value(), UInt64(7))


# Proves an entry given twice under one name is kept once, the later one; a mode of zero is four digits of octal; a keyring with
# no file name is the directory itself; and a line with no colon is a syntax error at its number. Catches an entry kept twice,
# a mode of zero written short, or a line with no colon read as a field.
def test_the_configuration_readers_keep_the_later_entry_and_name_the_line_they_refuse() raises:
    var entries = List[Repository]()
    entries.append(_entry("main", "https://one.invalid/"))
    entries.append(_entry("main", "https://two.invalid/"))
    var all = Repositories(entries^)
    assert_equal(all.get("main").value().uri, "https://two.invalid/")
    assert_equal(_octal4(0), "0000")
    assert_equal(_octal4(0o644), "0644")
    var no_name = Repository("n", "u", "s", List[String](), "/", "t")
    assert_equal(_in_dir("/dir", no_name), "/dir")
    var refused = False
    try:
        _ = _stanzas("Types: deb\nURIs\n")
    except e:
        refused = True
        assert_equal(String(e), String(Rule.syntax(2)))
    assert_true(refused)


# Proves the policy file is hostkeeper's only when it is exactly its text: one byte changed is not. Catches a file of the same
# length and other bytes taken for hostkeeper's own and removed.
def test_a_policy_file_of_the_same_length_and_other_bytes_is_not_ours() raises:
    var dir = scratch(test_tmpdir(), "edge-policy")
    var other = String(TEXT)
    other = String(other[byte = 0 : other.byte_length() - 2]) + "9\n"
    write_atomic(dir, "same", String(TEXT).as_bytes())
    write_atomic(dir, "other", other.as_bytes())
    assert_true(_is_ours(join(dir, "same")).value())
    assert_false(_is_ours(join(dir, "other")).value())
    assert_false(Bool(_is_ours(join(dir, "absent"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
