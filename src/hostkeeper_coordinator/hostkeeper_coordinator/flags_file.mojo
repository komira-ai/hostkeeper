# =============================================================================
# flags_file.mojo -- `serve --config <file>`: the flags of `serve` read from a TOML file.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/config_file.rs, as the packaged unit starts the coordinator
# (packaging/coordinator/hostkeeper-coordinator.service). The file is the flags themselves, not a second schema: each key is the
# long name of a flag of `serve` without its `--`, and its value says what follows the flag. A string or an integer is the flag's
# value (`heartbeat-listen = "192.0.2.10:8443"`, `live-rollouts = 2`); `true` is a flag that takes no value (`ca-init = true`), and
# `false` leaves it out; an array of strings or integers gives the flag once per element, in order. Any other value (a float, a
# date, a table, an empty array, an array holding another kind) is refused, naming the key, and so is a key that is not a flag's
# name or that is `config`.
#
# Before the arguments are parsed, `--config <file>` (or `--config=<file>`) after `serve` is replaced, where it stands, by the flags
# the file holds (`expand`), and the arguments are then parsed once, by the same parser as any command line: an unknown key is an
# unknown flag, a value is checked as the flag's own, and a flag the file gives and the command line gives again is refused as a
# flag given twice. The program still reads no environment variable: the file is named by a flag, and what it holds are flags.
#
# Differences from the Rust, stated:
# - `expand` takes the arguments without the program's name, so `serve` is `args[0]`.
# - The file is read through a `ReadFlagsFile` (the Rust passes a closure); `RealFlagsFile` opens it. Its words for a file that is
#   not there are Rust's (`No such file or directory (os error 2)`); any other operating-system error is Mojo's.
# - The keys of the table are taken in byte order, as the Rust's `toml::Table` (a sorted map) iterates them, not in the file's
#   order, which is what komira's `toml` keeps.
# - `not TOML: <message>` carries komira toml's message, with its line and column; tests hold it by its prefix.
# =============================================================================

from std.os import stat
from std.os.path import exists, isfile
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str

comptime FLAG = "--config"
"""The flag that names the file."""

comptime MAX_BYTES: Int = 64 * 1024
"""The largest file read, in bytes: a file of flags is a few hundred bytes."""


