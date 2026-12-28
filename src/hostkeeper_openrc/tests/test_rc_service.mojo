# =============================================================================
# test_rc_service.mojo -- which names `service_name` accepts for an OpenRC service, and how a refused name reads.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/tests/rc_service.rs: rc_service_is_the_sbin_path,
# service_name_accepts_the_names_of_init_scripts, service_name_refuses_what_rc_service_would_read_as_an_option_or_a_path,
# a_refused_name_says_which_name_it_is, service_name_counts_bytes_not_characters, and the tests of `RcService`:
# daemon_reload_runs_nothing, stop_unit_runs_rc_service_stop, start_unit_runs_rc_service_start,
# a_failed_stop_names_the_command_and_the_launchers_words, a_failed_start_names_the_command_and_the_launchers_words,
# stop_and_start_refuse_a_bad_name_before_anything_runs, is_active_is_true_when_status_exits_0,
# is_active_is_false_when_status_fails, is_active_is_false_for_a_bad_name_without_a_command and
# calls_run_in_order_through_the_one_launcher. The launcher is hostkeeper_placed's `FakeLauncher`, so no program runs.
# =============================================================================

from hostkeeper_config import debug_str
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_openrc.rc_service import MAX_SERVICE_NAME, NotAServiceName, RC_SERVICE, RcService, service_name
from hostkeeper_placed.fakes import FakeLauncher
from hostkeeper_placed.unit_control import UnitControlError


