# =============================================================================
# look_account.mojo -- the collector `update-account` of a Mac's maintenance look: the state of the update account.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_account.rs: whether the account is there, an administrator, holds a Secure
# Token and is hidden. The account's name comes from the root-only update-account file (`hostkeeper_daemon_mac.update_account`),
# through the port `AccountName`; a Mac without the file has no update account, and the state is all false with no program run.
# The rest is read with `dscl` (the user record, whose exit 56, `eDSRecordNotFound`, is read as the account being absent, and the
# group `admin`) and with `sysadminctl -secureTokenStatus`, which writes its answer to standard error, naming the account by its full
# name (`RealName`), and exits 0, also for an unknown user: both streams are read. An answer with neither the enabled nor the
# disabled line is counted as an unparsed line and reads as no token, never guessed. Nested groups are not followed.
#
# The password. This collector learns the name alone: the reader's one call gives the account, the name is copied out and the
# account, with its password, is dropped at once. The password is never read by this collector beyond that call and is never in an
# argument, a report, a log line or an error. The reason of a step whose arguments name the account (the user record, the Secure
# Token status) is the step and the exit code alone; the admin group's read, whose arguments name none, adds the first line of its
# standard error; a file that cannot be read is named by the reader's reason, which holds its path and the problem and no byte of it.
#
# Deviations from the Rust:
#   * One `ToolRunner` for `dscl` and `sysadminctl` (the program and the deadline go with each call), generic over it and over the
#     `AccountName`, where the Rust holds a `Launchctl` of each and a `Box<dyn AccountName>`; `account_facts_at_host` is
#     `UpdateAccountFacts::at_host`.
#   * `AccountFile.at_host` and the readers of `dscl` come from `hostkeeper_daemon_mac.update_account` and `dscl_text`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_daemon_mac.update_account import ROOT_UID, UPDATE_ACCOUNT_FILE, Problem, UpdateAccount, UpdateAccountError
from hostkeeper_install._text import lines
from hostkeeper_proto.agent_maintenance import MacUpdateFacts, UpdateAccountState

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_proto import new_mac
from hostkeeper_daemon_maintenance.dscl_text import group_members, is_hidden
from hostkeeper_daemon_maintenance.mac_tools import ACCOUNT_DEADLINE_SECS, DSCL, SYSADMINCTL
from hostkeeper_daemon_maintenance.texts import contains_name
from hostkeeper_daemon_maintenance.tool_runner import (
    ProcessToolRunner,
    ToolRunner,
    exit_failure,
    run_ok,
    run_tool,
)

comptime USERS = "/Users"
"""The directory service's path of the user records."""
comptime RECORD_NOT_FOUND: Int = 56
"""What `dscl` exits with for a record that is not there (`eDSRecordNotFound`)."""
comptime TOKEN_ENABLED = "Secure token is ENABLED for user"
"""What `sysadminctl -secureTokenStatus` writes for an account that holds a token."""
comptime TOKEN_DISABLED = "Secure token is DISABLED for user"
"""What it writes for an account that holds none."""


trait AccountName(Copyable, Deinitable, Movable):
    """Where the update account's name is found."""

    def name(self) raises String -> Optional[String]:
        """The update account's name, or none when the Mac has no update-account file; why a file that is there gives no name (the
        reason never holds a byte of the file)."""
        ...


struct AccountFile(AccountName, Copyable, Movable):
    """The name of the account in the update-account file."""

    var path: String
    var owner: UInt32

    def __init__(out self, path: String, owner: UInt32):
        """The account in the file at `path`, which must be owned by `owner`."""
        self.path = path.copy()
        self.owner = owner

    @staticmethod
    def at_host() -> Self:
        """The account in the host's own file (`UPDATE_ACCOUNT_FILE`, owned by `ROOT_UID`)."""
        return Self(String(UPDATE_ACCOUNT_FILE), ROOT_UID)

    def name(self) raises String -> Optional[String]:
        try:
            return Optional[String](UpdateAccount.read(self.path, self.owner).name())
        except error:
            if error.problem.kind == Problem.MISSING:
                return None
            raise String(error)


def secure_token[T: ToolRunner](tool: T, name: String) raises String -> Tuple[Bool, UInt32]:
    """Whether `name` holds a Secure Token, read with `sysadminctl -secureTokenStatus`, and how many lines of the answer were none
    that is known: an answer with neither the enabled nor the disabled line, on either stream, reads as no token and one unparsed
    line. The reason of a run that fails is the step and the exit code alone (the arguments name the account)."""
    var what = "sysadminctl -secureTokenStatus"
    var output = run_tool(tool, what, SYSADMINCTL, [String("-secureTokenStatus"), name], ACCOUNT_DEADLINE_SECS)
    if not output.code or output.code.value() != 0:
        raise exit_failure(what, output, False)
    var all = lines(output.stdout_text() + "\n" + output.stderr_text())
    for i in range(len(all)):
        if TOKEN_ENABLED in all[i]:
            return (True, UInt32(0))
        if TOKEN_DISABLED in all[i]:
            return (False, UInt32(0))
    return (False, UInt32(1))


def _section(state: UpdateAccountState, unparsed: UInt32) -> Section:
    """The section that carries `state` and `unparsed`."""
    var facts = new_mac()
    facts.update_account = Optional[UpdateAccountState](state.copy())
    var section = Section.empty()
    section.mac = Optional[MacUpdateFacts](facts^)
    section.unparsed = unparsed
    return section^


struct UpdateAccountFacts[T: ToolRunner, N: AccountName](Collector, Copyable, Movable):
    """The collector `update-account`: the state of the update account."""

    var account: Self.N
    var tool: Self.T
    """Runs `dscl` and `sysadminctl`."""

    def __init__(out self, var account: Self.N, var tool: Self.T):
        self.account = account^
        self.tool = tool^

    def name(self) -> String:
        return "update-account"

    def collect(self, look: Look) raises String -> Section:
        var name = self.account.name()
        if not name:
            return _section(UpdateAccountState(False, False, False, False), 0)
        var account = name.value().copy()
        var what = "dscl read of the update account"
        var user = String(USERS) + "/" + account
        var record = run_tool(
            self.tool, what, DSCL, [String("."), String("-read"), user, String("RecordName"), String("IsHidden")], ACCOUNT_DEADLINE_SECS
        )
        var hidden = False
        if record.code and record.code.value() == 0:
            hidden = is_hidden(record.stdout_text())
        elif record.code and record.code.value() == RECORD_NOT_FOUND:
            return _section(UpdateAccountState(False, False, False, False), 0)
        else:
            raise exit_failure(what, record, False)
        var admins = run_ok(
            self.tool,
            "dscl read of the admin group",
            DSCL,
            [String("."), String("-read"), String("/Groups/admin"), String("GroupMembership")],
            ACCOUNT_DEADLINE_SECS,
        )
        var admin = contains_name(group_members(admins), account)
        var token = secure_token(self.tool, account)
        return _section(UpdateAccountState(True, admin, token[0], hidden), token[1])


def account_facts_at_host() -> UpdateAccountFacts[ProcessToolRunner, AccountFile]:
    """The collector over the host's own file and programs."""
    return UpdateAccountFacts[ProcessToolRunner, AccountFile](AccountFile.at_host(), ProcessToolRunner.in_c_locale())
