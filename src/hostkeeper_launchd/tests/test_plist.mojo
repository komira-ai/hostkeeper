# =============================================================================
# test_plist.mojo -- the plists of the daemon job, of a step job and of a service job: their exact bytes, their key sets read
# back, the escaping of text, and the refusal of text that cannot be written.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/plist.rs. The goldens are the files of crates/hostkeeper-launchd/tests/golden,
# staged by `test_data` as golden/<name>.plist. The Rust's reader of its own is komira's `plist.read_plist`. Not ported: the
# plist of text that is not UTF-8 (a Mojo `String` is always UTF-8).
# =============================================================================

from plist import PlistKind, PlistValue, read_plist
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.plist import (
    DAEMON_LOG_DIR,
    DAEMON_STATE_DIR,
    INSTALLED_BINARY,
    DaemonJob,
    PlistError,
    ServiceJob,
    StepJob,
    daemon_plist,
    service_plist,
    step_plist,
)

comptime HEADER = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    '<plist version="1.0">\n'
)


def _golden(name: String) raises -> String:
    with open("golden/" + name, "r") as f:
        return f.read()


def _standard_step_job() raises -> StepJob:
    var label = Label.step("web", Step.CUTOVER, 7)
    var dir = "/var/run/hostkeeper/steps/" + label.as_str()
    var args = List[String]()
    args.append("update-hook")
    args.append("cutover")
    args.append("--params")
    args.append("/var/lib/updater/state/web/params.toml")
    return StepJob(
        label^, "/var/lib/hostkeeper/packages/web/current/bin/web", args^, dir + "/stdout", dir + "/stderr"
    )


def _standard_service_job() raises -> ServiceJob:
    var args = List[String]()
    args.append("--port")
    args.append("9310")
    return ServiceJob(
        Label.parse("hello.a"),
        "/var/lib/hostkeeper/packages/hello/current/bin/hello",
        args^,
        "/var/lib/updater/hooks/hello/slots/a",
        "/var/log/hello.a.out.log",
        "/var/log/hello.a.err.log",
    )


def _keys(xml: String) raises -> List[String]:
    return read_plist(xml.as_bytes()).keys()


def _strings(value: PlistValue) raises -> List[String]:
    var out = List[String]()
    for i in range(len(value)):
        out.append(value.at(i).as_string())
    return out^


def _error(text: String) -> PlistError:
    return PlistError.control_character(text)


# Proves the daemon plist is byte for byte the golden: key order, tabs, header and trailer. Catches a change to any of them.
def test_the_daemon_plist_matches_the_golden_bytes() raises:
    assert_equal(daemon_plist(DaemonJob.standard()), _golden("daemon.plist"))


# Proves the standard daemon job runs the installed binary with `daemon`, logs under the daemon's log directory, and carries the
# label of the daemon. Catches a path that drifted from the packaged ones.
def test_the_daemon_job_starts_the_installed_binary() raises:
    var job = DaemonJob.standard()
    assert_equal(INSTALLED_BINARY, "/usr/local/bin/hostkeeper")
    assert_equal(DAEMON_LOG_DIR, "/var/log/hostkeeper")
    assert_equal(DAEMON_STATE_DIR, "/var/lib/updater/state")
    assert_equal(job.program, INSTALLED_BINARY)
    assert_equal(job.label.as_str(), "dev.hostkeeper.hostkeeper")
    assert_equal(job.stdout, "/var/log/hostkeeper/daemon.out.log")
    assert_equal(job.stderr, "/var/log/hostkeeper/daemon.err.log")


# Proves the daemon plist, read back, has exactly the keys Label, ProgramArguments, RunAtLoad, KeepAlive, StandardOutPath and
# StandardErrorPath (no user, no sandbox), with `RunAtLoad` and `KeepAlive` true. Catches a key added or dropped.
def test_the_daemon_plist_runs_as_root_with_keepalive_and_nothing_else() raises:
    var dict = read_plist(daemon_plist(DaemonJob.standard()).as_bytes())
    var keys = dict.keys()
    var expected = List[String]()
    expected.append("Label")
    expected.append("ProgramArguments")
    expected.append("RunAtLoad")
    expected.append("KeepAlive")
    expected.append("StandardOutPath")
    expected.append("StandardErrorPath")
    assert_equal(len(keys), len(expected))
    for i in range(len(expected)):
        assert_equal(keys[i], expected[i])
    assert_true(dict.get("RunAtLoad").as_bool())
    assert_true(dict.get("KeepAlive").as_bool())
    var args = _strings(dict.get("ProgramArguments"))
    assert_equal(len(args), 2)
    assert_equal(args[0], INSTALLED_BINARY)
    assert_equal(args[1], "daemon")


# Proves the step plist is byte for byte the golden. Catches a change to its bytes.
def test_the_step_plist_matches_the_golden_bytes() raises:
    assert_equal(step_plist(_standard_step_job()), _golden("step.plist"))


# Proves a step job's plist runs at load, abandons no process group, and has no KeepAlive, user or sandbox key. Catches a step
# that launchd would restart, or one that outlives its process group.
def test_a_step_job_plist_has_no_keepalive_user_or_sandbox() raises:
    var dict = read_plist(step_plist(_standard_step_job()).as_bytes())
    var keys = dict.keys()
    var expected = List[String]()
    expected.append("Label")
    expected.append("ProgramArguments")
    expected.append("RunAtLoad")
    expected.append("AbandonProcessGroup")
    expected.append("StandardOutPath")
    expected.append("StandardErrorPath")
    assert_equal(len(keys), len(expected))
    for i in range(len(expected)):
        assert_equal(keys[i], expected[i])
    assert_true(dict.get("RunAtLoad").as_bool())
    assert_true(not dict.get("AbandonProcessGroup").as_bool())
    var args = _strings(dict.get("ProgramArguments"))
    assert_equal(len(args), 5)
    assert_equal(args[0], "/var/lib/hostkeeper/packages/web/current/bin/web")
    assert_equal(args[1], "update-hook")


