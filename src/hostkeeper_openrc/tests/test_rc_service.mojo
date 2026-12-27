# =============================================================================
# test_rc_service.mojo -- which names `service_name` accepts for an OpenRC service, and how a refused name reads.
# =============================================================================
#
# The port of the `service_name` tests of crates/hostkeeper-openrc/tests/rc_service.rs: rc_service_is_the_sbin_path,
# service_name_accepts_the_names_of_init_scripts, service_name_refuses_what_rc_service_would_read_as_an_option_or_a_path,
# a_refused_name_says_which_name_it_is and service_name_counts_bytes_not_characters.
#
# Not ported in this step: the tests of `RcService`, the unit control over `rc-service`: daemon_reload_runs_nothing,
# stop_unit_runs_rc_service_stop, start_unit_runs_rc_service_start, a_failed_stop_names_the_command_and_the_launchers_words,
# a_failed_start_names_the_command_and_the_launchers_words, stop_and_start_refuse_a_bad_name_before_anything_runs,
# is_active_is_true_when_status_exits_0, is_active_is_false_when_status_fails, is_active_is_false_for_a_bad_name_without_a_command
# and calls_run_in_order_through_the_one_launcher. `RcService` is built on `UnitControl` and `CommandLauncher` of the Rust crate
# hostkeeper-placed, whose Mojo port is the step that follows this one's (H17); it comes, with its tests, with the daemon's
# adapters (H20).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_openrc.rc_service import MAX_SERVICE_NAME, NotAServiceName, RC_SERVICE, service_name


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
