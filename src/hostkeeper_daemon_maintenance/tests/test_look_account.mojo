# =============================================================================
# test_look_account.mojo -- the collector `update-account` of a Mac's maintenance look: the state of the update account, over a
# scripted source of the account's name and scripted `dscl` and `sysadminctl` that record their calls, and the file source over a
# scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_account_tests.rs (nineteen tests). Files read, staged by the BUCK `test_data`
# of this file: `fixtures/maintenance/account/*.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance. No real file,
# account or program is touched.
#
# Deviations from the Rust: the two scripted programs are one `KeyedToolRunner` answering by program and exact arguments; the
# owner of the file is the test's own effective uid (`geteuid`), where the Rust reads the owner of the scratch directory.
#
# Tests:
#   test_the_collector_is_named_update_account_and_is_built_over_the_host  -- the name. Catches a renamed collector.
#   test_the_host_source_is_the_root_owned_update_account_file  -- the path the design names and owner 0. Catches another file.
#   test_an_account_without_a_secure_token_is_reported_so  -- present, admin, hidden, no token, after exactly the three reads.
#       Catches a token read from the wrong stream.
#   test_an_account_with_a_token_that_is_not_an_admin_or_hidden_is_reported_so  -- present, a token on standard output, no admin,
#       not hidden. Catches facts read from the wrong record.
#   test_only_an_is_hidden_of_one_hides_the_account  -- `IsHidden: 1`, with or without the native prefix; `0` or none is not hidden.
#       Catches the native prefix of macOS 27 unread.
#   test_a_mac_with_no_update_account_file_reports_all_false_and_runs_nothing  -- no name, no program. Catches a program run for a
#       Mac with no account.
#   test_a_source_that_fails_fails_the_collection_with_its_reason  -- the source's reason unchanged, no program run. Catches a
#       failure read as no account.
#   test_an_account_dscl_does_not_know_is_absent_and_nothing_else_is_read  -- exit 56 is absent, the group and the token are not
#       read. Catches a record not found read as a failure.
#   test_a_status_with_neither_line_is_no_token_and_one_unparsed_line  -- no token and one unparsed line. Catches a guess.
#   test_a_failed_user_read_fails_with_the_exit_code_alone  -- the step and the code, no name, no standard error. Catches the
#       account's name in a reason.
#   test_a_user_read_that_cannot_start_fails_without_the_name  -- the step and why, no name. Catches the name in a reason.
#   test_a_failed_admin_group_read_fails_the_look  -- the step, the code and the first line of the error. Catches a failed group
#       read taken for no admin.
#   test_a_failed_token_status_fails_with_the_exit_code_alone  -- the step and the code alone. Catches the name in a reason.
#   test_a_token_status_that_cannot_start_fails_without_the_name  -- the step and why, no name. Catches the name in a reason.
#   test_a_private_file_of_the_owner_gives_its_name  -- a 0600 file gives the name. Catches a good file refused.
#   test_a_missing_file_gives_no_name  -- no file is no name and no error. Catches a missing file read as an error.
#   test_a_readable_file_is_refused_with_the_readers_text  -- a 0644 file is refused with the file and the mode, no password.
#       Catches a readable file read.
#   test_the_password_is_in_no_report_byte_and_no_argument  -- the password of a real file is in no byte of the report and in no
#       argument of the eleven. Catches the password leaving the reader.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent_maintenance import MacUpdateFacts, UpdateAccountState
from hostkeeper_steps._sys import chmod, geteuid, join, write_private

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_account import (
    AccountFile,
    UpdateAccountFacts,
    account_facts_at_host,
)
from hostkeeper_daemon_maintenance.mac_tools import DSCL, SYSADMINCTL
from hostkeeper_daemon_maintenance.testing_look import mac_facts, scratch, section_eq
from hostkeeper_daemon_maintenance.testing_mac import FixedName, fixture_text, section_of_mac
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput

comptime PASSWORD = "Qv7-distinct-password-Zk3"
"""A password no other byte of a test would spell."""


def _user_args() -> List[String]:
    return args(".", "-read", "/Users" + "/hkupdate", "RecordName", "IsHidden")


