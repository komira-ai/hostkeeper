# =============================================================================
# settings.mojo -- the settings file of `pxe` (`/etc/pxe/pxe.toml` on a host): the host's choices, in a root-owned file the
# unit names with `serve --settings` and the package names with its param `settings`. The port of
# crates/hostkeeper-pxe/src/settings.rs.
#
# The file is TOML with at most two tables and nothing else at the top level:
#
#   * `[serve]` (required): the flags of `pxe serve`, by name without the `--`, in kebab case (`mode`, `address`,
#     `token-file`, `daemon-config`, `user-id`, `reinstall`, ...). A string or an integer is the flag's value; an array of
#     strings or integers gives the flag once per element. Any other value is refused, naming the key.
#   * `[prepare]` (optional): the flags of the `prepare` step's download: `platform` (an array), `ca-bundle`, `gh`,
#     `trusted-root` and `download-timeout-secs`, written the same way.
#
# Each table becomes the arguments `--<key> <value>`, which the command's own parser reads after the arguments of the
# command line. The file holds paths only: the operator token is the file `token-file` names, never a value here. The file
# is read with `trust.read_trusted`: owned by the trusted user and not writable by group or others.
#
# Deviation from the Rust: the keys of a table come in byte order (Rust's `toml::Table` is a sorted map; komira's `toml`
# keeps the order they were written in), so `sorted` here is what the map's order is there. The Rust's error is a `String`;
# here it is a `SettingsError` whose `message` is that text.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str
from hostkeeper_steps._text import is_utf8

from hostkeeper_pxe.trust import read_trusted


struct SettingsError(Copyable, Equatable, Movable, Writable):
    """Why a file is not a settings file: the line that says why, beginning with the path for a file that was read."""

    var message: String

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct Settings(Copyable, Equatable, Movable, Writable):
    """The arguments the two tables expand to."""

    var serve: List[String]
    """The arguments of `[serve]`."""
    var prepare: List[String]
    """The arguments of `[prepare]`; none when the table is absent."""

    def __init__(out self, var serve: List[String], var prepare: List[String]):
        self.serve = serve^
        self.prepare = prepare^

    def __eq__(self, other: Self) -> Bool:
        return self.serve == other.serve and self.prepare == other.prepare

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Settings { serve: ", len(self.serve), " arguments, prepare: ", len(self.prepare), " arguments }")


def _sorted_keys(table: TomlValue) raises SettingsError -> List[String]:
    """The keys of the table `table`, in byte order. Raises, with the TOML reader's reason, when `table` is not a table."""
    var keys: List[String]
    try:
        keys = table.keys()
    except e:
        raise SettingsError("the keys of the value cannot be read: " + e.message)
    for i in range(1, len(keys)):
        var key = keys[i].copy()
        var j = i
        while j > 0 and key < keys[j - 1]:
            keys[j] = keys[j - 1].copy()
            j -= 1
        keys[j] = key^
    return keys^


def _member(table: TomlValue, key: String) -> TomlValue:
    """A copy of the member `key` of the table `table`, which has it."""
    try:
        return table.get(key).copy()
    except:
        return TomlValue(TomlKind.TABLE)


def _element(array: TomlValue, index: Int) -> TomlValue:
    """A copy of the element `index` of the array `array`, which has it."""
    try:
        return array.at(index).copy()
    except:
        return TomlValue(TomlKind.TABLE)


def _text_of(element: TomlValue) -> Optional[String]:
    """The flag value a string or an integer is, none for any other value."""
    try:
        if element.kind() == TomlKind.STRING:
            return Optional[String](element.as_string())
        if element.kind() == TomlKind.INTEGER:
            return Optional[String](String(element.as_int()))
    except:
        pass
    return None


def _expand(name: String, value: TomlValue) raises SettingsError -> List[String]:
    """The arguments of the table `value` named `name`."""
    if value.kind() != TomlKind.TABLE:
        raise SettingsError(debug_str(name) + " must be a table")
    var args = List[String]()
    var keys = _sorted_keys(value)
    for key in keys:
        var member = _member(value, key)
        var values = List[TomlValue]()
        if member.kind() == TomlKind.ARRAY:
            for i in range(len(member)):
                values.append(_element(member, i))
        else:
            values.append(member^)
        for element in values:
            var text = _text_of(element)
            if not text:
                raise SettingsError(
                    "[" + name + "] " + debug_str(key) + ": a value is a string or an integer, or an array of them"
                )
            args.append("--" + key)
            args.append(text.take())
    return args^


def parse(text: String) raises SettingsError -> Settings:
    """Expands the text of a settings file. Raises why the text is not a settings file."""
    var table: TomlValue
    try:
        table = parse_toml(text.as_bytes())
    except e:
        raise SettingsError(e.message)
    var keys = _sorted_keys(table)
    for key in keys:
        if key != "serve" and key != "prepare":
            raise SettingsError(
                "key " + debug_str(key) + " is not a table of this file: only [serve] and [prepare]"
            )
    if not table.has("serve"):
        raise SettingsError("there is no [serve] table")
    var serve = _expand("serve", _member(table, "serve"))
    var prepare = List[String]()
    if table.has("prepare"):
        prepare = _expand("prepare", _member(table, "prepare"))
    return Settings(serve^, prepare^)


def read(path: String, owner: UInt32) raises SettingsError -> Settings:
    """Reads and expands the file at `path`, which `owner` must own. Raises the line that says why, beginning with the path."""
    var bytes: List[UInt8]
    try:
        bytes = read_trusted(path, owner)
    except e:
        raise SettingsError(path + ": " + String(e))
    if not is_utf8(Span(bytes)):
        raise SettingsError(path + ": not UTF-8")
    try:
        return parse(String(unsafe_from_utf8=Span(bytes)))
    except e:
        raise SettingsError(path + ": " + e.message)
