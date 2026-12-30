# =============================================================================
# login_account.mojo -- which account takes the operator keys: root on Linux, the one local administrator on a Mac.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/login_account.rs: `Account`, `AccountError`, `AccountSource`, `LinuxRoot` (the root line
# of a passwd file), `MacAdmin` (the one local administrator, found through `dscl`), and the readers of what `dscl -read` writes
# (`dscl_value`, `is_hidden`, `group_members`). The tool-running helpers of that file (`run`, `run_ok`, `run_ok_named`,
# `exit_failure`, `run_failure`) are those of `hostkeeper_daemon_maintenance.tool_runner`, which `mac_ssh` and this module call.
#
# Deviations from the Rust:
#   * `AccountError` is a struct with a `kind` (`REFUSED`, `FAILED`) and a `reason`, the shape the other enums here have; it
#     writes the reason alone, as the Rust `Display` does.
#   * the `home` of `Account` is a `String`, the Rust `PathBuf`.
#   * `MacAdmin` takes the program's runner and the deadline in seconds, and passes the program `DSCL` with every call, where the
#     Rust `Launchctl` port holds the program and the deadline; it is generic over its runner, not a `Box<dyn Launchctl>`.
#   * The numbers of a passwd line and of a `dscl` list are read by `_parse_u32`, which is `u32::from_str`: decimal digits with an
#     optional leading `+`, no overflow. White space is split at Mojo's `String.split()`, ASCII and Unicode white space as Rust's
#     `split_whitespace`.
#   * The Rust `fs::read_to_string` error is the `IoError` of `hostkeeper_steps._sys.read_text`, whose text is the same.
# =============================================================================

from hostkeeper_install._text import ascii_lower, lines, trim
from hostkeeper_steps._sys import IoError, read_text

from hostkeeper_daemon_maintenance.tool_runner import ToolRunner, run_ok, run_ok_named

from hostkeeper_daemon_ssh.mac_tools import DSCL

comptime PASSWD = "/etc/passwd"
"""The passwd file of a Linux host."""

comptime FIRST_USER_UID: UInt32 = 501
"""The lowest uid of a Mac's own user accounts."""

comptime USERS = "/Users"
"""The directory service's node of the local user records."""

comptime _NATIVE = "dsAttrTypeNative:"
"""The prefix `dscl -read` writes before an attribute with no standard name: macOS 27.2.1 writes a hidden account's `IsHidden` as
`dsAttrTypeNative:IsHidden: 1`."""


struct Account(Copyable, Equatable, Movable, Writable):
    """The account the operator keys go to."""

    var name: String
    var uid: UInt32
    var gid: UInt32
    var home: String
    """The account's home directory, whose `.ssh` holds the file."""

    def __init__(out self, name: String, uid: UInt32, gid: UInt32, home: String):
        self.name = name.copy()
        self.uid = uid
        self.gid = gid
        self.home = home.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name and self.uid == other.uid and self.gid == other.gid and self.home == other.home
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Account { name: ", self.name, ", uid: ", self.uid, ", gid: ", self.gid, ", home: ", self.home, " }"
        )


struct AccountError(Copyable, Equatable, Movable, Writable):
    """Why a source gives no account."""

    comptime REFUSED: Int = 0
    """The host has no account the rule picks, so trying again changes nothing until the host does."""
    comptime FAILED: Int = 1
    """A tool or a file could not be read, so the next set tries again."""

    var kind: Int
    var reason: String

    def __init__(out self, kind: Int, reason: String):
        self.kind = kind
        self.reason = reason.copy()

    @staticmethod
    def refused(reason: String) -> Self:
        """The host has no account the rule picks, for `reason`."""
        return Self(Self.REFUSED, reason)

    @staticmethod
    def failed(reason: String) -> Self:
        """A tool or a file could not be read, for `reason`."""
        return Self(Self.FAILED, reason)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


trait AccountSource(Copyable, Deinitable, Movable):
    """Where the login account is found."""

    def login_account(self) raises AccountError -> Account:
        """The account the keys go to, found now; an `AccountError` as its kind says."""
        ...


def _parse_u32(text: String) -> Optional[UInt32]:
    """`text` as `u32::from_str` reads it: decimal digits with an optional leading `+`, and no overflow."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 1 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    while at < len(bytes):
        var b = bytes[at]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + UInt64(b - UInt8(ord("0")))
        if value > UInt64(UInt32.MAX):
            return None
        at += 1
    return Optional[UInt32](UInt32(value))


struct LinuxRoot(AccountSource, Copyable, Movable):
    """The account of a Linux host: `root`, read from a passwd file."""

    var passwd: String
    """The passwd file."""

    def __init__(out self, passwd: String):
        """The account of the passwd file `passwd`."""
        self.passwd = passwd.copy()

    @staticmethod
    def host() -> Self:
        """The account of the host's own passwd file (`PASSWD`)."""
        return Self(PASSWD)

    def login_account(self) raises AccountError -> Account:
        var text = String()
        try:
            text = read_text(self.passwd)
        except e:
            raise AccountError.failed("cannot read the passwd file " + self.passwd + ": " + String(e))
        var found = Optional[String]()
        for line in lines(text):
            var fields = line.split(":")
            if String(fields[0]) == "root":
                found = Optional[String](String(line))
                break
        if not found:
            raise AccountError.refused("the passwd file has no root account")
        var account = _root_of(found.value())
        if not account:
            raise AccountError.refused(
                "the root line of the passwd file is not name:password:uid:gid:gecos:home:shell with uid 0 and an absolute"
                " home"
            )
        return account.take()