def _admin_args() -> List[String]:
    return args(".", "-read", "/Groups/admin", "GroupMembership")


def _token_args() -> List[String]:
    return args("-secureTokenStatus", "hkupdate")


def _on_stderr(text: String) -> ToolOutput:
    """What `sysadminctl` exits 0 with, `text` on its standard error."""
    return exited(0, "", text)


def _answering(user: String, admins: String, var token: ToolOutput) -> KeyedToolRunner:
    """Programs that answer a user record, the admin group and the token status."""
    var tool = KeyedToolRunner()
    tool.always(DSCL, _user_args(), success(user))
    tool.always(DSCL, _admin_args(), success(admins))
    tool.always(SYSADMINCTL, _token_args(), token^)
    return tool^


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _collect_from(tool: KeyedToolRunner, var name: FixedName) raises String -> Section:
    return UpdateAccountFacts[KeyedToolRunner, FixedName](name^, tool.copy()).collect(_look())


def _collect(tool: KeyedToolRunner) raises String -> Section:
    return _collect_from(tool, FixedName(Optional[String]("hkupdate")))


def _failure(tool: KeyedToolRunner) raises -> String:
    try:
        _ = _collect(tool)
    except e:
        return e.copy()
    raise Error("the collector succeeded, a failure was expected")


def _section_of(present: Bool, admin: Bool, secure_token: Bool, hidden: Bool, unparsed: UInt32) -> Section:
    var state = UpdateAccountState(present, admin, secure_token, hidden)
    return section_of_mac(Optional[MacUpdateFacts](mac_facts(update_account=Optional[UpdateAccountState](state^))), unparsed)


def _calls(tool: KeyedToolRunner, program: String) -> List[List[String]]:
    var out = List[List[String]]()
    var calls = tool.calls_of(program)
    for i in range(len(calls)):
        out.append(calls[i].args.copy())
    return out^


# Proves the collector's name, which a failed look's reason starts with, and that the one over the host's own file and programs is
# built. Catches a renamed collector.
def test_the_collector_is_named_update_account_and_is_built_over_the_host() raises:
    assert_equal(account_facts_at_host().name(), "update-account")


# Proves the host's source reads the file the design names, owned by root. Catches another file, or another owner.
def test_the_host_source_is_the_root_owned_update_account_file() raises:
    var host = AccountFile.at_host()
    assert_equal(host.path, "/Library/Application Support/hostkeeper/update-account")
    assert_equal(host.owner, UInt32(0))


# Proves an account that is there, an administrator and hidden, whose `sysadminctl` says on standard error that it holds no Secure
# Token, is reported as exactly that, after exactly the three reads. Catches a token read from the wrong stream.
def test_an_account_without_a_secure_token_is_reported_so() raises:
    var tool = _answering(
        fixture_text("account/user-hidden.txt"),
        fixture_text("account/admin-members.txt"),
        _on_stderr(fixture_text("account/token-disabled.txt")),
    )
    assert_true(section_eq(_collect(tool), _section_of(True, True, False, True, 0)))
    assert_true(_calls(tool, DSCL) == [_user_args(), _admin_args()])
    assert_true(_calls(tool, SYSADMINCTL) == [_token_args()])


# Proves an account with a token, not hidden and not an administrator, is reported as exactly that, the token line read from
# standard output as well. Catches facts read from the wrong record.
def test_an_account_with_a_token_that_is_not_an_admin_or_hidden_is_reported_so() raises:
    var tool = _answering(
        fixture_text("account/user-visible.txt"),
        fixture_text("account/admin-others.txt"),
        success(fixture_text("account/token-enabled.txt")),
    )
    assert_true(section_eq(_collect(tool), _section_of(True, False, True, False, 0)))


