# =============================================================================
# settings.mojo -- the bootstrap's settings: the farm's two values and every tunable, each a key with a default.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/settings.rs (docs/design/mac-bootstrap.md, section 4).
#
# The values come from one of two places, the first that is there:
#
# 1. The managed preferences of the domain `dev.hostkeeper.config` (`MANAGED_PREFERENCES`), a property list that a Blueprint's configuration
#    writes, whose top-level dictionary holds the keys below.
# 2. The file `FALLBACK_FILE`, TOML with the same keys, for a manual install.
#
# Either is read as a file root owns that only its owner can write (komira's `libc.trusted_open`), so a file another account could change is
# never a source of the trust root. A source that is there and is refused is an error, never a reason to try the next one: a managed file that
# is refused must not be hidden by a fallback.
#
#     coordinator       = "https://coordinator.example"   # required
#     ca_sha256         = "<64 hex digits>"               # required
#     release_channel   = "https://packages.komira.ai"
#     team_id           = "U7RTX4XD3X"
#     macos_pkg_signers = []          # leaf SHA-256s; empty: the leaf of the pkg that was checked
#
#     [trusted_signers]
#     organisation  = "komira-ai"
#     workflow      = ".github/workflows/release.yml"
#     refs          = ["refs/tags/*"]
#     hosted_runner = true
#
#     # The update account (update_account.mojo): all four or none.
#     update_account_name     = "hkupdate"
#     update_account_password = "<its password>"
#     admin_name              = "<the administrator made at Setup Assistant>"
#     admin_password          = "<that administrator's password>"
#
#     [bounds]
#     fetch_timeout_secs     = 1800
#     connect_timeout_secs   = 30
#     max_package_bytes      = 536870912
#     tool_timeout_secs      = 60
#     installer_timeout_secs = 600
#     wait_secs              = 900
#     retry_secs             = 30
#
# Every key but the first two has the default shown, but the four keys of the update account, which have none and are given together or not at
# all. The text a source holds is also made into the daemon's config (`Settings.daemon_config`) and parsed by the daemon's own loader, so a
# value the daemon would refuse stops the bootstrap before anything is downloaded.
#
# Deviations from the Rust: a property list is turned into TOML text (every key quoted, a dictionary an inline table) and read by the same
# parser as the fallback file, where the Rust turns it into a `toml::Table`; the text of a refusal of the TOML parser, of the property list
# reader and of a refused file is komira's; the daemon's config is written by komira's `write_toml`; a source that is not UTF-8 is the one
# `SYNTAX` refusal it is in the Rust; `SettingsError` is one struct with a `kind` where the Rust has ten variants.
#
# Not ported: nothing.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.sys_error import Errno
from libc.trusted_open import TrustError, TrustRefusal, TrustRule, open_trusted
from plist import PlistKind, PlistValue, read_plist
from toml import TomlKind, TomlValue, parse_toml, write_toml

from hostkeeper_bootstrap._readers import (
    bool_of,
    element,
    int_of,
    key_list,
    member,
    plist_child,
    plist_flag,
    plist_int,
    plist_item,
    plist_keys,
    plist_text,
    text_of,
)
from hostkeeper_bootstrap.update_account import KeyError, UpdateAccountKeys, account_keys
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_install._sys import read_up_to
from hostkeeper_install.macos_signers import MAX_SIGNERS, Fingerprint
from hostkeeper_steps._text import is_utf8

comptime MANAGED_PREFERENCES = "/Library/Managed Preferences/dev.hostkeeper.config.plist"
"""Where macOS writes the managed preferences of the domain `dev.hostkeeper.config`."""
comptime FALLBACK_FILE = "/Library/Application Support/hostkeeper/bootstrap.toml"
"""The file of a manual install."""
comptime DEFAULT_RELEASE_CHANNEL = "https://packages.komira.ai"
"""The repository the bootstrap fetches hostkeeper's pkg from."""
comptime DEFAULT_TEAM_ID = "U7RTX4XD3X"
"""The Team ID of the Developer ID Installer identity that signs hostkeeper's pkgs. A default, overridable with the key `team_id`."""
comptime HEADER = "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\n"
"""The comment the written config starts with."""
comptime MAX_SOURCE_BYTES: Int = 64 * 1024
"""The most bytes of a settings source."""


