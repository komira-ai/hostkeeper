# =============================================================================
# operator_keys.mojo -- the host's operator keys (`operator-keys-v1`): the sink of the daemon's heartbeat loop.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/operator_keys.rs. The coordinator sends the keys of the host's group whole, and this puts
# them in the managed block of the login account's `authorized_keys` (`authorized_keys`); the account is found on every set, never
# configured (`login_account`); on a Mac, Remote Login is made sure of first, and the account's right to use ssh (`mac_ssh`), for a
# set that has keys.
#
# A set (`OperatorKeys.apply`) is judged in this order, and ends one of three ways:
#
#   1. its digest must be the digest of its keys, and the keys must keep the rules of a set (`hostkeeper_wire.operator_keys`); else it
#      is refused;
#   2. the account is found: a host with no account the rule picks refuses the set, a tool or file that could not be read fails it;
#   3. the file is written, and on a Mac the two steps are made sure of: any error fails it.
#
# Done: the set is in force; the report holds its digest. Refused: what is in force stays, and the report says which set was refused
# and why, until another set is sent. Failed: the report holds no digest and says why, so the coordinator sends the set again in the
# next heartbeat. Each ending is a line of the daemon's log, none with a key or an account name. A reason of a failed set has the
# account's home written `~` and its name written `the login account` before it is clipped, logged and reported.
#
# The report holds the digest of the set in force only while the file still holds it (`authorized_keys.held`).
#
# Deviations from the Rust:
#   * The Rust sink holds its state behind a `Mutex` and takes `&self` in `apply`; here `apply` takes `mut self` and the state is
#     plain fields, so there is no lock to poison.
#   * `Box<dyn AccountSource>` and `Arc<dyn Log>` are the type parameters `A` and `L`, and the Mac's `Box<dyn Launchctl>` is
#     `T: ToolRunner`; `at_host` picks the account source with `HostAccounts[T]`, which holds either of the two sources over
#     any tool runner.
#   * `Ended` is a struct with a `kind` and `comptime` constants; the home of an account is a `String` (no lossy conversion).
#   * `clip` cuts at a UTF-8 boundary found by looking at the continuation bytes (`10xxxxxx`) of the bytes of the reason.
# =============================================================================

from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner
from hostkeeper_wire.operator_keys import check_set, digest as keys_digest

from hostkeeper_daemon_ssh.authorized_keys import Put, held as keys_held, put as put_keys
from hostkeeper_daemon_ssh.link_seam import (
    KeysRefusal,
    KeysReport,
    MAX_KEYS_REASON,
    OperatorKeysSink,
    PushedKeys,
)
from hostkeeper_daemon_ssh.login_account import Account, AccountError, AccountSource, LinuxRoot, MacAdmin
from hostkeeper_daemon_ssh.mac_ssh import MacSsh
from hostkeeper_daemon_ssh.mac_tools import STEP_DEADLINE_SECS


struct Ended(Copyable, Movable, Writable):
    """How a set did not end done."""

    comptime REFUSED = 0
    """The set is refused: sending it again cannot help."""
    comptime FAILED = 1
    """The set failed: it is sent again."""

    var kind: Int
    var reason: String

    def __init__(out self, kind: Int, reason: String):
        self.kind = kind
        self.reason = reason

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


struct _Done(Movable):
    """What a set that was put in force went to: the account and whether the file was written."""

    var account: Account
    var put: Put

    def __init__(out self, account: Account, put: Put):
        self.account = account.copy()
        self.put = put


struct HostAccounts[T: ToolRunner](AccountSource, Copyable, Movable):
    """The account source of a host: `root` of the passwd file on Linux, the one local administrator on a Mac."""

    var _linux: Optional[LinuxRoot]
    var _mac: Optional[MacAdmin[Self.T]]

    def __init__(out self, linux: Optional[LinuxRoot], mac: Optional[MacAdmin[Self.T]]):
        """The source that asks `linux` when it is there, else `mac`; with neither, every read fails."""
        self._linux = linux.copy()
        self._mac = mac.copy()

    @staticmethod
    def linux(root: LinuxRoot) -> Self:
        """The source of a Linux host."""
        return Self(Optional[LinuxRoot](root.copy()), Optional[MacAdmin[Self.T]]())

    @staticmethod
    def macos(admin: MacAdmin[Self.T]) -> Self:
        """The source of a Mac."""
        return Self(Optional[LinuxRoot](), Optional[MacAdmin[Self.T]](admin.copy()))

    def login_account(self) raises AccountError -> Account:
        if self._linux:
            return self._linux.value().login_account()
        if self._mac:
            return self._mac.value().login_account()
        raise AccountError.failed("no account source")


