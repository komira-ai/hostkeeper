# =============================================================================
# ssh_host_mac.mojo -- a Mac's `SshHost`: the sshd setup's flow and files as on Linux, with what differs behind the port.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_host_mac.rs (docs/design/ssh-through-coordinator.md, sections 3 and 6).
#
# Before any write (`prepare`), in this order: `/etc/ssh/sshd_config` must have an `Include` of `/etc/ssh/sshd_config.d/*` that
# is read for every connection (a line before any `Match`), else `no_include` (the daemon never edits a file Apple owns); the
# login user is the one the record names, which must be an account, or, for an empty one, the single local administrator
# (`MacAdmin`), else `no_login_user`; when the group `com.apple.access_ssh` exists, only its members (and the members of
# `admin`, when the group nests it) may log in over ssh, and a login user it does not admit is `blocked_by_access_group`, the
# group untouched; and `password_auth = off` is `unsupported`, since a Mac has no shadow file to prove an account has no password
# path.
#
# The unit is Remote Login under launchd (`SshdUnit.launchd()`). `start` is `MacSsh.ensure_remote_login`; there is no reload:
# launchd starts sshd per connection. The rest (`sshd -T -C`, `id -Gn`, `ssh-keygen`, the host keys) is the Linux host's
# (`SystemHost`), and the accounts with keys are read from `dscl`. A reason names a fixed word, never an account.
#
# Deviations from the Rust:
#   * `MacHost` is generic over its command runner, its tool runner and its log, where Rust holds trait objects; `mac_host_system`
#     takes only the log and makes the process runner itself (Rust's `MacHost::system` takes the runner as well). Every tool is
#     one `ToolRunner` that is given its program per run (`DSCL`), where Rust makes a `LaunchctlProcess` per program path.
#   * Rust's `MacHost::new` takes a closure making the tools; here the three tool runners are passed in directly.
#   * Words of a line and the split of a `dscl -list` line are made at ASCII white space and at Mojo's `split()`, where Rust splits
#     at Unicode white space.
# =============================================================================

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner, run_tool
from hostkeeper_install._text import ascii_lower, lines, trim, utf8_lossy
from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_steps._sys import join, read_text

from hostkeeper_daemon_ssh.login_account import (
    USERS,
    AccountError,
    MacAdmin,
    dscl_value,
    group_members,
)
from hostkeeper_daemon_ssh.mac_ssh import MacSsh, NO_RECORD
from hostkeeper_daemon_ssh.mac_tools import DSCL, TOOL_DEADLINE_SECS
from hostkeeper_daemon_ssh.ssh_effective import Effective, Listen
from hostkeeper_daemon_ssh.ssh_files import Refused, SshState, plain
from hostkeeper_daemon_ssh.ssh_host import SshAccount, SshHost, SshdUnit, SystemHost, Tools, UnitError

comptime SSHD_CONFIG = "/etc/ssh/sshd_config"
"""sshd's configuration file, which Apple owns."""
comptime INCLUDE_DIR = "/etc/ssh/sshd_config.d"
"""The directory the daemon's drop-in goes in, as an `Include` names it."""
comptime ACCESS_RECORD = "/Groups/com.apple.access_ssh"
"""The group whose members alone may log in over ssh, when it exists."""
comptime ADMIN_GROUP_GUID = "ABCDEFAB-CDEF-ABCD-EFAB-CDEF00000050"
"""The group id (GeneratedUID) of the `admin` group, which a group lists in `NestedGroups`."""
comptime NAME_MAX: Int = 32
"""The longest login user name, as the record's own check allows."""


def _unreadable() -> Refused:
    """`dscl` could not give an answer the setup can read."""
    return Refused(SshState.UNSUPPORTED, "dscl")


def _is_blank(byte: UInt8) -> Bool:
    """Whether `byte` is ASCII white space."""
    return byte == 32 or (byte >= 9 and byte <= 13)


def _words(line: String) -> List[String]:
    """The words of `line`, split at runs of white space."""
    var out = List[String]()
    for word in line.split():
        out.append(String(word))
    return out^