struct Bounds(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The bounds of the bootstrap, in seconds and bytes."""

    var fetch_timeout_secs: UInt64
    """The longest one download may take, its body included."""
    var connect_timeout_secs: UInt64
    """The longest a connection is waited for."""
    var max_package_bytes: UInt64
    """The largest pkg, and so the most bytes written for one."""
    var tool_timeout_secs: UInt64
    """The longest `pkgutil` is waited for."""
    var installer_timeout_secs: UInt64
    """The longest `installer` is waited for."""
    var wait_secs: UInt64
    """How long the bootstrap keeps retrying a failed attempt before it exits and lets launchd start it again: the sum of its pauses."""
    var retry_secs: UInt64
    """The pause between two attempts."""

    def __init__(out self):
        self.fetch_timeout_secs = 1800
        self.connect_timeout_secs = 30
        self.max_package_bytes = 536_870_912
        self.tool_timeout_secs = 60
        self.installer_timeout_secs = 600
        self.wait_secs = 900
        self.retry_secs = 30

    def __eq__(self, other: Self) -> Bool:
        return (
            self.fetch_timeout_secs == other.fetch_timeout_secs
            and self.connect_timeout_secs == other.connect_timeout_secs
            and self.max_package_bytes == other.max_package_bytes
            and self.tool_timeout_secs == other.tool_timeout_secs
            and self.installer_timeout_secs == other.installer_timeout_secs
            and self.wait_secs == other.wait_secs
            and self.retry_secs == other.retry_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Signers(Copyable, Equatable, Movable):
    """Whose attestation the daemon's config names; the daemon reads it no more, but its loader requires it."""

    var organisation: String
    var workflow: String
    var refs: List[String]
    var hosted_runner: Bool

    def __init__(out self):
        self.organisation = "komira-ai"
        self.workflow = ".github/workflows/release.yml"
        self.refs = List[String]()
        self.refs.append("refs/tags/*")
        self.hosted_runner = True

    def __eq__(self, other: Self) -> Bool:
        return (
            self.organisation == other.organisation
            and self.workflow == other.workflow
            and self.refs == other.refs
            and self.hosted_runner == other.hosted_runner
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Settings(Copyable, Movable):
    """The settings of one run."""

    var coordinator: String
    """The coordinator's heartbeat listener, an `https://` URL."""
    var ca_sha256: String
    """The SHA-256 of the farm CA, 64 lower-case hex digits."""
    var release_channel: String
    """The repository's base URL, without a trailing `/`."""
    var team_id: String
    """The Team ID the pkg's signer must have."""
    var macos_pkg_signers: List[String]
    """The leaf fingerprints written to the signers file; empty means the checked pkg's leaf."""
    var trusted_signers: Signers
    var bounds: Bounds
    var update_account: Optional[UpdateAccountKeys]
    """The update account and its administrator; nothing when the source names neither."""

    def __init__(out self, coordinator: String, ca_sha256: String):
        self.coordinator = coordinator.copy()
        self.ca_sha256 = ca_sha256.copy()
        self.release_channel = DEFAULT_RELEASE_CHANNEL
        self.team_id = DEFAULT_TEAM_ID
        self.macos_pkg_signers = List[String]()
        self.trusted_signers = Signers()
        self.bounds = Bounds()
        self.update_account = Optional[UpdateAccountKeys]()

    @staticmethod
    def parse(path: String, text: String) raises SettingsError -> Settings:
        """The settings of `text`, read from `path` (which names it in an error)."""
        return _parse(path, text)

    def daemon_config(self) -> String:
        """The text of `/etc/hostkeeper/hostkeeper.toml` these settings make: the farm's two values, the release channel and the signers;
        every bound is the daemon's own default."""
        try:
            var top = TomlValue(TomlKind.TABLE)
            top.set("coordinator", TomlValue(string=self.coordinator))
            top.set("ca_sha256", TomlValue(string=self.ca_sha256))
            top.set("release_channel", TomlValue(string=self.release_channel))
            var trusted = TomlValue(TomlKind.TABLE)
            trusted.set("organisation", TomlValue(string=self.trusted_signers.organisation))
            trusted.set("workflow", TomlValue(string=self.trusted_signers.workflow))
            trusted.set("refs", TomlValue(strings=self.trusted_signers.refs))
            trusted.set("hosted_runner", TomlValue(boolean=self.trusted_signers.hosted_runner))
            top.set("trusted_signers", trusted^)
            return HEADER + write_toml(top)
        except:
            # Every value is a string, a boolean or a list of strings, which the writer writes.
            return String()


struct SettingsError(Copyable, Movable, Writable):
    """Why no settings could be made."""

    comptime NO_SOURCE: Int = 0
    """Neither source is there."""
    comptime REFUSED: Int = 1
    """A source is there and is not one root trusts, or cannot be read."""
    comptime TOO_LARGE: Int = 2
    """A source is larger than the bound."""
    comptime NOT_PLIST: Int = 3
    """The managed preferences are not a property list with a dictionary at its top."""
    comptime UNSUPPORTED: Int = 4
    """A value of the property list has no form in the settings."""
    comptime SYNTAX: Int = 5
    """The text is not the settings' TOML, or holds a key they do not know."""
    comptime MISSING: Int = 6
    """A required key is missing."""
    comptime INCOMPLETE: Int = 7
    """Some of the update account's four keys are given, and `key` is not."""
    comptime INVALID: Int = 8
    """A value breaks its rule."""
    comptime DAEMON_CONFIG: Int = 9
    """The daemon's loader refuses the config the settings make."""
    var kind: Int
    var path: String
    """The source; for `NO_SOURCE`, the managed preferences."""
    var other: String
    """For `NO_SOURCE`, the fallback file; else what the refusal says: the trust error, the key's kind, the reason."""
    var key: String

    def __init__(out self, kind: Int, path: String = String(), other: String = String(), key: String = String()):
        self.kind = kind
        self.path = path.copy()
        self.other = other.copy()
        self.key = key.copy()

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_SOURCE:
            writer.write("no farm values: neither ", self.path, " nor ", self.other, " is there")
        elif self.kind == Self.REFUSED:
            writer.write(self.path, " is refused: ", self.other)
        elif self.kind == Self.TOO_LARGE:
            writer.write(self.path, " is larger than ", MAX_SOURCE_BYTES, " bytes")
        elif self.kind == Self.NOT_PLIST:
            writer.write(self.path, " is not a property list of one dictionary: ", self.other)
        elif self.kind == Self.UNSUPPORTED:
            writer.write(
                self.path,
                " holds ",
                self.key,
                ", which is ",
                self.other,
                ": the settings take strings, numbers, booleans, lists and dictionaries",
            )
        elif self.kind == Self.SYNTAX:
            writer.write(self.path, " is not settings: ", self.other)
        elif self.kind == Self.MISSING:
            writer.write(self.path, " has no ", self.key)
        elif self.kind == Self.INCOMPLETE:
            writer.write(
                self.path,
                " has no ",
                self.key,
                ": the update account's four keys are given together or not at all",
            )
        elif self.kind == Self.INVALID:
            writer.write(self.path, " ", self.key, " ", self.other)
        else:
            writer.write(self.path, " makes a daemon config the daemon would refuse: ", self.other)


struct Sources(Copyable, Equatable, Movable):
    """The two sources and the account that must own them."""

    var managed: String
    var fallback: String
    var trusted_uid: UInt32
    """The owner both files must have: root, 0, on a Mac."""

    def __init__(out self, managed: String, fallback: String, trusted_uid: UInt32):
        self.managed = managed.copy()
        self.fallback = fallback.copy()
        self.trusted_uid = trusted_uid

    @staticmethod
    def host() -> Sources:
        """The Mac's own sources, owned by root."""
        return Sources(MANAGED_PREFERENCES, FALLBACK_FILE, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.managed == other.managed
            and self.fallback == other.fallback
            and self.trusted_uid == other.trusted_uid
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def load(self) raises SettingsError -> Settings:
        """The settings of the first source that is there."""
        var managed = _read_source(self.managed, self.trusted_uid)
        if managed:
            return _parse(self.managed, _plist_as_toml(self.managed, managed.value()))
        var fallback = _read_source(self.fallback, self.trusted_uid)
        if fallback:
            var bytes = fallback.value().copy()
            if not is_utf8(bytes):
                raise SettingsError(SettingsError.SYNTAX, self.fallback, "not UTF-8 text")
            return _parse(self.fallback, String(unsafe_from_utf8=Span(bytes)))
        raise SettingsError(SettingsError.NO_SOURCE, self.managed, self.fallback)


def _read_source(path: String, owner: UInt32) raises SettingsError -> Optional[List[UInt8]]:
    """The bytes of the source at `path`, read as a file `owner` owns that only it can write; nothing when it is not there."""
    var fd: OwnedFd
    try:
        fd = open_trusted(path, TrustRule(owner=owner, forbidden=0o022))
    except e:
        if e.refusal == TrustRefusal.SYSTEM and e.system and e.system.value().errno == Errno.ENOENT:
            return Optional[List[UInt8]]()
        raise SettingsError(SettingsError.REFUSED, path, String(e))
    var bytes: List[UInt8]
    try:
        bytes = read_up_to(fd, UInt64(MAX_SOURCE_BYTES) + 1)
    except e:
        raise SettingsError(SettingsError.REFUSED, path, String(e))
    if len(bytes) > MAX_SOURCE_BYTES:
        raise SettingsError(SettingsError.TOO_LARGE, path)
    return Optional[List[UInt8]](bytes^)


# ----------------------------------------------------------------------------------------------------------------------
# A property list as TOML text.
# ----------------------------------------------------------------------------------------------------------------------


def _hex4(n: Int) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for shift in range(3, -1, -1):
        out += String(digits[byte = (n >> (4 * shift)) & 15])
    return out^


def _quoted(text: String) -> String:
    """`text` as a TOML basic string."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    for b in text.as_bytes():
        if b == UInt8(ord('"')) or b == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(b)
        elif b == UInt8(ord("\n")):
            out.extend("\\n".as_bytes())
        elif b == UInt8(ord("\t")):
            out.extend("\\t".as_bytes())
        elif b < 0x20 or b == 0x7F:
            out.extend(("\\u" + _hex4(Int(b))).as_bytes())
        else:
            out.append(b)
    out.append(UInt8(ord('"')))
    return String(unsafe_from_utf8=Span(out))


def _unsupported(path: String, key: String, kind: String) -> SettingsError:
    return SettingsError(SettingsError.UNSUPPORTED, path, kind, key)


def _convert(path: String, value: PlistValue, key: String) raises SettingsError -> String:
    """`value`, the value of `key`, as TOML text."""
    var kind = value.kind()
    if kind == PlistKind.DICTIONARY:
        return _table(path, value, key, True)
    if kind == PlistKind.ARRAY:
        var out = String("[")
        for i in range(len(value)):
            if i > 0:
                out += ", "
            out += _convert(path, plist_item(value, i).value(), key)
        return out + "]"
    if kind == PlistKind.STRING:
        return _quoted(plist_text(value).value())
    if kind == PlistKind.BOOLEAN:
        if plist_flag(value).value():
            return "true"
        return "false"
    if kind == PlistKind.INTEGER:
        var number = plist_int(value)
        if not number:
            raise _unsupported(path, key, "an integer that does not fit 64 bits")
        return String(number.value())
    if kind == PlistKind.REAL:
        raise _unsupported(path, key, "a real")
    if kind == PlistKind.DATE:
        raise _unsupported(path, key, "a date")
    if kind == PlistKind.DATA:
        raise _unsupported(path, key, "data")
    raise _unsupported(path, key, "a uid")


def _table(path: String, dict: PlistValue, at: String, inline: Bool) raises SettingsError -> String:
    """The dictionary `dict` as TOML: an inline table, or the lines of the document's top level."""
    var out = String()
    var first = True
    for name in plist_keys(dict):
        var key = name.copy()
        if at.byte_length() > 0:
            key = at + "." + name
        var text = _convert(path, plist_child(dict, name).value(), key)
        if inline:
            if not first:
                out += ", "
            out += _quoted(name) + " = " + text
        else:
            out += _quoted(name) + " = " + text + "\n"
        first = False
    if inline:
        return "{ " + out + " }" if not first else String("{}")
    return out^


def _plist_as_toml(path: String, bytes: List[UInt8]) raises SettingsError -> String:
    """A property list's top-level dictionary as TOML text."""
    var value: PlistValue
    try:
        value = read_plist(Span(bytes))
    except e:
        raise SettingsError(SettingsError.NOT_PLIST, path, String(e))
    if value.kind() != PlistKind.DICTIONARY:
        raise SettingsError(SettingsError.NOT_PLIST, path, "the top level is not a dictionary")
    return _table(path, value, String(), False)


# ----------------------------------------------------------------------------------------------------------------------
# The settings of a text.
# ----------------------------------------------------------------------------------------------------------------------


def _syntax(path: String, why: String) -> SettingsError:
    return SettingsError(SettingsError.SYNTAX, path, why)


def _names(allowed: List[String]) -> String:
    var out = String()
    for i in range(len(allowed)):
        if i > 0:
            out += ", "
        out += "`" + allowed[i] + "`"
    return out^


def _known(path: String, table: TomlValue, allowed: List[String]) raises SettingsError:
    """Refuses a key of `table` that is not one of `allowed`."""
    for name in key_list(table):
        var found = False
        for one in allowed:
            if one == name:
                found = True
        if not found:
            raise _syntax(path, "unknown field `" + name + "`, expected one of " + _names(allowed))


def _wrong_type(path: String, key: String, kind: TomlKind, expected: String) -> SettingsError:
    return _syntax(path, "invalid type: " + String(kind) + " for `" + key + "`, expected " + expected)


def _string(path: String, table: TomlValue, key: String) raises SettingsError -> Optional[String]:
    var found = member(table, key)
    if not found:
        return Optional[String]()
    var text = text_of(found.value())
    if not text:
        raise _wrong_type(path, key, found.value().kind(), "a string")
    return text^


def _flag(path: String, table: TomlValue, key: String) raises SettingsError -> Optional[Bool]:
    var found = member(table, key)
    if not found:
        return Optional[Bool]()
    var flag = bool_of(found.value())
    if not flag:
        raise _wrong_type(path, key, found.value().kind(), "a boolean")
    return flag^


def _number(path: String, table: TomlValue, key: String) raises SettingsError -> Optional[UInt64]:
    var found = member(table, key)
    if not found:
        return Optional[UInt64]()
    var number = int_of(found.value())
    if not number:
        raise _wrong_type(path, key, found.value().kind(), "u64")
    if number.value() < 0:
        raise _syntax(path, "invalid value: integer `" + String(number.value()) + "` for `" + key + "`, expected u64")
    return Optional[UInt64](UInt64(number.value()))


def _strings(path: String, table: TomlValue, key: String) raises SettingsError -> Optional[List[String]]:
    var found = member(table, key)
    if not found:
        return Optional[List[String]]()
    if found.value().kind() != TomlKind.ARRAY:
        raise _wrong_type(path, key, found.value().kind(), "a sequence")
    var out = List[String]()
    for i in range(len(found.value())):
        var item = element(found.value(), i).value().copy()
        var text = text_of(item)
        if not text:
            raise _wrong_type(path, key, item.kind(), "a string")
        out.append(text.value().copy())
    return Optional[List[String]](out^)


def _sub_table(path: String, table: TomlValue, key: String, allowed: List[String]) raises SettingsError -> Optional[TomlValue]:
    var found = member(table, key)
    if not found:
        return Optional[TomlValue]()
    if found.value().kind() != TomlKind.TABLE:
        raise _wrong_type(path, key, found.value().kind(), "a table")
    _known(path, found.value(), allowed)
    return found^


def _list(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _is_team_id(text: String) -> Bool:
    var bytes = text.as_bytes()
    if len(bytes) != 10:
        return False
    for b in bytes:
        if not ((b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))):
            return False
    return True


def _invalid(path: String, key: String, why: String) -> SettingsError:
    return SettingsError(SettingsError.INVALID, path, why, key)


def _trim_slashes(text: String) -> String:
    var end = text.byte_length()
    var bytes = text.as_bytes()
    while end > 0 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    return String(text[byte=:end])


def _parse(path: String, text: String) raises SettingsError -> Settings:
    var document: TomlValue
    try:
        document = parse_toml(text.as_bytes())
    except e:
        raise _syntax(path, String(e))
    _known(
        path,
        document,
        _list(
            "coordinator",
            "ca_sha256",
            "release_channel",
            "team_id",
            "macos_pkg_signers",
            "trusted_signers",
            "bounds",
            "update_account_name",
            "update_account_password",
            "admin_name",
            "admin_password",
        ),
    )
    var coordinator = _string(path, document, "coordinator")
    var ca_sha256 = _string(path, document, "ca_sha256")
    var release_channel = _string(path, document, "release_channel")
    var team_id = _string(path, document, "team_id")
    var signers_given = _strings(path, document, "macos_pkg_signers")
    var signers_table = _sub_table(
        path, document, "trusted_signers", _list("organisation", "workflow", "refs", "hosted_runner")
    )
    var bounds_table = _sub_table(
        path,
        document,
        "bounds",
        _list(
            "fetch_timeout_secs",
            "connect_timeout_secs",
            "max_package_bytes",
            "tool_timeout_secs",
            "installer_timeout_secs",
            "wait_secs",
            "retry_secs",
        ),
    )
    var organisation = Optional[String]()
    var workflow = Optional[String]()
    var refs = Optional[List[String]]()
    var hosted_runner = Optional[Bool]()
    if signers_table:
        organisation = _string(path, signers_table.value(), "organisation")
        workflow = _string(path, signers_table.value(), "workflow")
        refs = _strings(path, signers_table.value(), "refs")
        hosted_runner = _flag(path, signers_table.value(), "hosted_runner")
    var bounds = Bounds()
    if bounds_table:
        var given = bounds_table.value().copy()
        var fetch = _number(path, given, "fetch_timeout_secs")
        var connect = _number(path, given, "connect_timeout_secs")
        var largest = _number(path, given, "max_package_bytes")
        var tool = _number(path, given, "tool_timeout_secs")
        var installer = _number(path, given, "installer_timeout_secs")
        var wait = _number(path, given, "wait_secs")
        var retry = _number(path, given, "retry_secs")
        if fetch:
            bounds.fetch_timeout_secs = fetch.value()
        if connect:
            bounds.connect_timeout_secs = connect.value()
        if largest:
            bounds.max_package_bytes = largest.value()
        if tool:
            bounds.tool_timeout_secs = tool.value()
        if installer:
            bounds.installer_timeout_secs = installer.value()
        if wait:
            bounds.wait_secs = wait.value()
        if retry:
            bounds.retry_secs = retry.value()
    if not coordinator:
        raise SettingsError(SettingsError.MISSING, path, String(), "coordinator")
    if not ca_sha256:
        raise SettingsError(SettingsError.MISSING, path, String(), "ca_sha256")
    var account: Optional[UpdateAccountKeys]
    try:
        account = account_keys(document)
    except e:
        if e.kind == KeyError.INCOMPLETE:
            raise SettingsError(SettingsError.INCOMPLETE, path, String(), e.key)
        raise _invalid(path, e.key, e.why)
    var settings = Settings(coordinator.value(), ca_sha256.value())
    settings.update_account = account^
    if team_id:
        settings.team_id = team_id.value().copy()
    if not _is_team_id(settings.team_id):
        raise _invalid(path, "team_id", "is not 10 upper-case letters and digits")
    if signers_given:
        settings.macos_pkg_signers = signers_given.value().copy()
    if len(settings.macos_pkg_signers) > MAX_SIGNERS:
        raise _invalid(path, "macos_pkg_signers", "names more than 4 signers")
    if organisation:
        settings.trusted_signers.organisation = organisation.value().copy()
    if workflow:
        settings.trusted_signers.workflow = workflow.value().copy()
    if refs:
        settings.trusted_signers.refs = refs.value().copy()
    if hosted_runner:
        settings.trusted_signers.hosted_runner = hosted_runner.value()
    settings.bounds = bounds
    if settings.bounds.retry_secs == 0:
        raise _invalid(path, "bounds.retry_secs", "is 0; it is at least 1 second")
    if release_channel:
        settings.release_channel = release_channel.value().copy()
    settings.release_channel = _trim_slashes(settings.release_channel)
    try:
        _ = DaemonConfig.parse(settings.daemon_config())
    except e:
        raise SettingsError(SettingsError.DAEMON_CONFIG, path, String(e))
    for signer in settings.macos_pkg_signers:
        if not Fingerprint.parse(signer):
            raise _invalid(path, "macos_pkg_signers", "names a value that is not 64 hex digits")
    return settings^
