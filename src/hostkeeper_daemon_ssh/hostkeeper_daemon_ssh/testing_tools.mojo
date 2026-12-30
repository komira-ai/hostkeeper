# =============================================================================
# testing_tools.mojo -- a tool of the ssh tests that answers by its arguments: the scripted `FakeLaunchctl` of the Rust tests.
# =============================================================================
#
# The port of the `FakeLaunchctl` of crates/hostkeeper-launchd (`then`, `always`, `calls`) as the tests of `login_account` and
# `mac_ssh` use it: the answers are keyed by the argument list of the call, and a test keeps one copy of the handle and gives
# another to the code under test.
#
# Deviations from the Rust:
#   * An answer is for an argument list, as in the Rust; the program is not part of the key (the Rust runner holds the program),
#     and every call is kept with its program and its deadline in `calls`.
#   * `on` and `on_failure` queue an answer for an argument list: each call with those arguments takes the next one, and the last
#     one stays for every later call (Rust's `then` for all but the last, `always` for the last). `always` and `always_failure`
#     replace what was queued for the arguments, as the Rust `always` replaces the answer it had.
#   * A call whose arguments have no answer ends with `otherwise`, when the test gave one, else with the failure
#     `ToolFailure.spawn("no answer")` (the Rust's text is `the fake has no answer`).
#   * The handle is an `ArcPointer` over a state behind komira's `SpinMutex`; the fake needs no `Send + Sync`.
#
# It also holds what the `login_account` and `mac_ssh` tests share, as the Rust test files hold it each: the `dscl` Mac of
# `login_account_tests.rs` (`mac_dscl`), the `Rig` of `mac_ssh_tests.rs` (`MacRig`), and the argument lists of both.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput, ToolRunner
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_ssh.login_account import USERS, Account, AccountError, AccountSource
from hostkeeper_daemon_ssh.mac_ssh import MacSsh, MacSshError

comptime NO_ANSWER = "no answer"
"""The reason of the failure a call with no answer ends with."""


struct _Reply(Copyable, Movable):
    """What one call ends with: an output or a failure."""

    var output: Optional[ToolOutput]
    var failure: Optional[ToolFailure]

    def __init__(out self, var output: Optional[ToolOutput], var failure: Optional[ToolFailure]):
        self.output = output^
        self.failure = failure^


struct _Slot(Copyable, Movable):
    """The answers of one argument list, and how many calls have taken one."""

    var args: List[String]
    var replies: List[_Reply]
    var taken: Int

    def __init__(out self, var args: List[String]):
        self.args = args^
        self.replies = List[_Reply]()
        self.taken = 0


