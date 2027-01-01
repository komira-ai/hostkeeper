# =============================================================================
# macos_filevault.mojo -- FileVault in the `macos` kind's apply: whether the Mac can be restarted after its install, and the restart.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos/filevault.rs (docs/design/maintenance-updates.md, section 5.5,
# "FileVault"). With FileVault on, a restart stops at the pre-boot login unless it is an authenticated restart, so on such a Mac the
# update is installed without `--restart` and the Mac is then restarted by `fdesetup authrestart -inputplist`, the update account's
# name and password in a property list on that program's standard input.
#
# Readiness (`restart_of`), which the `cutover` checks before it lists or keeps anything, in order, each look's exit 0 alone accepted:
#
# 1. `fdesetup status`. Off: the install restarts the Mac itself (`Restart.BY_INSTALL`), and nothing below is asked. Being turned on
#    or off, or in no state it names: `filevault_not_ready`.
# 2. On: `fdesetup supportsauthrestart` must say `true`, else `filevault_not_ready`.
# 3. `fdesetup list` must hold a line `<name>,<uuid>` whose name is the update account's, exactly, else `filevault_not_ready`: only a
#    FileVault user can authorise the restart.
# 4. The account's password must go in a property list as it is: UTF-8, with no control character but a tab and neither U+FFFE nor
#    U+FFFF (XML would refuse one, or read a carriage return as a line feed), else `filevault_not_ready`. Then
#    `Restart.AUTHENTICATED`.
#
# The property list (`RestartPlist`) is Apple's XML layout, one tab per level, a dictionary of `Username` and `Password`, the name
# and the password escaped (`&`, `<`, `>`, `"`, `'`). Its text form prints none of it; it goes to one place, the standard input of
# `authrestart`, whose arguments are `authrestart -inputplist` alone. A run that does not start, is killed at `AUTHRESTART_DEADLINE_SECS`
# or exits non-zero fails `filevault_authrestart_failed`, whose detail, like the one log line of the call, names the step and the exit
# code alone.
#
# Also here, for the apply that shares them: `failed`, `look_failed` and the reason `macos_look_failed`.
#
# Deviations from the Rust:
#   * the looks run through the package's `ToolRunner`, the installs through `Installers` (see `macos_installers`);
#   * `Restart` is an `Int` (`BY_INSTALL`, `AUTHENTICATED`); `RestartPlist` holds bytes and writes `RestartPlist(withheld)`;
#   * the update account's name is escaped as the password is, an unescapable one becoming empty, as the Rust's `unwrap_or_default`;
#   * the log is the package-neutral `Say` of `hostkeeper_daemon_mac`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_daemon_mac.say import Say
from hostkeeper_daemon_mac.update_account import UpdateAccount
from hostkeeper_launchd.stdin_process import run_ok
from hostkeeper_proto.agent_maintenance import FileVaultState
from hostkeeper_install._text import lines, trim
from hostkeeper_steps._text import is_utf8

from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_mac import parse_fdesetup_status, parse_supportsauthrestart
from hostkeeper_daemon_maintenance.mac_tools import FDESETUP, LOOK_DEADLINE_SECS
from hostkeeper_daemon_maintenance.macos_installers import BoundInstaller, Installers
from hostkeeper_daemon_maintenance.tool_runner import ToolRunner
from hostkeeper_daemon_maintenance.words import words

comptime REASON_FILEVAULT_NOT_READY = "filevault_not_ready"
"""The reason of a Mac whose FileVault does not let the update be installed and restarted."""
comptime REASON_AUTHRESTART_FAILED = "filevault_authrestart_failed"
"""The reason of an authenticated restart that did not run or did not succeed."""
comptime REASON_LOOK_FAILED = "macos_look_failed"
"""The reason of a look (`fdesetup status`, `sw_vers`, a listing) that failed."""
comptime STEP_AUTHRESTART = "fdesetup authrestart"
"""The step of the authenticated restart, as its error and log line name it."""
comptime AUTHRESTART_DEADLINE_SECS: UInt64 = 10 * 60
"""How long `fdesetup authrestart` may run before the Mac restarts."""


struct Restart:
    """How the Mac restarts after its install."""

    comptime BY_INSTALL: Int = 0
    """The install program restarts it (`--restart`, `startosinstall`): FileVault is off."""
    comptime AUTHENTICATED: Int = 1
    """`fdesetup authrestart`, after an install without `--restart`: FileVault is on."""


def failed(reason: String, detail: String) -> KindError:
    """The failure of `reason` with `detail`."""
    return KindError.failed(reason, detail)


def look_failed(detail: String) -> KindError:
    """The failure of a look."""
    return failed(String(REASON_LOOK_FAILED), detail)


def _not_ready(why: String) -> KindError:
    return failed(String(REASON_FILEVAULT_NOT_READY), why + ", so the update is not installed")


def _fdesetup[T: ToolRunner](tool: T, what: String, args: List[String]) raises KindError -> String:
    try:
        return listing(tool, what, FDESETUP, args, [0], LOOK_DEADLINE_SECS)[1]
    except why:
        raise look_failed(why)


