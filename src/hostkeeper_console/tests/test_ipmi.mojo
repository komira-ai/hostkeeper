# =============================================================================
# test_ipmi.mojo -- how a session of the BMC tool is invoked, and what of it prints (ipmi.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/ipmi_tests.rs): the_password_is_in_the_childs_environment_and_not_in_argv,
# the_settings_and_the_address_reach_their_flags, the_tools_text_prints_as_its_length_only.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr

from hostkeeper_console.address import Address
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import (
    Invocation,
    PASSWORD_VARIABLE,
    PROMPT,
    Privilege,
    SOL_ESCAPE,
    Settings,
    ShellError,
    ToolText,
)


def credential() raises -> ArcPointer[BmcCredential]:
    return ArcPointer[BmcCredential](BmcCredential.parse(String('user = "ADMIN"\npassword = "pass word 1"\n')))


def _index_of(items: List[String], wanted: String) -> Int:
    for i in range(len(items)):
        if items[i] == wanted:
            return i
    return -1


# Proves: the password is what the invocation hands to the environment and is in none of its arguments, while the user is the one
# argument `-U` takes; printed, the invocation shows neither, as text and as repr.
# Catches: the password passed with `-P`, where every user of the host reads it from the process table, and an invocation logged
# with its arguments.
def test_the_password_is_in_the_childs_environment_and_not_in_argv() raises:
    var address = Address(ip=IpAddr.v4(192, 0, 2, 12))
    var invocation = Invocation.new(address, credential(), Settings.default(), False)
    assert_equal(invocation.password(), "pass word 1")
    var args = invocation.args()
    for i in range(len(args)):
        assert_false("pass word 1" in args[i], args[i])
        assert_true(args[i] != "-P")
    assert_true(_index_of(args, "-E") >= 0)
    var user = _index_of(args, "ADMIN")
    assert_true(user > 0)
    assert_equal(args[user - 1], "-U")
    assert_equal(String(invocation), "Invocation { <redacted> }")
    assert_equal(repr(invocation), "Invocation { <redacted> }")
    assert_equal(String(PASSWORD_VARIABLE), "IPMI_PASSWORD")
    assert_equal(String(PROMPT), "ipmitool> ")
    assert_false(Bool(invocation.escape()))


# Proves: the settings reach their flags, an IPv6 address and a DNS name are written as the tool takes them, and `-v` comes only
# in a verbose run, before `shell`.
# Catches: a cipher suite or privilege flag that is not the operator's, and a verbose flag in a session that sends commands (whose
# answers it would change).
def test_the_settings_and_the_address_reach_their_flags() raises:
    var settings = Settings(17, Privilege.OPERATOR, 4, 0)
    var segments = List[UInt16]()
    segments.append(0x2001)
    segments.append(0xDB8)
    for _ in range(5):
        segments.append(0)
    segments.append(7)
    var address = Address(ip=IpAddr.v6(segments))
    var verbose = Invocation.new(address, credential(), settings, True).args()
    var want = List[String]()
    var words = String("-I lanplus -H 2001:db8::7 -U ADMIN -E -C 17 -L OPERATOR -N 4 -R 0 -v shell").split(" ")
    for i in range(len(words)):
        want.append(String(words[i]))
    assert_true(verbose == want, String("got ", len(verbose), " arguments"))
    var named = Address(name=String("bmc-02.lab.example"))
    var quiet = Invocation.new(named, credential(), settings, False).args()
    assert_equal(quiet[3], "bmc-02.lab.example")
    assert_equal(quiet[len(quiet) - 1], "shell")
    assert_equal(_index_of(quiet, "-v"), -1)
    assert_equal(Privilege.USER.as_str(), "USER")
    assert_equal(Privilege.OPERATOR.as_str(), "OPERATOR")
    assert_equal(Privilege.ADMINISTRATOR.as_str(), "ADMINISTRATOR")
    assert_true(Settings.default() == Settings(3, Privilege.ADMINISTRATOR, 1, 2))
    assert_true(Settings.default() != settings)
    assert_equal(String(Privilege.ADMINISTRATOR), "Administrator")
    assert_equal(String(Privilege.USER), "User")
    assert_equal(String(Privilege.OPERATOR), "Operator")


# Proves: the activating run is the shell run with `sol activate` in place of `shell`, without `-v`, and carries the escape byte
# 0xff; the escape byte is not valid UTF-8.
# Catches: an activation run as a shell (whose prompt would take a client's bytes as commands), and one with the tool's default
# escape, which any client could send to end the session.
def test_the_sol_run_replaces_shell_with_sol_activate_and_carries_the_escape() raises:
    var address = Address(ip=IpAddr.v4(192, 0, 2, 12))
    var run = Invocation.sol(address, credential(), Settings.default())
    var args = run.args()
    assert_equal(args[len(args) - 2], "sol")
    assert_equal(args[len(args) - 1], "activate")
    assert_equal(_index_of(args, "shell"), -1)
    assert_equal(_index_of(args, "-v"), -1)
    assert_true(run.escape().value() == SOL_ESCAPE)
    assert_equal(Int(SOL_ESCAPE), 255)


# Proves: the tool's standard error prints as its length only, inside an error too, and is read back whole for matching.
# Catches: the tool's text, which holds the user name, reaching a log line through its printed form.
def test_the_tools_text_prints_as_its_length_only() raises:
    var text = ToolText(String("user ADMIN refused"))
    assert_equal(text.as_str(), "user ADMIN refused")
    assert_equal(String(text), "ToolText(<18 bytes>)")
    assert_equal(String(ShellError.ended(text)), "Ended(ToolText(<18 bytes>))")
    assert_equal(String(ShellError.start()), "Start")
    assert_equal(String(ShellError.deadline()), "Deadline")
    assert_true(ShellError.ended(text) == ShellError.ended(ToolText(String("user ADMIN refused"))))
    assert_true(ShellError.ended(text) != ShellError.ended(ToolText(String(""))))
    assert_true(ShellError.start() != ShellError.deadline())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