struct _State(Movable):
    var lock: SpinMutex
    var slots: List[_Slot]
    var other: Optional[_Reply]
    var calls: List[ToolCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.slots = List[_Slot]()
        self.other = None
        self.calls = List[ToolCall]()


def not_loaded() -> ToolOutput:
    """What `launchctl print` of a job that is not loaded ends with: exit code 113 and `Could not find service: system/x`."""
    return ToolOutput.exit(113, "Could not find service: system/x")


struct ArgsToolRunner(ToolRunner, Copyable, Movable):
    """A tool that answers what it is told for the arguments of a call, and keeps every call. A handle: copies share one script."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        """A tool with no answer: every call fails with `no answer` until the test says more."""
        self._state = ArcPointer[_State](_State())

    def _slot(self, args: List[String]) -> Int:
        """The place of the slot of `args`, made when there is none. The lock is held by the caller."""
        for i in range(len(self._state[].slots)):
            if self._state[].slots[i].args == args:
                return i
        self._state[].slots.append(_Slot(args.copy()))
        return len(self._state[].slots) - 1

    def _push(self, args: List[String], var reply: _Reply, replace: Bool):
        self._state[].lock.lock()
        var at = self._slot(args)
        if replace:
            self._state[].slots[at].replies = List[_Reply]()
            self._state[].slots[at].taken = 0
        self._state[].slots[at].replies.append(reply^)
        self._state[].lock.unlock()

    def on(self, args: List[String], var output: ToolOutput):
        """The next call with `args` not yet answered ends with `output`; the last answer given stays for every later call."""
        self._push(args, _Reply(Optional[ToolOutput](output^), Optional[ToolFailure]()), False)

    def on_failure(self, args: List[String], var failure: ToolFailure):
        """The next call with `args` not yet answered fails with `failure`; the last answer given stays for later calls."""
        self._push(args, _Reply(Optional[ToolOutput](), Optional[ToolFailure](failure^)), False)

    def always(self, args: List[String], var output: ToolOutput):
        """Every call with `args` ends with `output`, whatever was queued for them before."""
        self._push(args, _Reply(Optional[ToolOutput](output^), Optional[ToolFailure]()), True)

    def always_failure(self, args: List[String], var failure: ToolFailure):
        """Every call with `args` fails with `failure`, whatever was queued for them before."""
        self._push(args, _Reply(Optional[ToolOutput](), Optional[ToolFailure](failure^)), True)

    def otherwise(self, var output: ToolOutput):
        """Every call whose arguments have no answer ends with `output`."""
        self._state[].lock.lock()
        self._state[].other = Optional[_Reply](_Reply(Optional[ToolOutput](output^), Optional[ToolFailure]()))
        self._state[].lock.unlock()

    def calls(self) -> List[ToolCall]:
        """Every call, in order, with its program and its deadline."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def arg_lists(self) -> List[List[String]]:
        """The arguments of every call, in order."""
        var out = List[List[String]]()
        for call in self.calls():
            out.append(call.args.copy())
        return out^

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        self._state[].lock.lock()
        self._state[].calls.append(ToolCall(program, args.copy(), deadline_secs))
        var reply = Optional[_Reply]()
        for i in range(len(self._state[].slots)):
            if self._state[].slots[i].args == args:
                var at = min(self._state[].slots[i].taken, len(self._state[].slots[i].replies) - 1)
                self._state[].slots[i].taken += 1
                reply = Optional[_Reply](self._state[].slots[i].replies[at].copy())
                break
        if not reply and self._state[].other:
            reply = Optional[_Reply](self._state[].other.value().copy())
        self._state[].lock.unlock()
        if not reply:
            raise ToolFailure.spawn(NO_ANSWER)
        var taken = reply.take()
        if taken.failure:
            raise taken.failure.take()
        return taken.output.take()


# -- the arguments of the tool calls of a Mac ---------------------------------------------------------------------------------


def dscl_list_args() -> List[String]:
    """The arguments of the `dscl` list of the users and their uids."""
    return [".", "-list", "/Users", "UniqueID"]


def dscl_admins_args() -> List[String]:
    """The arguments of the `dscl` read of the members of the group `admin`."""
    return [".", "-read", "/Groups/admin", "GroupMembership"]


def dscl_user_args(name: String) -> List[String]:
    """The arguments of the `dscl` read of the record of the user `name`."""
    return [".", "-read", String(USERS) + "/" + name, "NFSHomeDirectory", "PrimaryGroupID", "IsHidden"]


def print_args() -> List[String]:
    """The arguments of `launchctl print` of sshd's job."""
    return ["print", "system/com.openssh.sshd"]


def enable_args() -> List[String]:
    """The arguments of `launchctl enable` of sshd's job."""
    return ["enable", "system/com.openssh.sshd"]


def bootstrap_args() -> List[String]:
    """The arguments of `launchctl bootstrap` of sshd's plist."""
    return ["bootstrap", "system", "/System/Library/LaunchDaemons/ssh.plist"]


def group_read_args() -> List[String]:
    """The arguments of the `dscl` read of the members of the ssh access group."""
    return [".", "-read", "/Groups/com.apple.access_ssh", "GroupMembership"]


def add_args() -> List[String]:
    """The arguments of the `dseditgroup` that adds the account `alice` to the ssh access group."""
    return ["-o", "edit", "-a", "alice", "-t", "user", "com.apple.access_ssh"]


comptime LOADED = "system/com.openssh.sshd = {\n\tstate = running\n}\n"
"""What `launchctl print` writes for a loaded sshd job."""

comptime DEADLINE_SECS: UInt64 = 20
"""The deadline the tests give the steps' tools."""


def alice() -> Account:
    """The login account of the `mac_ssh` tests: alice, uid 501, group 20, home `alice` under `USERS`."""
    return Account("alice", 501, 20, String(USERS) + "/alice")


# -- the dscl of a Mac ----------------------------------------------------------------------------------------------------------


@fieldwise_init
struct Record(Copyable, Movable):
    """What `dscl -read` of one user's record writes."""

    var name: String
    """The user the record is of."""
    var text: String
    """What `dscl` writes for it."""


def mac_dscl(users: String, members: String, records: List[Record]) -> ArgsToolRunner:
    """A `dscl` that lists `users`, has `members` of `admin`, and answers each of `records` for its user: the `mac` of the Rust
    `login_account_tests.rs`, whose answers every call gets (`always`)."""
    var dscl = ArgsToolRunner()
    dscl.always(dscl_list_args(), ToolOutput.success(users))
    dscl.always(dscl_admins_args(), ToolOutput.success(members))
    for record in records:
        dscl.always(dscl_user_args(record.name), ToolOutput.success(record.text))
    return dscl^


def account_error[S: AccountSource](source: S) raises -> AccountError:
    """The error `login_account` of `source` fails with; raises when it gives an account."""
    try:
        _ = source.login_account()
    except e:
        return e.copy()
    raise Error("the source gave an account")


# -- the three programs of a Mac ------------------------------------------------------------------------------------------------


struct MacRig(Movable):
    """The `Rig` of the Rust `mac_ssh_tests.rs`: the steps over three scripted tools, the tools, and what the steps logged."""

    var steps: MacSsh[ArgsToolRunner]
    var launchctl: ArgsToolRunner
    var dscl: ArgsToolRunner
    var dseditgroup: ArgsToolRunner
    var notes: Notes

    def __init__(out self):
        """The steps over three tools that have no answer, with an empty log."""
        var launchctl = ArgsToolRunner()
        var dscl = ArgsToolRunner()
        var dseditgroup = ArgsToolRunner()
        self.steps = MacSsh(launchctl.copy(), dscl.copy(), dseditgroup.copy(), DEADLINE_SECS)
        self.launchctl = launchctl^
        self.dscl = dscl^
        self.dseditgroup = dseditgroup^
        self.notes = Notes()

    def log(self) -> AlertSink:
        """The log the steps are given: its lines are `notes`."""
        return AlertSink.into(self.notes)

    def lines(self) -> List[String]:
        """What the steps logged, in order."""
        return self.notes.lines()

    def remote_login(self) raises MacSshError:
        """`ensure_remote_login` with the rig's log."""
        self.steps.ensure_remote_login(self.log())

    def access(self, account: Account) raises MacSshError:
        """`ensure_access` of `account` with the rig's log."""
        self.steps.ensure_access(account, self.log())

    def ensure(self, account: Account) raises MacSshError:
        """`ensure` of `account` with the rig's log."""
        self.steps.ensure(account, self.log())

    def remote_login_error(self) raises -> MacSshError:
        """The error `ensure_remote_login` fails with; raises when it succeeds."""
        try:
            self.remote_login()
        except e:
            return e.copy()
        raise Error("Remote Login was ensured")

    def access_error(self, account: Account) raises -> MacSshError:
        """The error `ensure_access` fails with; raises when it succeeds."""
        try:
            self.access(account)
        except e:
            return e.copy()
        raise Error("the access group was ensured")

    def ensure_error(self, account: Account) raises -> MacSshError:
        """The error `ensure` fails with; raises when it succeeds."""
        try:
            self.ensure(account)
        except e:
            return e.copy()
        raise Error("the Mac was made ready")


def enabled() -> MacRig:
    """A rig whose sshd is not loaded and whose enable succeeds."""
    var rig = MacRig()
    rig.launchctl.always(print_args(), not_loaded())
    rig.launchctl.always(enable_args(), ToolOutput.success(""))
    return rig^
