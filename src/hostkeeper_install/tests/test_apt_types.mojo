# =============================================================================
# test_apt_types.mojo -- the values the apt installer's runs are made of: the reasons' table,
# the tools, the output of a tool, the host's pause and the record's JSON.
# =============================================================================
#
# The port of the last seven tests of crates/hostkeeper-install/tests/apt/commands.rs
# (`each_reason_has_the_class_and_outcome_of_section_4_5`, `every_tool_is_run_by_its_absolute_path`,
# `the_last_line_of_an_output_is_the_one_a_failure_quotes`, `the_hosts_pause_returns`,
# `the_hosts_lock_wait_report_child`, `the_hosts_lock_wait_report_prints_nothing`,
# `the_record_has_a_compact_json_form`). The last two of the pause are one test here
# (`the_hosts_lock_wait_report_returns_and_is_no_error`): the Rust one runs its own test
# binary as a child to see that nothing is printed, which Mojo's test suite cannot do (see
# not_ported in the answer). The record's JSON is the text serde_json writes (compact, the
# fields in declaration order, an empty link set and a false `pending` left out), asserted by
# exact equality where Rust compares `serde_json::Value`s.
#
# New in the Mojo port: the record is read back from that text, a record text that is not
# JSON or lacks a required field is refused, and a link set is read sorted and without
# doubles; `ToolOutput.text` joins the streams by one newline; `Run`'s builders.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_env import PACKAGE, REPO, V1, run3_links
from hostkeeper_install.repository_outcome import Class, Outcome, Reason
from hostkeeper_install.repository_record import PackageRecord
from hostkeeper_install.repository_tools import (
    EnvVar,
    LockWait,
    Network,
    Run,
    Sleep,
    Tool,
    ToolError,
    ToolOutput,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _row(reason: Reason, class_: Class, outcome: Outcome, token: String) raises:
    """The row of section 4.5's table `reason` must be."""
    assert_equal(reason.token(), token)
    assert_true(reason.class_of() == class_, token + ": class")
    assert_true(reason.outcome() == outcome, token + ": outcome")
    if class_ == Class.RELEASE:
        assert_equal(reason.class_of().token(), "release")
    else:
        assert_equal(reason.class_of().token(), "environment")


# Proves section 4.5's table: each reason's class and its outcome, and that the tokens are
# twenty-one and differ.
# Catches a reason of the wrong class, one that is deferred and should fail, or two reasons
# that share a token.
def test_each_reason_has_the_class_and_outcome_of_section_4_5() raises:
    var e = Class.ENVIRONMENT
    var r = Class.RELEASE
    var f = Outcome.FAILED
    var d = Outcome.DEFERRED
    _row(Reason.REPOSITORY_UNKNOWN, e, f, "repository_unknown")
    _row(Reason.FETCH_FAILED, e, d, "fetch_failed")
    _row(Reason.SIGNATURE, e, f, "signature")
    _row(Reason.NOT_IN_REPOSITORY, e, d, "not_in_repository")
    _row(Reason.PACKAGE_DIGEST_MISMATCH, r, f, "package_digest_mismatch")
    _row(Reason.PACKAGE_TOO_LARGE, r, f, "package_too_large")
    _row(Reason.STORE_DIGEST_MISMATCH, e, d, "store_digest_mismatch")
    _row(Reason.MANIFEST_INVALID, r, f, "manifest_invalid")
    _row(Reason.PACKAGE_SCRIPTS, r, f, "package_scripts")
    _row(Reason.PACKAGE_CONFLICT, r, f, "package_conflict")
    _row(Reason.DEPENDENCY_MISSING, e, f, "dependency_missing")
    _row(Reason.DEPENDENCY_CHANGES, e, f, "dependency_changes")
    _row(Reason.PACKAGE_MANAGER_BUSY, e, d, "package_manager_busy")
    _row(Reason.DPKG_INTERRUPTED, e, f, "dpkg_interrupted")
    _row(Reason.DPKG_ERROR, r, f, "dpkg_error")
    _row(Reason.ORDER_INVALID, r, f, "order_invalid")
    _row(Reason.COORDINATOR_TOO_OLD, e, d, "coordinator_too_old")
    _row(Reason.IO_ERROR, e, f, "io_error")
    _row(Reason.UNSAFE_DIRECTORY, e, f, "unsafe_directory")
    _row(Reason.INSTALLER_ERROR, r, f, "installer_error")
    _row(Reason.UNIT_NOT_LOADED, e, f, "unit_not_loaded")
    var all = Reason.all()
    assert_equal(len(all), 21)
    for i in range(len(all)):
        for j in range(i + 1, len(all)):
            assert_true(all[i].token() != all[j].token(), all[i].token())
        if i > 0:
            assert_true(all[i - 1].token() < all[i].token(), "in token order: " + all[i].token())


# Proves each tool's path is `/usr/bin/<name>` and its name is unique.
# Catches a tool run through the search path, or two tools of one name.
def test_every_tool_is_run_by_its_absolute_path() raises:
    var all = Tool.all()
    assert_equal(len(all), 7)
    for i in range(len(all)):
        assert_equal(all[i].path(), "/usr/bin/" + all[i].name())
        for j in range(i + 1, len(all)):
            assert_true(all[i].name() != all[j].name(), all[i].name())
    assert_equal(Tool.APT_GET.name(), "apt-get")
    assert_equal(Tool.DPKG_DEB.path(), "/usr/bin/dpkg-deb")
    assert_equal(Tool.SYSTEMCTL.name(), "systemctl")
    assert_true(Tool.APT_MARK != Tool.DPKG)


# Proves a failure report quotes apt's last `E:` line first, else the last line of the standard
# error, else of the standard output, and that a success is an exit of 0 only.
# Catches a report that quotes a warning of apt over its error, or a success read from a
# signal's end.
def test_the_last_line_of_an_output_is_the_one_a_failure_quotes() raises:
    var out = ToolOutput.exit(100, "out one\nout two\n")
    assert_equal(out.last_line(), "out two")
    out.stderr = _bytes("err one\n\nerr two\n")
    assert_equal(out.last_line(), "err two")
    out.stderr = _bytes("E: first\nW: later\n")
    out.stdout = _bytes("plain\n")
    assert_equal(out.last_line(), "E: first")
    assert_equal(ToolOutput.empty().last_line(), "")
    assert_false(out.succeeded())
    assert_true(ToolOutput.exit(0, "").succeeded())
    assert_false(ToolOutput(Optional[Int](), List[UInt8](), List[UInt8](), False).succeeded())
    assert_true("plain" in out.text() and "W: later" in out.text())


# New in the Mojo port. Proves the text of an output is its standard output, a newline and its
# standard error, and that an output's `E:` line of the standard output wins over the last line
# of the standard error. Catches a text that loses a stream or a join that is not one newline.
def test_the_text_of_an_output_joins_its_streams_by_a_newline() raises:
    var out = ToolOutput(Optional[Int](1), _bytes("one"), _bytes("two"), False)
    assert_equal(out.text(), "one\ntwo")
    var both = ToolOutput(Optional[Int](1), _bytes("E: from stdout\n"), _bytes("err\n"), False)
    assert_equal(both.last_line(), "E: from stdout")
    assert_false(both.cut)
    var cut = ToolOutput(Optional[Int](0), List[UInt8](), List[UInt8](), True)
    assert_true(cut.cut)
    assert_equal(ToolOutput.exit(7, "x").code.value(), 7)


# Proves the host's pause returns (it sleeps for the seconds it is given, here none).
# Catches a pause that waits for ever on 0 seconds.
def test_the_hosts_pause_returns() raises:
    Sleep().pause(0)


# Proves the host's pause reports a wait nowhere and does not fail: told of a wait it returns.
# The Rust test runs a child process to see that nothing is printed to standard output or
# standard error; the Mojo one proves the report is a call that returns with no effect on the
# next pause. Catches a report that raises, which would end the wait it reports on.
def test_the_hosts_lock_wait_report_returns_and_is_no_error() raises:
    var sleep = Sleep()
    sleep.lock_wait(
        LockWait(
            Tool.DPKG,
            0,
            1,
            "dpkg: error: dpkg frontend lock was locked by another process with pid 4321",
        )
    )
    sleep.pause(0)


# Proves the record's JSON form leaves out an empty link set and a false `pending`, and reads an
# entry that lacks them as no links and not pending.
# Catches a field that is written when empty, which an older daemon's `placed.json` reader does
# not know, and a missing field read as an error.
def test_the_record_has_a_compact_json_form() raises:
    var record = PackageRecord("apt", PACKAGE, V1, REPO, List[String](), False)
    var json = record.to_json()
    assert_equal(json, '{"installer":"apt","package":"mdm","version":"1.4.0-1","repository":"main"}')
    assert_true(PackageRecord.from_json(json) == record)
    var pending = PackageRecord("apt", PACKAGE, V1, REPO, run3_links(), True)
    var text = pending.to_json()
    assert_equal(
        text,
        '{"installer":"apt","package":"mdm","version":"1.4.0-1","repository":"main","links":'
        '["/etc/systemd/system/multi-user.target.wants/mdm-worker.service",'
        '"/etc/systemd/system/multi-user.target.wants/mdm.service",'
        '"/etc/systemd/system/timers.target.wants/mdm.timer"],"pending":true}',
    )
    var back = PackageRecord.from_json(text)
    assert_true(back == pending)
    assert_true(back.pending)
    assert_equal(len(back.links), 3)


# New in the Mojo port. Proves a record is read with its links sorted and without doubles (it
# is a set), and that text that is not JSON, not an object, or without a required field
# (`installer`, `package`, `version`, `repository`) is refused. Catches a record read from a
# damaged `placed.json` as an empty one.
def test_a_record_is_read_as_a_set_and_damaged_text_is_refused() raises:
    var text = String(
        '{"installer":"apt","package":"mdm","version":"1.4.0-1","repository":"main",'
        '"links":["/b","/a","/b"]}'
    )
    var read = PackageRecord.from_json(text)
    assert_equal(len(read.links), 2)
    assert_equal(read.links[0], "/a")
    assert_equal(read.links[1], "/b")
    assert_false(read.pending)
    var damaged: List[String] = [
        "",
        "not json",
        "[]",
        '{"package":"mdm","version":"1","repository":"main"}',
        '{"installer":"apt","version":"1","repository":"main"}',
        '{"installer":"apt","package":"mdm","repository":"main"}',
        '{"installer":"apt","package":"mdm","version":"1"}',
    ]
    for bad in damaged:
        var refused = False
        try:
            _ = PackageRecord.from_json(bad)
        except e:
            refused = True
        assert_true(refused, "taken: " + bad)


# New in the Mojo port. Proves the builders of a run: an offline run of a tool has `LC_ALL=C`
# alone, no confinement, no directory and no network; `writing`, `fetching`, `in_dir` and
# `with_env` each add their one thing and keep the rest. Catches a builder that resets what an
# earlier one set.
def test_a_run_is_built_by_its_builders() raises:
    var args: List[String] = ["install", "x"]
    var run = Run.offline(Tool.APT_GET, args.copy(), 30)
    assert_true(run.network == Network.OFFLINE)
    assert_false(Bool(run.writable))
    assert_false(Bool(run.working_dir))
    assert_equal(run.bound_secs, 30)
    assert_equal(len(run.env), 1)
    assert_true(run.env[0] == EnvVar("LC_ALL", "C"))
    var paths: List[String] = ["/w"]
    var built = Run.offline(Tool.APT_GET, args.copy(), 30).writing(paths.copy()).fetching().in_dir("/w/archives").with_env("A", "b")
    assert_true(built.network == Network.FETCH)
    assert_equal(built.writable.value()[0], "/w")
    assert_equal(built.working_dir.value(), "/w/archives")
    assert_equal(len(built.env), 2)
    assert_true(built.env[1] == EnvVar("A", "b"))
    assert_equal(built.args[1], "x")
    assert_true(built.tool == Tool.APT_GET)
    var failed = ToolError("gone")
    assert_equal(String(failed), "gone")
    assert_true(failed == ToolError("gone"))
    assert_true(failed != ToolError("here"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