# Proves `IsHidden: 1` hides the account, written with or without the native prefix macOS 27 writes
# (`dsAttrTypeNative:IsHidden: 1`), and `IsHidden: 0` or no `IsHidden` does not. Catches the native prefix of macOS 27 unread.
def test_only_an_is_hidden_of_one_hides_the_account() raises:
    var users = [
        fixture_text("account/user-hidden.txt"),
        fixture_text("account/user-hidden-native.txt"),
        fixture_text("account/user-not-hidden.txt"),
        fixture_text("account/user-visible.txt"),
    ]
    var hidden = [True, True, False, False]
    for i in range(len(users)):
        var tool = _answering(
            users[i], fixture_text("account/admin-members.txt"), _on_stderr(fixture_text("account/token-enabled.txt"))
        )
        assert_true(section_eq(_collect(tool), _section_of(True, True, True, hidden[i], 0)), users[i])


# Proves a Mac with no update-account file reports the state all false and runs no program. Catches a program run for a Mac with
# no update account.
def test_a_mac_with_no_update_account_file_reports_all_false_and_runs_nothing() raises:
    var tool = KeyedToolRunner()
    var section = _collect_from(tool, FixedName(Optional[String]()))
    assert_true(section_eq(section, _section_of(False, False, False, False, 0)))
    assert_equal(len(tool.calls()), 0)


# Proves a source that cannot give the name fails the look with its reason, unchanged, and no program is run. Catches a failure
# read as no account.
def test_a_source_that_fails_fails_the_collection_with_its_reason() raises:
    var tool = KeyedToolRunner()
    var failure = String()
    try:
        _ = _collect_from(tool, FixedName(Optional[String](), Optional[String]("the file is odd")))
    except e:
        failure = e.copy()
    assert_equal(failure, "the file is odd")
    assert_equal(len(tool.calls()), 0)


# Proves a `dscl` exit of 56 (no such record) reports the state all false and reads neither the admin group nor the token status.
# Catches a record not found read as a failure.
def test_an_account_dscl_does_not_know_is_absent_and_nothing_else_is_read() raises:
    var tool = KeyedToolRunner()
    tool.always(DSCL, _user_args(), exited(56, "", "hkupdate: record not found\n"))
    assert_true(section_eq(_collect(tool), _section_of(False, False, False, False, 0)))
    assert_true(_calls(tool, DSCL) == [_user_args()])
    assert_equal(len(tool.calls_of(SYSADMINCTL)), 0)


# Proves a status with neither the enabled nor the disabled line reads as no token and counts one unparsed line. Catches a token
# status guessed at.
def test_a_status_with_neither_line_is_no_token_and_one_unparsed_line() raises:
    var tool = _answering(
        fixture_text("account/user-hidden.txt"),
        fixture_text("account/admin-members.txt"),
        _on_stderr(fixture_text("account/token-unknown.txt")),
    )
    assert_true(section_eq(_collect(tool), _section_of(True, True, False, True, 1)))


# Proves a `dscl` exit other than 0 and 56 on the user record fails the look with the step and the exit code alone, without the
# account's name or the standard error. Catches the account's name in a reason.
def test_a_failed_user_read_fails_with_the_exit_code_alone() raises:
    var tool = KeyedToolRunner()
    tool.always(DSCL, _user_args(), exited(64, "", "trouble with hkupdate\n"))
    var error = _failure(tool)
    assert_equal(error, "dscl read of the update account failed with exit code 64")
    assert_true("hkupdate" not in error)
    assert_equal(len(tool.calls_of(SYSADMINCTL)), 0)


# Proves a user read that cannot start fails the look with the step and why, without the name. Catches the name in a reason.
def test_a_user_read_that_cannot_start_fails_without_the_name() raises:
    var error = _failure(KeyedToolRunner())
    assert_equal(error, "dscl read of the update account could not be run: the fake has no answer")
    assert_true("hkupdate" not in error)


# Proves a failing read of the admin group fails the look with the step, the exit code and the first line of its standard error,
# and reads no token status. Catches a failed group read taken for no administrator.
def test_a_failed_admin_group_read_fails_the_look() raises:
    var tool = KeyedToolRunner()
    tool.always(DSCL, _user_args(), success(fixture_text("account/user-hidden.txt")))
    tool.always(DSCL, _admin_args(), exited(1, "", "group trouble\n"))
    var error = _failure(tool)
    assert_equal(error, "dscl read of the admin group failed with exit code 1: group trouble")
    assert_true("hkupdate" not in error)
    assert_equal(len(tool.calls_of(SYSADMINCTL)), 0)