struct OperatorKeys[A: AccountSource, T: ToolRunner, L: Log](OperatorKeysSink, Movable):
    """The daemon's operator keys."""

    var accounts: Self.A
    """Where the login account is found."""
    var mac: Optional[MacSsh[Self.T]]
    """The Mac's steps, when the host is a Mac."""
    var log: Self.L
    """The daemon's log."""
    var held: Optional[Account]
    """The account the set in force went to."""
    var held_digest: String
    """The digest of the set in force."""
    var refused: Optional[KeysRefusal]
    """The set refused last, until another is sent."""
    var failed: String
    """Why the last set failed, empty when it did not."""

    def __init__(out self, var accounts: Self.A, var mac: Optional[MacSsh[Self.T]], var log: Self.L):
        """The sink that finds its account through `accounts`, makes sure of Remote Login and ssh access through `mac` when there is
        one (a Mac), and says what it did in `log`."""
        self.accounts = accounts^
        self.mac = mac^
        self.log = log^
        self.held = None
        self.held_digest = String()
        self.refused = None
        self.failed = String()

    def _put(self, pushed: PushedKeys) raises Ended -> _Done:
        """Puts `pushed` in force, as the module's steps say: the account it went to, and whether the file was written or held the
        block already."""
        if pushed.digest != keys_digest(pushed.keys):
            raise Ended(Ended.REFUSED, "the coordinator's digest is not the digest of its keys")
        try:
            check_set(pushed.keys)
        except error:
            raise Ended(Ended.REFUSED, String(error))
        var account: Account
        try:
            account = self.accounts.login_account()
        except error:
            if error.kind == AccountError.REFUSED:
                raise Ended(Ended.REFUSED, error.reason)
            raise Ended(Ended.FAILED, error.reason)
        var put: Put
        try:
            put = put_keys(account, pushed.keys)
        except error:
            raise Ended(Ended.FAILED, redact(String(error), account))
        if self.mac and len(pushed.keys) != 0:
            try:
                self.mac.value().ensure(account, self.log.copy())
            except error:
                raise Ended(Ended.FAILED, redact(String(error), account))
        return _Done(account, put)

    def report(self) -> KeysReport:
        """What the coordinator is told: the digest of the set in force while the file still holds it, the set refused, and why the
        last set failed."""
        var digest = String()
        if self.held:
            if keys_held(self.held.value(), self.held_digest):
                digest = self.held_digest
        return KeysReport(digest, self.refused.copy(), self.failed)

    def apply(mut self, pushed: PushedKeys):
        """Puts `pushed` in force, or refuses it, or fails it, and logs which."""
        var short = _first_chars(pushed.digest, 12)
        try:
            var done = self._put(pushed)
            var count = len(pushed.keys)
            var keys = "key" if count == 1 else "keys"
            var how = "in force" if done.put == Put.WRITTEN else "already in force"
            self.log.line(
                "operator keys "
                + short
                + ": "
                + String(count)
                + " "
                + keys
                + " "
                + how
                + " in the login account's authorized_keys"
            )
            self.held = Optional[Account](done.account.copy())
            self.held_digest = pushed.digest
            self.refused = None
            self.failed = String()
        except ended:
            var reason = clip(ended.reason)
            if ended.kind == Ended.REFUSED:
                self.log.line("error: operator keys " + short + " are refused: " + reason)
                self.refused = Optional[KeysRefusal](KeysRefusal(pushed.digest, reason))
                self.failed = String()
            else:
                self.log.line("error: operator keys " + short + " are not in force: " + reason)
                self.held = None
                self.refused = None
                self.failed = reason


def at_host[L: Log](kind: PlatformKind, var log: L) -> OperatorKeys[HostAccounts[ProcessToolRunner], ProcessToolRunner, L]:
    """The sink of a host of `kind`: on Linux, under systemd or OpenRC, `root` of the host's passwd file; on a Mac, its one local
    administrator, with the Mac's steps, over the host's programs each bounded by `STEP_DEADLINE_SECS`."""
    if kind == PlatformKind.MACOS:
        return OperatorKeys[HostAccounts[ProcessToolRunner], ProcessToolRunner, L](
            HostAccounts[ProcessToolRunner].macos(MacAdmin(ProcessToolRunner(), STEP_DEADLINE_SECS)),
            Optional[MacSsh[ProcessToolRunner]](
                MacSsh(ProcessToolRunner(), ProcessToolRunner(), ProcessToolRunner(), STEP_DEADLINE_SECS)
            ),
            log^,
        )
    return OperatorKeys[HostAccounts[ProcessToolRunner], ProcessToolRunner, L](
        HostAccounts[ProcessToolRunner].linux(LinuxRoot.host()), Optional[MacSsh[ProcessToolRunner]](), log^
    )


def home_as_tilde(reason: String, account: Account) -> String:
    """`reason` with the account's home written `~`: the reason goes to the coordinator, and a Mac's home names its account, which no
    report carries. A home of none or `/` leaves the reason as it is."""
    if account.home == "" or account.home == "/":
        return reason
    return reason.replace(account.home, "~")


def redact(reason: String, account: Account) -> String:
    """`reason` with the account's home written `~` and then its name written `the login account` (an empty name is left, which would
    match everywhere): what a failed set reports."""
    var text = home_as_tilde(reason, account)
    if account.name == "":
        return text
    return text.replace(account.name, "the login account")


def clip(reason: String) -> String:
    """`reason` cut to `MAX_KEYS_REASON` bytes at a character boundary."""
    var bytes = reason.as_bytes()
    var end = min(len(bytes), MAX_KEYS_REASON)
    while end > 0 and end < len(bytes) and (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return String(reason[byte=:end])


def _first_chars(text: String, count: Int) -> String:
    """The first `count` characters of `text` (as the Rust `chars().take(count)`)."""
    var bytes = text.as_bytes()
    var seen = 0
    var end = 0
    while end < len(bytes):
        if (Int(bytes[end]) & 0xC0) != 0x80:
            if seen == count:
                break
            seen += 1
        end += 1
    return String(text[byte=:end])