struct FlagsFileError(Copyable, Equatable, Movable, Writable):
    """Why `--config` could not be expanded. `text` is the Rust's `Display`: `--config is given twice: the flags of serve come from
    one file`, or `--config <path>: <why>` for a file that could not be read (`UNREADABLE`) and for one that holds no flags
    (`INVALID`)."""

    comptime TWICE: Int = 0
    comptime UNREADABLE: Int = 1
    comptime INVALID: Int = 2

    var kind: Int
    var path: String
    """The file as `--config` named it (empty for `TWICE`)."""
    var why: String
    """What reading the file said, or the first key or line that is wrong (empty for `TWICE`)."""
    var text: String

    def __init__(out self, kind: Int, var path: String, var why: String):
        self.kind = kind
        if kind == Self.TWICE:
            self.text = String("--config is given twice: the flags of serve come from one file")
        else:
            self.text = String(FLAG, " ", path, ": ", why)
        self.path = path^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.path == other.path and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct FlagsWhy(Copyable, Equatable, Movable, Writable):
    """Why a TOML text holds no flags: the first key or line that is wrong, and why."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


trait ReadFlagsFile(Movable):
    """What reads the file `--config` names: the text of the file at `path`, or an error whose text says why not."""

    def read(self, path: String) raises -> String:
        ...


struct RealFlagsFile(ReadFlagsFile, Movable):
    """Reads the file from the disk: a regular file of at most `MAX_BYTES`."""

    def __init__(out self):
        pass

    def read(self, path: String) raises -> String:
        """The text of the file at `path`. Raises `No such file or directory (os error 2)` for one that is not there, `not a regular
        file` for a directory or the like, and `<n> bytes, more than the 65536 a file of flags may hold` for one that is too large."""
        if not exists(path):
            raise Error("No such file or directory (os error 2)")
        var meta = stat(path)
        if not isfile(path):
            raise Error("not a regular file")
        var size = Int(meta.st_size)
        if size > MAX_BYTES:
            raise Error(String(size, " bytes, more than the ", MAX_BYTES, " a file of flags may hold"))
        with open(path, "r") as file:
            return file.read()


def _named(arg: String, next: Optional[String]) -> Optional[String]:
    """The file `arg` names when it is `--config=<file>`, or `--config` followed by `next`; none for any other argument, and for
    `--config` last."""
    if arg == FLAG:
        return next.copy()
    if arg.startswith("--config="):
        return Optional[String](String(arg[byte=9:]))
    return None


def expand[R: ReadFlagsFile](args: List[String], reader: R) raises FlagsFileError -> List[String]:
    """`args` (the arguments after the program's name) with `--config <file>` after `serve` replaced by the flags of the file, which
    `reader` gives the text of. Arguments that are not `serve`'s, and a `--config` with no value after it (which the parser then
    refuses), are given back unchanged. Raises `FlagsFileError` for a second `--config`, a file that cannot be read and a file
    that holds no flags."""
    if len(args) == 0 or args[0] != "serve":
        return args.copy()
    var at = -1
    var width = 0
    var path = String()
    for i in range(1, len(args)):
        var next = Optional[String]()
        if i + 1 < len(args):
            next = Optional[String](args[i + 1].copy())
        var named = _named(args[i], next)
        if named:
            if at >= 0:
                raise FlagsFileError(FlagsFileError.TWICE, String(), String())
            at = i
            width = 2 if args[i] == FLAG else 1
            path = named.value()
    if at < 0:
        return args.copy()
    var text = String()
    var unreadable = Optional[String]()
    try:
        text = reader.read(path)
    except e:
        unreadable = Optional[String](String(e))
    if unreadable:
        raise FlagsFileError(FlagsFileError.UNREADABLE, path.copy(), unreadable.take())
    var flags = List[String]()
    var invalid = Optional[String]()
    try:
        flags = flags_from_toml(text)
    except why:
        invalid = Optional[String](String(why))
    if invalid:
        raise FlagsFileError(FlagsFileError.INVALID, path.copy(), invalid.take())
    var out = List[String]()
    for i in range(at):
        out.append(args[i].copy())
    out.extend(flags^)
    for i in range(at + width, len(args)):
        out.append(args[i].copy())
    return out^


# -----------------------------------------------------------------------------
# The file's text.
# -----------------------------------------------------------------------------


def is_flag_name(key: String) -> Bool:
    """Whether `key` is a long flag's name without its `--`: a lower-case letter, then lower-case letters, digits and `-`."""
    var bytes = key.as_bytes()
    if len(bytes) == 0 or bytes[0] < 97 or bytes[0] > 122:
        return False
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if not ((b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 45):
            return False
    return True


def _sorted(var keys: List[String]) -> List[String]:
    """`keys` in byte order, as a sorted map iterates them."""
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var held = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = held^
            j -= 1
    return keys^


def _keys_of(table: TomlValue) -> List[String]:
    var keys = List[String]()
    try:
        keys = table.keys()
    except:
        pass
    return keys^


def _value_of(table: TomlValue, key: String) -> TomlValue:
    var found = TomlValue(TomlKind.TABLE)
    try:
        found = table.get(key).copy()
    except:
        pass
    return found^


def _item_of(array: TomlValue, index: Int) -> TomlValue:
    var found = TomlValue(TomlKind.TABLE)
    try:
        found = array.at(index).copy()
    except:
        pass
    return found^


def _scalar(value: TomlValue) -> Optional[String]:
    """The value of a string or an integer, as the argument after its flag."""
    var text = Optional[String]()
    try:
        if value.kind() == TomlKind.STRING:
            text = Optional[String](value.as_string())
        elif value.kind() == TomlKind.INTEGER:
            text = Optional[String](String(value.as_int()))
    except:
        pass
    return text^


def _is_true(value: TomlValue) -> Bool:
    var result = False
    try:
        result = value.as_bool()
    except:
        pass
    return result


def _type_str(kind: TomlKind) -> String:
    """How the `toml` crate names a kind of value."""
    if kind == TomlKind.STRING:
        return String("string")
    if kind == TomlKind.INTEGER:
        return String("integer")
    if kind == TomlKind.FLOAT:
        return String("float")
    if kind == TomlKind.BOOLEAN:
        return String("boolean")
    if kind.is_datetime():
        return String("datetime")
    if kind == TomlKind.ARRAY:
        return String("array")
    return String("table")


def flags_from_toml(text: String) raises FlagsWhy -> List[String]:
    """The arguments the TOML `text` stands for, as the module says, keys in the order of their names; or why it does not hold
    flags."""
    var doc = TomlValue(TomlKind.TABLE)
    var not_toml = Optional[String]()
    try:
        doc = parse_toml(text.as_bytes())
    except e:
        not_toml = Optional[String](String(e))
    if not_toml:
        raise FlagsWhy(String("not TOML: ", not_toml.take()))
    var out = List[String]()
    var keys = _sorted(_keys_of(doc))
    for k in range(len(keys)):
        var key = keys[k].copy()
        if not is_flag_name(key):
            raise FlagsWhy(
                String(
                    debug_str(key),
                    " is not the name of a flag: lower-case letters, digits and '-', starting with a letter",
                )
            )
        if key == "config":
            raise FlagsWhy(String("config: the file cannot name another file of flags"))
        var flag = String("--", key)
        var value = _value_of(doc, key)
        var kind = value.kind()
        if kind == TomlKind.BOOLEAN:
            if _is_true(value):
                out.append(flag^)
        elif kind == TomlKind.ARRAY:
            if len(value) == 0:
                raise FlagsWhy(String(key, ": an empty array gives no flag; leave the key out"))
            for i in range(len(value)):
                var one = _scalar(_item_of(value, i))
                if not one:
                    raise FlagsWhy(String(key, ": each element must be a string or an integer"))
                out.append(flag.copy())
                out.append(one.take())
        else:
            var one = _scalar(value)
            if not one:
                raise FlagsWhy(
                    String(
                        key,
                        ": a ",
                        _type_str(kind),
                        ", not a string, an integer, a boolean or an array of strings or integers",
                    )
                )
            out.append(flag^)
            out.append(one.take())
    return out^