# Proves text with markup characters is escaped on the way out and reads back as the same text. Catches text written unescaped
# (markup injection through a path or an argument).
def test_plist_text_is_escaped() raises:
    var nasty = "a&b<c>d\"e'f &amp; g"
    var job = _standard_step_job()
    job.program = "/bin/" + nasty
    job.args = List[String]()
    job.args.append(nasty)
    job.args.append("")
    var xml = step_plist(job)
    assert_true("<string>a&amp;b&lt;c&gt;d&quot;e&apos;f &amp;amp; g</string>" in xml)
    assert_true(nasty not in xml)
    var args = _strings(read_plist(xml.as_bytes()).get("ProgramArguments"))
    assert_equal(len(args), 3)
    assert_equal(args[0], "/bin/" + nasty)
    assert_equal(args[1], nasty)
    assert_equal(args[2], "")


def _step_error(job: StepJob) -> PlistError:
    try:
        _ = step_plist(job)
    except e:
        return e^
    return PlistError.control_character("no error")


# Proves a control character in an argument, the program, or either output path of a step job is refused with the whole text
# named, for a newline, a tab, a bell and DEL. Catches a control character reaching the file.
def test_plist_refuses_control_characters() raises:
    var bad = List[String]()
    bad.append("a\nb")
    bad.append("a\tb")
    bad.append("a\x07b")
    bad.append("a\x7fb")
    for text in bad:
        var job = _standard_step_job()
        job.args.append(text)
        assert_equal(_step_error(job), _error(text))
        job = _standard_step_job()
        job.program = text
        assert_equal(_step_error(job), _error(text))
        job = _standard_step_job()
        job.stdout = text
        assert_equal(_step_error(job), _error(text))
        job = _standard_step_job()
        job.stderr = text
        assert_equal(_step_error(job), _error(text))
        var daemon = DaemonJob.standard()
        daemon.program = text
        var refused = False
        try:
            _ = daemon_plist(daemon)
        except e:
            refused = e == _error(text)
        assert_true(refused)
        daemon = DaemonJob.standard()
        daemon.stdout = text
        refused = False
        try:
            _ = daemon_plist(daemon)
        except e:
            refused = e == _error(text)
        assert_true(refused)
    var job = _standard_step_job()
    job.args = List[String]()
    job.args.append("a\nb")
    assert_equal(String(_step_error(job)), 'plist text "a\\nb" holds a control character')


# Proves the service plist is byte for byte the golden. Catches a change to its bytes.
def test_the_service_plist_matches_the_golden_bytes() raises:
    assert_equal(service_plist(_standard_service_job()), _golden("service.plist"))


# Proves a service job is kept alive only while its path exists (KeepAlive is a dict of PathState with that path true) and does
# not run at load. Catches a service launchd starts at once, or one with an unconditional KeepAlive.
def test_a_service_plist_is_kept_alive_only_while_its_path_exists() raises:
    var dict = read_plist(service_plist(_standard_service_job()).as_bytes())
    assert_true(not dict.get("RunAtLoad").as_bool())
    var keep = dict.get("KeepAlive").get("PathState").copy()
    assert_equal(len(keep), 1)
    assert_true(keep.get("/var/lib/updater/hooks/hello/slots/a").as_bool())


# Proves a service with no arguments runs its program alone. Catches an argument added to a program that takes none.
def test_a_service_plist_without_arguments_runs_the_program_alone() raises:
    var job = _standard_service_job()
    job.args = List[String]()
    var dict = read_plist(service_plist(job).as_bytes())
    var args = _strings(dict.get("ProgramArguments"))
    assert_equal(len(args), 1)
    assert_equal(args[0], "/var/lib/hostkeeper/packages/hello/current/bin/hello")


# Proves a service's text is escaped, its path key included. Catches a path with markup written unescaped as a key.
def test_service_plist_text_is_escaped() raises:
    var job = _standard_service_job()
    job.run_while = "/run/a&b<c"
    job.stdout = "/log/'q'"
    var xml = service_plist(job)
    assert_true("<key>/run/a&amp;b&lt;c</key>" in xml)
    assert_true("<string>/log/&apos;q&apos;</string>" in xml)
    assert_equal(String(xml[byte=0 : String(HEADER).byte_length()]), String(HEADER))


# Proves a control character in the program, an argument, the watched path or either output path of a service is refused with
# the whole text named. Catches a control character reaching the file through the service's paths.
def test_service_plist_refuses_control_characters() raises:
    var bad = "a\nb"
    var fields = List[Int]()
    for field in range(5):
        var job = _standard_service_job()
        if field == 0:
            job.program = bad
        elif field == 1:
            job.args.append(bad)
        elif field == 2:
            job.run_while = bad
        elif field == 3:
            job.stdout = bad
        else:
            job.stderr = bad
        var refused = False
        try:
            _ = service_plist(job)
        except e:
            refused = e == _error(bad)
        assert_true(refused)
        fields.append(field)
    assert_equal(len(fields), 5)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
