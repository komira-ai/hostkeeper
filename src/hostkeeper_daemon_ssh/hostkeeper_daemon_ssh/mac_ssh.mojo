# =============================================================================
# mac_ssh.mojo -- what a Mac needs besides the file before an operator can log in: Remote Login on, and the account allowed.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_ssh.rs: `MacSsh` with `ensure_remote_login` (`launchctl print` of sshd's job, then
# `enable` and `bootstrap` only when it is not loaded, then `print` again) and `ensure_access` (the group `com.apple.access_ssh`,
# when it exists, gains the login account with `dseditgroup`). Each step looks first and changes only what is not so; every change
# is logged. An error names the step and its exit code, never an account.
#
# Deviations from the Rust:
#   * `MacSshError` is a struct with a `kind` (`REMOTE_LOGIN`, `ACCESS_GROUP`) and a `reason`; it writes the Rust `Display` texts.
#   * `MacSsh` holds three `ToolRunner`s of one type `T` (the Rust holds three `Box<dyn Launchctl>`) and the deadline in seconds,
#     and passes the program (`LAUNCHCTL`, `DSCL`, `DSEDITGROUP`) with every call, where the Rust ports hold the program and the
#     deadline.
#   * `NO_RECORD` is a function returning a list: a `List` cannot be a `comptime` value.
#   * `log` is a generic `Log`, the Rust `&dyn Log`.
# =============================================================================

from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon_maintenance.tool_runner import ToolOutput, ToolRunner, exit_failure, run_ok_named, run_tool

from hostkeeper_daemon_ssh.login_account import Account, group_members
from hostkeeper_daemon_ssh.mac_tools import ACCESS_SSH_GROUP, DSCL, DSEDITGROUP, LAUNCHCTL, SSHD_PLIST, SSHD_SERVICE

comptime ACCESS_GROUP = "com.apple.access_ssh"
"""The group whose members, when it exists, are the accounts that may log in by ssh."""


def NO_RECORD() -> List[String]:
    """What `dscl` says for a group record that does not exist: the error's name, and its number."""
    return ["eDSRecordNotFound", "-14136"]


struct MacSshError(Copyable, Equatable, Movable, Writable):
    """Why a Mac could not be made ready for ssh."""

    comptime REMOTE_LOGIN: Int = 0
    """Remote Login is not on and could not be turned on."""
    comptime ACCESS_GROUP: Int = 1
    """The login account could not be allowed to use ssh."""

    var kind: Int
    var reason: String

    def __init__(out self, kind: Int, reason: String):
        self.kind = kind
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.REMOTE_LOGIN:
            writer.write("Remote Login is not on: ", self.reason)
        else:
            writer.write("the login account is not allowed to use ssh: ", self.reason)


def _exited_zero(output: ToolOutput) -> Bool:
    """Whether the tool exited with code 0."""
    return Bool(output.code) and output.code.value() == 0


struct MacSsh[T: ToolRunner](Copyable, Movable):
    """The Mac's steps, over a runner for each program: `launchctl`, `dscl` and `dseditgroup`."""

    var launchctl: Self.T
    var dscl: Self.T
    var dseditgroup: Self.T
    var deadline_secs: UInt64

    def __init__(out self, launchctl: Self.T, dscl: Self.T, dseditgroup: Self.T, deadline_secs: UInt64):
        """The steps over the three runners, each call given `deadline_secs`."""
        self.launchctl = launchctl.copy()
        self.dscl = dscl.copy()
        self.dseditgroup = dseditgroup.copy()
        self.deadline_secs = deadline_secs

    def ensure[L: Log](self, account: Account, log: L) raises MacSshError:
        """Remote Login on, then `account` allowed to use ssh; the error of the first step that fails."""
        self.ensure_remote_login(log)
        self.ensure_access(account, log)

    def _launchctl(self, what: String, args: List[String]) raises MacSshError -> ToolOutput:
        """Runs `launchctl` with `args`; how it ended, or a `REMOTE_LOGIN` error for why it did not run."""
        try:
            return run_tool(self.launchctl, what, LAUNCHCTL, args, self.deadline_secs)
        except e:
            raise MacSshError(MacSshError.REMOTE_LOGIN, e)

    def ensure_remote_login[L: Log](self, log: L) raises MacSshError:
        """Remote Login on, as the module says; a `REMOTE_LOGIN` error naming the step and its exit code."""
        var what_print = "launchctl print of sshd"
        var print_args: List[String] = ["print", SSHD_SERVICE]
        if _exited_zero(self._launchctl(what_print, print_args)):
            return
        var whats: List[String] = ["launchctl enable of sshd", "launchctl bootstrap of sshd"]
        var steps: List[List[String]] = [["enable", SSHD_SERVICE], ["bootstrap", "system", SSHD_PLIST]]
        for i in range(len(steps)):
            var output = self._launchctl(whats[i], steps[i])
            if not _exited_zero(output):
                raise MacSshError(MacSshError.REMOTE_LOGIN, exit_failure(whats[i], output, True))
        var output = self._launchctl(what_print, print_args)
        if not _exited_zero(output):
            raise MacSshError(
                MacSshError.REMOTE_LOGIN,
                exit_failure("launchctl print of sshd after its enable and bootstrap", output, True),
            )
        log.line("ssh: Remote Login turned on (launchctl enable and bootstrap of " + SSHD_SERVICE + ")")

    def ensure_access[L: Log](self, account: Account, log: L) raises MacSshError:
        """`account` among the members of the access group, as the module says; an `ACCESS_GROUP` error naming the step and its
        exit code."""
        var what = "dscl read of the ssh access group"
        var output = ToolOutput.signaled()
        var read_args: List[String] = [".", "-read", ACCESS_SSH_GROUP, "GroupMembership"]
        try:
            output = run_tool(self.dscl, what, DSCL, read_args, self.deadline_secs)
        except e:
            raise MacSshError(MacSshError.ACCESS_GROUP, e)
        if not _exited_zero(output):
            var said = output.stdout_text() + output.stderr_text()
            var marks = NO_RECORD()
            for mark in marks:
                if mark in said:
                    return
            raise MacSshError(MacSshError.ACCESS_GROUP, exit_failure(what, output, True))
        var members = group_members(output.stdout_text())
        for member in members:
            if member == account.name:
                return
        var add_args = List[String]()
        add_args.append("-o")
        add_args.append("edit")
        add_args.append("-a")
        add_args.append(account.name)
        add_args.append("-t")
        add_args.append("user")
        add_args.append(ACCESS_GROUP)
        try:
            _ = run_ok_named(
                self.dseditgroup, "dseditgroup add to the ssh access group", DSEDITGROUP, add_args, self.deadline_secs
            )
        except e:
            raise MacSshError(MacSshError.ACCESS_GROUP, e)
        log.line("operator keys: the login account added to " + ACCESS_GROUP)