def _listed(text: String, name: String) -> Bool:
    """Whether `fdesetup list` wrote a line `<name>,<uuid>` of the account `name`."""
    var rows = lines(text)
    for i in range(len(rows)):
        var row = trim(rows[i])
        var at = row.find(",").or_else(-1)
        if at >= 0 and String(row[byte=:at]) == name:
            return True
    return False


def restart_of[T: ToolRunner](tool: T, account: UpdateAccount) raises KindError -> Int:
    """How the Mac restarts after an install authorised by `account`, or why FileVault does not let it, as the module says:
    `filevault_not_ready` naming what is not ready, or `macos_look_failed` for a look that failed."""
    var status = _fdesetup(tool, "fdesetup status", words("status"))
    var state = parse_fdesetup_status(status)[0]
    if state == FileVaultState.FILE_VAULT_STATE_OFF:
        return Restart.BY_INSTALL
    var named = String()
    if state == FileVaultState.FILE_VAULT_STATE_ENCRYPTING:
        named = "encrypting"
    elif state == FileVaultState.FILE_VAULT_STATE_DECRYPTING:
        named = "decrypting"
    elif state != FileVaultState.FILE_VAULT_STATE_ON:
        named = "in no state fdesetup names"
    if named.byte_length() > 0:
        raise _not_ready("FileVault is " + named + " (fdesetup status), neither on nor off")
    var answer = _fdesetup(tool, "fdesetup supportsauthrestart", words("supportsauthrestart"))
    if not parse_supportsauthrestart(answer)[0]:
        raise _not_ready("FileVault is on and fdesetup supportsauthrestart does not say true")
    var users = _fdesetup(tool, "fdesetup list", words("list"))
    if not _listed(users, account.name()):
        raise _not_ready(
            "FileVault is on and the update account " + account.name() + " is not a FileVault user (fdesetup list)"
        )
    _ = RestartPlist.of(account)
    return Restart.AUTHENTICATED


struct RestartPlist(Copyable, Movable, Writable):
    """The property list of an authenticated restart. Its text form prints none of it."""

    var _bytes: List[UInt8]

    def __init__(out self, var bytes: List[UInt8]):
        self._bytes = bytes^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("RestartPlist(withheld)")

    def bytes(self) -> List[UInt8]:
        """The property list's bytes, for the standard input of `fdesetup authrestart` and no other use."""
        return self._bytes.copy()

    @staticmethod
    def of(account: UpdateAccount) raises KindError -> RestartPlist:
        """The property list of `account`, as the module says; `filevault_not_ready` when the password cannot go in it (the
        error holds none of it)."""
        var secret = account.password()
        var password = Optional[String]()
        if is_utf8(Span(secret)):
            password = _escaped(String(unsafe_from_utf8=Span(secret)))
        if not password:
            raise _not_ready(
                "FileVault is on and the update account's password is not UTF-8 or holds a control character, which the"
                " property list of fdesetup authrestart cannot carry"
            )
        var name = String()
        var escaped_name = _escaped(account.name())
        if escaped_name:
            name = escaped_name.value()
        var text = String(
            '<?xml version="1.0" encoding="UTF-8"?>\n',
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n',
            '<plist version="1.0">\n',
            "<dict>\n",
            "\t<key>Username</key>\n",
            "\t<string>",
            name,
            "</string>\n",
            "\t<key>Password</key>\n",
            "\t<string>",
            password.value(),
            "</string>\n",
            "</dict>\n",
            "</plist>\n",
        )
        return RestartPlist(List[UInt8](text.as_bytes()))


def _escaped(text: String) -> Optional[String]:
    """`text` escaped for an XML string, or none when it holds a control character but a tab, or U+FFFE or U+FFFF, which XML 1.0
    refuses too."""
    var out = String()
    for c in text.codepoints():
        var value = Int(c.to_u32())
        if value == 38:
            out += "&amp;"
        elif value == 60:
            out += "&lt;"
        elif value == 62:
            out += "&gt;"
        elif value == 34:
            out += "&quot;"
        elif value == 39:
            out += "&apos;"
        elif value == 9:
            out += "\t"
        elif value == 0xFFFE or value == 0xFFFF or value < 32 or (value >= 127 and value < 160):
            return None
        else:
            out += String(c)
    return Optional[String](out^)


def authrestart[I: Installers, S: Say](installers: I, plist: RestartPlist, say: S) raises KindError:
    """The authenticated restart: `fdesetup authrestart -inputplist` through `installers`, `plist` on its standard input, and one
    line said, which names the step and the exit code alone; `filevault_authrestart_failed`, naming the step and the exit code
    alone."""
    var runner = BoundInstaller[I](installers.copy(), FDESETUP, AUTHRESTART_DEADLINE_SECS)
    var args = words("authrestart", "-inputplist")
    try:
        _ = run_ok(runner, String(STEP_AUTHRESTART), args, plist.bytes())
    except error:
        var detail = String(error)
        say.say(detail)
        raise failed(String(REASON_AUTHRESTART_FAILED), detail)
    say.say(String(STEP_AUTHRESTART) + ": exited with code 0")