def includes_drop_in_dir(text: String) -> Bool:
    """Whether `sshd_config` reads the drop-in directory for every connection: an `Include` line naming
    `/etc/ssh/sshd_config.d/*` or `*.conf` (or the same relative to `/etc/ssh`), before the first `Match` line, since an
    `Include` inside a `Match` block applies to some connections only. Keywords are not case sensitive; a line starting with `#`
    is a comment."""
    var known = List[String]()
    known.append(String(INCLUDE_DIR) + "/*")
    known.append(String(INCLUDE_DIR) + "/*.conf")
    known.append(String("sshd_config.d/*"))
    known.append(String("sshd_config.d/*.conf"))
    for line in lines(text):
        var words = _words(line)
        if len(words) == 0:
            continue
        var keyword = ascii_lower(words[0])
        if keyword == "match":
            return False
        if keyword == "include":
            for i in range(1, len(words)):
                for name in known:
                    if name == words[i]:
                        return True
    return False


struct MacHost[R: CommandRunner, T: ToolRunner, L: Log](SshHost, Movable):
    """A Mac as the sshd setup's host."""

    var inner: SystemHost[Self.R]
    """The `sshd`, `id`, `ssh-keygen` and host key steps, which are the Linux host's."""
    var remote_login: MacSsh[Self.T]
    var dscl: Self.T
    var admin: MacAdmin[Self.T]
    var sshd_config: String
    var log: Self.L
    var deadline_secs: UInt64

    def __init__(
        out self,
        runner: Self.R,
        tools: Tools,
        launchctl: Self.T,
        dscl: Self.T,
        dseditgroup: Self.T,
        sshd_config: String,
        var log: Self.L,
        deadline_secs: UInt64,
    ):
        """A Mac whose `sshd`, `ssh-keygen` and `id` run through `runner` at `tools`, whose `launchctl`, `dscl` and
        `dseditgroup` are the given runners (each ended after `deadline_secs`), and whose `sshd_config` is at `sshd_config`."""
        self.inner = SystemHost[Self.R](runner.copy(), tools.copy())
        self.remote_login = MacSsh[Self.T](launchctl.copy(), dscl.copy(), dseditgroup.copy(), deadline_secs)
        self.dscl = dscl.copy()
        self.admin = MacAdmin[Self.T](dscl.copy(), deadline_secs)
        self.sshd_config = sshd_config.copy()
        self.log = log^
        self.deadline_secs = deadline_secs

    def _check_include(self) raises Refused:
        """`sshd_config` includes the drop-in directory for every connection."""
        var text: String
        try:
            text = read_text(self.sshd_config)
        except _:
            raise Refused(SshState.NO_INCLUDE, "sshd_config")
        if not includes_drop_in_dir(text):
            raise Refused(SshState.NO_INCLUDE, "Include")

    def _login_user(self, requested: String) raises Refused -> String:
        """The account that takes the certificates."""
        if requested.byte_length() == 0:
            try:
                return self.admin.login_account().name.copy()
            except e:
                if e.kind == AccountError.REFUSED:
                    raise Refused(SshState.NO_LOGIN_USER, "administrator")
                raise _unreadable()
        if not plain(requested, NAME_MAX):
            raise Refused(SshState.CONFIG_INVALID, "login_user")
        var record = String(USERS) + "/" + requested
        var args: List[String] = [".", "-read", record, "UniqueID"]
        var code: Optional[Int]
        try:
            code = run_tool(self.dscl, "dscl read of a user record", DSCL, args, self.deadline_secs).code
        except _:
            raise _unreadable()
        if code and code.value() == 0:
            return requested.copy()
        raise Refused(SshState.NO_LOGIN_USER, "not_an_account")

    def _admin_members(self) raises Refused -> List[String]:
        """The members of the `admin` group."""
        var args: List[String] = [".", "-read", "/Groups/admin", "GroupMembership"]
        try:
            var output = run_tool(self.dscl, "dscl read of the admin group", DSCL, args, self.deadline_secs)
            return group_members(utf8_lossy(Span(output.stdout)))
        except _:
            raise _unreadable()

    def _check_access_group(self, user: String) raises Refused:
        """`com.apple.access_ssh`, when it exists, admits `user`. Nothing is edited."""
        var args: List[String] = [".", "-read", ACCESS_RECORD, "GroupMembership", "NestedGroups"]
        var text: String
        var code: Optional[Int]
        var stderr: String
        try:
            var output = run_tool(self.dscl, "dscl read of the ssh access group", DSCL, args, self.deadline_secs)
            text = utf8_lossy(Span(output.stdout))
            code = output.code
            stderr = output.stderr_text()
        except _:
            raise _unreadable()
        if not code or code.value() != 0:
            var said = text + stderr
            for mark in NO_RECORD():
                if mark in said:
                    return
            raise _unreadable()
        var nests_admin = False
        var nested = dscl_value(text, "NestedGroups")
        if nested:
            for guid in _words(nested.value()):
                if ascii_lower(guid) == ascii_lower(String(ADMIN_GROUP_GUID)):
                    nests_admin = True
                    break
        var admitted = False
        for member in group_members(text):
            if member == user:
                admitted = True
                break
        if not admitted and nests_admin:
            for member in self._admin_members():
                if member == user:
                    admitted = True
                    break
        if not admitted:
            raise Refused(SshState.BLOCKED_BY_ACCESS_GROUP, "access_ssh_group")

    # --- SshHost ---

    def prepare(self, requested: String, passwords_off: Bool) raises Refused -> String:
        self._check_include()
        var user = self._login_user(requested)
        self._check_access_group(user)
        if passwords_off:
            raise Refused(SshState.UNSUPPORTED, "password_auth")
        return user^

    def unit(self) raises UnitError -> SshdUnit:
        return SshdUnit.launchd()

    def start(self, unit: SshdUnit) raises String:
        try:
            self.remote_login.ensure_remote_login(self.log)
        except error:
            raise String(error)

    def reload(self, unit: SshdUnit) raises String:
        self.inner.reload(unit)

    def check_config(self, candidate: String) raises String:
        self.inner.check_config(candidate)

    def effective(self, user: String) raises String -> Effective:
        return self.inner.effective(user)

    def groups(self, user: String) -> List[String]:
        return self.inner.groups(user)

    def banner(self, address: Listen) raises String:
        self.inner.banner(address)

    def accounts(self) -> List[SshAccount]:
        """The accounts with a non-empty `authorized_keys` in their home, from the directory service; none when it cannot be
        read. No account is marked as having a password."""
        var found = List[SshAccount]()
        var args: List[String] = [".", "-list", USERS, "NFSHomeDirectory"]
        var text: String
        try:
            var output = run_tool(self.dscl, "dscl list of homes", DSCL, args, self.deadline_secs)
            text = utf8_lossy(Span(output.stdout))
        except _:
            return found^
        for line in lines(text):
            var bytes = line.as_bytes()
            var cut = -1
            for i in range(len(bytes)):
                if _is_blank(bytes[i]):
                    cut = i
                    break
            if cut < 0:
                continue
            var name = String(line[byte=:cut])
            var home = trim(String(line[byte = cut + 1 :]))
            var keys = join(home, ".ssh/authorized_keys")
            var size = 0
            try:
                var facts = stat_follow(keys)
                if facts:
                    size = facts.value().size
            except _:
                size = 0
            if size > 0:
                found.append(SshAccount(name^, True, False))
        return found^

    def host_key_fingerprints(self) -> List[String]:
        return self.inner.host_key_fingerprints()

    def revocations(self, ca_keys: List[String], serials: List[UInt64]) raises String -> List[UInt8]:
        return self.inner.revocations(ca_keys, serials)


def mac_host_system[L: Log](var log: L) -> MacHost[ProcessRunner, ProcessToolRunner, L]:
    """The Mac itself: its programs and `sshd_config`, each program bounded by `TOOL_DEADLINE_SECS`."""
    return MacHost[ProcessRunner, ProcessToolRunner, L](
        ProcessRunner(MAX_STDOUT),
        Tools.macos(),
        ProcessToolRunner(),
        ProcessToolRunner(),
        ProcessToolRunner(),
        String(SSHD_CONFIG),
        log^,
        TOOL_DEADLINE_SECS,
    )