def _rep(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _refusal(name: String) raises -> NotAServiceName:
    """The refusal `service_name` gives for `name`; a name it accepts is an error of the test."""
    var refusal = NotAServiceName("none")
    var refused = False
    try:
        _ = service_name(name)
    except e:
        refused = True
        refusal = e.copy()
    if not refused:
        raise Error("the name was accepted")
    return refusal^


def _argv(unit: String, verb: String) -> List[String]:
    """The argument vector of `rc-service <unit> <verb>`."""
    var argv = List[String]()
    argv.append(RC_SERVICE)
    argv.append(unit)
    argv.append(verb)
    return argv^


def _runs(*argvs: List[String]) -> List[List[String]]:
    """The given argument vectors as one list."""
    var out = List[List[String]]()
    for argv in argvs:
        out.append(argv.copy())
    return out^


def _assert_runs(launcher: FakeLauncher, expected: List[List[String]]) raises:
    """The launcher has run exactly `expected`, in that order."""
    var got = launcher.runs()
    assert_equal(len(got), len(expected))
    for i in range(len(got)):
        assert_equal(len(got[i]), len(expected[i]))
        for j in range(len(got[i])):
            assert_equal(got[i][j], expected[i][j])


def _refused(unit: String, verb: String) -> UnitControlError:
    """The error of a refused name."""
    return UnitControlError(
        RC_SERVICE + " " + unit + " " + verb, debug_str(unit) + " is not the name of an OpenRC service"
    )


def _stop_error(control: RcService[FakeLauncher], unit: String) raises -> UnitControlError:
    """The error of `stop_unit`; a stop that succeeds is an error of the test."""
    try:
        control.stop_unit(unit)
    except e:
        return e^
    raise Error("the stop succeeded")


def _start_error(control: RcService[FakeLauncher], unit: String) raises -> UnitControlError:
    """The error of `start_unit`; a start that succeeds is an error of the test."""
    try:
        control.start_unit(unit)
    except e:
        return e^
    raise Error("the start succeeded")


# Proves the program of the commands is the one OpenRC installs and the longest name is the longest a file name can be.
# Catches a path that was changed, and a limit off from the file system's.
def test_rc_service_is_the_sbin_path() raises:
    assert_equal(RC_SERVICE, "/sbin/rc-service")
    assert_equal(MAX_SERVICE_NAME, 255)


# Proves the names of init scripts are accepted and given back as they are: a plain name, one letter, one digit, a name that
# starts with a digit, dots, underscores and hyphens inside, a trailing dot or hyphen, upper case, and the longest one (255
# bytes). Catches a rule that refuses what hosts really have.
def test_service_name_accepts_the_names_of_init_scripts() raises:
    var names = List[String]()
    names.append("hostkeeper")
    names.append("a")
    names.append("9")
    names.append("7zip")
    names.append("net.eth0")
    names.append("my_service")
    names.append("my-service")
    names.append("A.b_c-d9")
    names.append("a.")
    names.append("a-")
    names.append(_rep("a", 255))
    for i in range(len(names)):
        assert_equal(service_name(names[i]), names[i])


# Proves what `rc-service` would read as an option or a path is refused: empty, a hyphen, options, a hidden name, dots,
# a leading underscore, a slash anywhere, a space, a line feed, a NUL, non-ASCII letters, an at sign, a colon, and a name one
# byte too long. Catches a name that would be read as an option, or walk out of the init directory.
def test_service_name_refuses_what_rc_service_would_read_as_an_option_or_a_path() raises:
    var names = List[String]()
    names.append("")
    names.append("-")
    names.append("-s")
    names.append("--help")
    names.append(".hidden")
    names.append(".")
    names.append("..")
    names.append("_x")
    names.append("a/b")
    names.append("/etc/init.d/x")
    names.append("x/")
    names.append("a b")
    names.append("a\n")
    names.append("a" + chr(0) + "b")
    names.append("café")
    names.append("éa")
    names.append("a@b")
    names.append("@a")
    names.append("a:b")
    names.append(_rep("a", 256))
    for i in range(len(names)):
        var refusal = _refusal(names[i])
        assert_equal(refusal.name, names[i])


# Proves a refused name says which name it is, quoted as Rust quotes a string. Catches a message that leaves the name out.
def test_a_refused_name_says_which_name_it_is() raises:
    assert_equal(String(NotAServiceName("-s")), '"-s" is not the name of an OpenRC service')


# Proves the length is counted in bytes: 128 two-byte letters are 256 bytes, and are refused. Catches a count of characters.
def test_service_name_counts_bytes_not_characters() raises:
    var name = _rep("é", 128)
    assert_equal(name.byte_length(), 256)
    var refusal = _refusal(name)
    assert_equal(refusal.name, name)


# Proves `daemon_reload` succeeds and runs no command: OpenRC has no unit cache. Catches a reload that runs `rc-service`.
def test_daemon_reload_runs_nothing() raises:
    var control = RcService(FakeLauncher.new())
    control.daemon_reload()
    assert_equal(len(control.launcher().runs()), 0)


# Proves `stop_unit` runs exactly `/sbin/rc-service hostkeeper stop`. Catches another verb, another order of words, or an extra word.
def test_stop_unit_runs_rc_service_stop() raises:
    var control = RcService(FakeLauncher.new())
    control.stop_unit("hostkeeper")
    _assert_runs(control.launcher(), _runs(_argv("hostkeeper", "stop")))


# Proves `start_unit` runs exactly `/sbin/rc-service hostkeeper start`. Catches another verb, another order of words, or an extra word.
def test_start_unit_runs_rc_service_start() raises:
    var control = RcService(FakeLauncher.new())
    control.start_unit("hostkeeper")
    _assert_runs(control.launcher(), _runs(_argv("hostkeeper", "start")))


# Proves a stop the launcher fails names the command and the launcher's own words, and ran the command once. Catches an error
# that drops the command or the reason.
def test_a_failed_stop_names_the_command_and_the_launchers_words() raises:
    var control = RcService(FakeLauncher.failing())
    var error = _stop_error(control, "hostkeeper")
    assert_equal(error.action, "/sbin/rc-service hostkeeper stop")
    assert_equal(error.why, "exit status 1")
    assert_equal(String(error), "/sbin/rc-service hostkeeper stop failed: exit status 1")
    _assert_runs(control.launcher(), _runs(_argv("hostkeeper", "stop")))


# Proves a start the launcher fails names the command and the launcher's own words, and ran the command once. Catches an error
# that drops the command or the reason.
def test_a_failed_start_names_the_command_and_the_launchers_words() raises:
    var control = RcService(FakeLauncher.failing())
    var error = _start_error(control, "mdm")
    assert_equal(error.action, "/sbin/rc-service mdm start")
    assert_equal(error.why, "exit status 1")
    _assert_runs(control.launcher(), _runs(_argv("mdm", "start")))


# Proves a stop or a start of a name that is no service name is refused with the command it would have been and the text of the
# refusal, and runs nothing. Catches a name that reaches `rc-service` as an option or a path.
def test_stop_and_start_refuse_a_bad_name_before_anything_runs() raises:
    var control = RcService(FakeLauncher.new())
    assert_true(_stop_error(control, "--help") == _refused("--help", "stop"))
    assert_true(_start_error(control, "../x") == _refused("../x", "start"))
    assert_equal(len(control.launcher().runs()), 0)


# Proves `is_active` is true when `rc-service hostkeeper status` exits 0, and that is the one command run. Catches a wrong verb
# or a state read from anything but the exit.
def test_is_active_is_true_when_status_exits_0() raises:
    var control = RcService(FakeLauncher.new())
    assert_true(control.is_active("hostkeeper"))
    _assert_runs(control.launcher(), _runs(_argv("hostkeeper", "status")))


# Proves `is_active` is false, not an error, when the status command fails. Catches a failure of the command that is raised.
def test_is_active_is_false_when_status_fails() raises:
    var control = RcService(FakeLauncher.failing())
    assert_false(control.is_active("hostkeeper"))
    _assert_runs(control.launcher(), _runs(_argv("hostkeeper", "status")))


# Proves `is_active` of a name that is no service name is false, not an error, and runs nothing. Catches a refusal that is raised
# or a command run for a bad name.
def test_is_active_is_false_for_a_bad_name_without_a_command() raises:
    var control = RcService(FakeLauncher.new())
    assert_false(control.is_active("-s"))
    assert_false(control.is_active(""))
    assert_equal(len(control.launcher().runs()), 0)


# Proves the calls run in the order made, through the one launcher, and a reload adds nothing between them. Catches a call that
# is reordered, merged or dropped.
def test_calls_run_in_order_through_the_one_launcher() raises:
    var control = RcService(FakeLauncher.new())
    control.daemon_reload()
    control.stop_unit("a")
    control.start_unit("a")
    _ = control.is_active("b")
    _assert_runs(control.launcher(), _runs(_argv("a", "stop"), _argv("a", "start"), _argv("b", "status")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
