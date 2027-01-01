# =============================================================================
# update_account.mojo -- the update account's keys and the update-account file.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/update_account.rs. Four keys beside the farm values name the update account and the
# administrator that gives it its Secure Token: `update_account_name`, `update_account_password`, `admin_name` and `admin_password`. They are
# given all four or none (`account_keys`). A source with none makes no file; a source with some is refused, naming the first one missing in
# that order. Each is a string: a name is ASCII letters, digits, `_`, `.` and `-`, and does not start with `-` (the rule of the daemon's
# reader); a password is not empty and holds no line break; the two names differ.
#
# With the keys the bootstrap writes `UPDATE_ACCOUNT_FILE` (root's, mode 0600) before `installer` runs, whose text is
# `UpdateAccountKeys.file_text`: `name=<name>\npassword=<password>\n`. The administrator's password is not written: the daemon reads the
# two `admin_` keys from the same settings source when it makes the account.
#
# Nothing prints a password: `Password` writes `Password(withheld)`, and no error holds a value of these keys, only its name.
#
# Deviations from the Rust: `account_keys` reads the four keys from the settings' parsed table where the Rust takes the four values, and its
# refusals are a `KeyError` that `settings` turns into a `SettingsError` with the path, where the Rust names the path itself (a cycle of
# modules that Mojo does not have).
# =============================================================================

from toml import TomlKind, TomlValue

from hostkeeper_bootstrap._readers import member, text_of

comptime UPDATE_ACCOUNT_FILE = "/Library/Application Support/hostkeeper/update-account"
"""Where a Mac keeps its update account: the path the daemon reads."""
comptime MAX_FILE_BYTES: Int = 4096
"""The largest update-account file the daemon reads."""


def key_names() -> List[String]:
    """The four keys, in the order a missing one is named."""
    var out = List[String]()
    out.append("update_account_name")
    out.append("update_account_password")
    out.append("admin_name")
    out.append("admin_password")
    return out^


struct Password(Copyable, Equatable, Movable, Writable):
    """A password of the settings. It writes none of its text."""

    var _text: String

    def __init__(out self, text: String):
        self._text = text.copy()

    def expose(self) -> String:
        """The password's text, for the one place it goes."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Password(withheld)")


struct Account(Copyable, Equatable, Movable, Writable):
    """An account's name and password."""

    var name: String
    var password: Password

    def __init__(out self, name: String, var password: Password):
        self.name = name.copy()
        self.password = password^

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.password == other.password

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write('Account { name: "', self.name, '", password: ', self.password, " }")


struct UpdateAccountKeys(Copyable, Equatable, Movable, Writable):
    """The update account and the administrator that makes it."""

    var account: Account
    """The update account, whose name and password the update-account file holds."""
    var admin: Account
    """The administrator made at Setup Assistant; its password is not written by the bootstrap."""

    def __init__(out self, var account: Account, var admin: Account):
        self.account = account^
        self.admin = admin^

    def file_text(self) -> String:
        """The text of the update-account file: the account's name line and its password line."""
        return "name=" + self.account.name + "\npassword=" + self.account.password.expose() + "\n"

    def __eq__(self, other: Self) -> Bool:
        return self.account == other.account and self.admin == other.admin

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("UpdateAccountKeys { account: ", self.account, ", admin: ", self.admin, " }")


struct KeyError(Copyable, Movable, Writable):
    """Why the four keys are refused: one is missing (`INCOMPLETE`), or one breaks its rule (`INVALID`)."""

    comptime INCOMPLETE: Int = 0
    comptime INVALID: Int = 1
    var kind: Int
    var key: String
    """The key, by its name: never a value."""
    var why: String

    def __init__(out self, kind: Int, key: String, why: String):
        self.kind = kind
        self.key = key.copy()
        self.why = why.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, " ", self.why)


def _is_name(name: String) -> Bool:
    """Whether `name` is an account name the daemon's reader takes."""
    var bytes = name.as_bytes()
    if len(bytes) == 0 or bytes[0] == UInt8(ord("-")):
        return False
    for b in bytes:
        var letter = (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        if not (letter or digit or b == UInt8(ord("_")) or b == UInt8(ord(".")) or b == UInt8(ord("-"))):
            return False
    return True


def _fault(key: String, text: String) -> Optional[String]:
    """Why `text`, the value of `key`, breaks its rule; nothing when it keeps it."""
    if key.endswith("_name"):
        if not _is_name(text):
            return Optional[String](
                "is not an account name: ASCII letters, digits, `_`, `.` and `-`, not starting with `-`"
            )
        return Optional[String]()
    if text.byte_length() == 0:
        return Optional[String]("is empty")
    for b in text.as_bytes():
        if b == UInt8(ord("\n")):
            return Optional[String]("holds a line break, which a password line cannot hold")
    return Optional[String]()


def account_keys(document: TomlValue) raises KeyError -> Optional[UpdateAccountKeys]:
    """The four keys of the settings `document`: nothing when none of them is there."""
    var names = key_names()
    var values = List[Optional[TomlValue]]()
    var any = False
    for name in names:
        var found = member(document, name)
        if found:
            any = True
        values.append(found^)
    if not any:
        return Optional[UpdateAccountKeys]()
    var texts = List[String]()
    for i in range(4):
        if not values[i]:
            raise KeyError(KeyError.INCOMPLETE, names[i], String())
        var text = text_of(values[i].value())
        if not text:
            raise KeyError(KeyError.INVALID, names[i], "is not a string")
        var why = _fault(names[i], text.value())
        if why:
            raise KeyError(KeyError.INVALID, names[i], why.value())
        texts.append(text.value().copy())
    if texts[2] == texts[0]:
        raise KeyError(
            KeyError.INVALID,
            "admin_name",
            "is the update account's own name: the account is given its Secure Token by another administrator",
        )
    var keys = UpdateAccountKeys(Account(texts[0], Password(texts[1])), Account(texts[2], Password(texts[3])))
    if keys.file_text().byte_length() > MAX_FILE_BYTES:
        raise KeyError(
            KeyError.INVALID,
            "update_account_password",
            "makes, with the name, an update-account file larger than 4096 bytes",
        )
    return Optional[UpdateAccountKeys](keys^)