def _root_of(line: String) -> Optional[Account]:
    """The account of the passwd line `line` of `root`: its uid must be 0, its home absolute."""
    var fields = line.split(":")
    if len(fields) < 6:
        return None
    var uid = _parse_u32(String(fields[2]))
    if not uid:
        return None
    var gid = _parse_u32(String(fields[3]))
    if not gid:
        return None
    var home = String(fields[5])
    if uid.value() == 0 and home.startswith("/"):
        return Optional[Account](Account(String(fields[0]), uid.value(), gid.value(), home))
    return None


def dscl_value(text: String, key: String) -> Optional[String]:
    """The value of `key` in what `dscl -read` wrote: the rest of its `Key:` line, or of its `dsAttrTypeNative:Key:` line, and the
    lines after it that start with white space, joined by a space; `None` when there is no such line (`dscl` writes `No such key:
    Key` for an absent key)."""
    var prefix = key + ":"
    var all = lines(text)
    var at = 0
    var value = String()
    var found = False
    while at < len(all):
        var line = all[at].copy()
        at += 1
        if line.startswith(_NATIVE):
            var rest = String(line[byte = _NATIVE.byte_length() :])
            line = rest^
        if line.startswith(prefix):
            value = trim(String(line[byte = prefix.byte_length() :]))
            found = True
            break
    if not found:
        return None
    while at < len(all):
        var line = all[at].copy()
        if not (line.startswith(" ") or line.startswith("\t")):
            break
        at += 1
        if value.byte_length() > 0:
            value += " "
        value += trim(line)
    return Optional[String](value^)


def is_hidden(record: String) -> Bool:
    """Whether the user record `dscl -read` wrote is hidden: its `IsHidden` (or `dsAttrTypeNative:IsHidden`, as macOS 27 writes it)
    is `1`, `yes` or `true`, in any case."""
    var value = dscl_value(record, "IsHidden")
    if not value:
        return False
    var lower = ascii_lower(value.value())
    return lower == "1" or lower == "yes" or lower == "true"


def group_members(text: String) -> List[String]:
    """The members of a group record `dscl -read` wrote: the words of its `GroupMembership`."""
    var out = List[String]()
    var value = dscl_value(text, "GroupMembership")
    if value:
        for word in value.value().split():
            out.append(String(word))
    return out^


struct _Candidate(Copyable, Movable):
    """A user that may be the account: its name and uid."""

    var name: String
    var uid: UInt32

    def __init__(out self, name: String, uid: UInt32):
        self.name = name.copy()
        self.uid = uid


struct MacAdmin[T: ToolRunner](AccountSource, Copyable, Movable):
    """The account of a Mac: its one local administrator, found through `dscl`."""

    var dscl: Self.T
    var deadline_secs: UInt64

    def __init__(out self, dscl: Self.T, deadline_secs: UInt64):
        """The account found through `dscl`, the runner of `/usr/bin/dscl`, each call given `deadline_secs`."""
        self.dscl = dscl.copy()
        self.deadline_secs = deadline_secs

    def _candidates(self) raises AccountError -> List[_Candidate]:
        """The users, with their uids, that may be the account: a uid of `FIRST_USER_UID` or more, a name that does not start with
        `_`, and a member of `admin`."""
        var list = String()
        var admins_text = String()
        try:
            var args: List[String] = [".", "-list", USERS, "UniqueID"]
            list = run_ok(self.dscl, "dscl list of users", DSCL, args, self.deadline_secs)
        except e:
            raise AccountError.failed(e)
        try:
            var args: List[String] = [".", "-read", "/Groups/admin", "GroupMembership"]
            admins_text = run_ok(self.dscl, "dscl read of the admin group", DSCL, args, self.deadline_secs)
        except e:
            raise AccountError.failed(e)
        var admins = group_members(admins_text)
        var out = List[_Candidate]()
        for line in lines(list):
            var words = line.split()
            if len(words) < 2:
                continue
            var name = String(words[0])
            var uid = _parse_u32(String(words[1]))
            if not uid:
                continue
            if uid.value() < FIRST_USER_UID or name.startswith("_"):
                continue
            var admin = False
            for a in admins:
                if a == name:
                    admin = True
                    break
            if admin:
                out.append(_Candidate(name, uid.value()))
        return out^

    def _account(self, name: String, uid: UInt32) raises AccountError -> Optional[Account]:
        """The account of the candidate `name`, or `None` when it is hidden."""
        var user = USERS + "/" + name
        var record = String()
        var args = List[String]()
        args.append(".")
        args.append("-read")
        args.append(user)
        args.append("NFSHomeDirectory")
        args.append("PrimaryGroupID")
        args.append("IsHidden")
        try:
            record = run_ok_named(self.dscl, "dscl read of a user record", DSCL, args, self.deadline_secs)
        except e:
            raise AccountError.failed(e)
        if is_hidden(record):
            return None
        var home = dscl_value(record, "NFSHomeDirectory")
        if home and not home.value().startswith("/"):
            home = None
        var gid = Optional[UInt32]()
        var gid_text = dscl_value(record, "PrimaryGroupID")
        if gid_text:
            gid = _parse_u32(gid_text.value())
        if home and gid:
            return Optional[Account](Account(name, uid, gid.value(), home.value()))
        raise AccountError.failed(
            "dscl did not give the home directory and the primary group of an administrator account"
        )

    def login_account(self) raises AccountError -> Account:
        var found = List[Account]()
        for candidate in self._candidates():
            var account = self._account(candidate.name, candidate.uid)
            if account:
                found.append(account.take())
        if len(found) == 0:
            raise AccountError.refused("no local administrator account: uid 501 or more, in admin, not hidden")
        if len(found) == 1:
            return found.pop(0)
        raise AccountError.refused(
            String(len(found)) + " local administrator accounts: the managed block takes exactly one"
        )