# Proves a `sysadminctl` exit other than 0 fails the look with the step and the exit code alone, without the account's name or the
# standard error. Catches the account's name in a reason.
def test_a_failed_token_status_fails_with_the_exit_code_alone() raises:
    var tool = _answering(
        fixture_text("account/user-hidden.txt"),
        fixture_text("account/admin-members.txt"),
        exited(1, "", "no hkupdate here\n"),
    )
    var error = _failure(tool)
    assert_equal(error, "sysadminctl -secureTokenStatus failed with exit code 1")
    assert_true("hkupdate" not in error)


# Proves a `sysadminctl` that cannot start fails the look with the step and why, without the account's name. Catches the name in a
# reason.
def test_a_token_status_that_cannot_start_fails_without_the_name() raises:
    var tool = KeyedToolRunner()
    tool.always(DSCL, _user_args(), success(fixture_text("account/user-hidden.txt")))
    tool.always(DSCL, _admin_args(), success(fixture_text("account/admin-members.txt")))
    var error = _failure(tool)
    assert_equal(error, "sysadminctl -secureTokenStatus could not be run: the fake has no answer")
    assert_true("hkupdate" not in error)


def _holds(bytes: List[UInt8], needle: String) -> Bool:
    """Whether `needle` is among `bytes`."""
    var wanted = needle.as_bytes()
    var n = len(wanted)
    for start in range(len(bytes) - n + 1):
        var same = True
        for k in range(n):
            if bytes[start + k] != wanted[k]:
                same = False
                break
        if same:
            return True
    return False


def _account_file(name: String, mode: Int) raises -> String:
    """The file `update-account` in a scratch directory holding the account `hkupdate` and `PASSWORD`, with `mode`."""
    var path = join(scratch(name), "update-account")
    write_private(path, String("name=hkupdate\npassword=" + String(PASSWORD) + "\n").as_bytes())
    chmod(path, mode)
    return path^


def _file_name(path: String) raises String -> Optional[String]:
    return AccountFile(path, geteuid()).name()


# Proves a 0600 file of the owner gives the account's name. Catches a good file refused.
def test_a_private_file_of_the_owner_gives_its_name() raises:
    var found = _file_name(_account_file("look_account_good", 0o600))
    assert_equal(found.value(), "hkupdate")


# Proves a file that is not there gives no name and no error. Catches a missing file read as an error.
def test_a_missing_file_gives_no_name() raises:
    var found = _file_name(join(scratch("look_account_missing"), "update-account"))
    assert_true(not found)


# Proves a 0644 file is refused with the reader's text, which names the file and the mode and holds no byte of the file. Catches a
# readable file read, or its password in a reason.
def test_a_readable_file_is_refused_with_the_readers_text() raises:
    var path = _account_file("look_account_mode", 0o644)
    var failure = String()
    try:
        _ = _file_name(path)
    except e:
        failure = e.copy()
    assert_equal(failure, "the update-account file " + path + " has mode 0644, not 0600")
    assert_true(String(PASSWORD) not in failure)


# Proves the password of a real file is in no byte of the section's report and in no argument of any call, while the collector still
# reports the state. Catches the password leaving the reader.
def test_the_password_is_in_no_report_byte_and_no_argument() raises:
    var path = _account_file("look_account_password", 0o600)
    var tool = _answering(
        fixture_text("account/user-hidden.txt"),
        fixture_text("account/admin-members.txt"),
        _on_stderr(fixture_text("account/token-enabled.txt")),
    )
    var section = UpdateAccountFacts[KeyedToolRunner, AccountFile](
        AccountFile(path, geteuid()), tool.copy()
    ).collect(_look())
    assert_true(section_eq(section, _section_of(True, True, True, True, 0)))
    var bytes = encode_proto(section.mac.value())
    assert_true(len(bytes) > 0)
    assert_true(not _holds(bytes, String(PASSWORD)))
    var count = 0
    var calls = tool.calls()
    for i in range(len(calls)):
        for j in range(len(calls[i].args)):
            count += 1
            assert_true(String(PASSWORD) not in calls[i].args[j])
    assert_equal(count, 11)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
