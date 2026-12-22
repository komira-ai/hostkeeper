# =============================================================================
# hello/settings.mojo -- what the hook needs from the params file.
# =============================================================================
#
# Port of examples/hello/src/hook/settings.rs. The daemon writes the params
# file with the contract's writer (`hostkeeper_hook.Params.to_toml`): the keys
# of the manifest's `[params]` table and the reserved `updater.*` keys, quoted.
# It is read with komira's `toml`; a key that is missing or of the wrong kind
# is a failure of class `environment` naming it, and a key the hook does not
# know is ignored.
# =============================================================================

from hostkeeper_hook import TARGET_VERSION_KEY
from toml import TomlKind, TomlValue, parse_toml

from hello.failure import Failure


@fieldwise_init
struct Units(Equatable, ImplicitlyCopyable):
    """How the slots are run."""

    var _value: Int

    comptime SYSTEMD = Units(0)
    """`hello@<slot>.service`, run with `systemctl`."""
    comptime LAUNCHD = Units(1)
    """The job `hello.<slot>`, run with `launchctl`."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


struct Settings(Copyable, Movable):
    """The params the hook reads."""

    var units: Units
    var port: Int
    """The port the serving slot listens on."""
    var record_dir: String
    """The hook's record directory."""
    var target_version: Optional[String]
    """The version being installed; only `verify` needs it."""

    def __init__(
        out self,
        units: Units,
        port: Int,
        var record_dir: String,
        var target_version: Optional[String],
    ):
        self.units = units
        self.port = port
        self.record_dir = record_dir^
        self.target_version = target_version^


def _quote(key: String) -> String:
    return String('"') + key + '"'


def missing(key: String) -> Failure:
    """The failure of a key the params file does not have."""
    return Failure.environment("params key " + _quote(key) + " is missing")


def bad(key: String, rule: String) -> Failure:
    """The failure of a key whose value breaks `rule`."""
    return Failure.environment("params key " + _quote(key) + " " + rule)


def _text(table: TomlValue, key: String) raises Failure -> String:
    if not table.has(key):
        raise missing(key)
    try:
        return table.get(key).as_string()
    except:
        raise bad(key, "must be text")


def read_settings(text: String, file: String) raises Failure -> Settings:
    """The settings in the text of the params file `file`."""
    var table: TomlValue
    try:
        table = parse_toml(text.as_bytes())
    except e:
        raise Failure.environment(
            "the params file " + file + " is malformed: " + String(e)
        )
    var word = _text(table, "units")
    var units: Units
    if word == "systemd":
        units = Units.SYSTEMD
    elif word == "launchd":
        units = Units.LAUNCHD
    else:
        raise bad("units", 'must be "systemd" or "launchd"')
    if not table.has("port"):
        raise missing("port")
    var port = 0
    try:
        ref value = table.get("port")
        if value.kind() == TomlKind.INTEGER:
            var n = value.as_int()
            if n >= 1 and n <= 65535:
                port = Int(n)
    except:
        pass
    if port == 0:
        raise bad("port", "must be an integer from 1 to 65535")
    var record_dir = _text(table, "record_dir")
    if not record_dir.startswith("/"):
        raise bad("record_dir", "must be an absolute path")
    var target: Optional[String] = None
    if table.has(String(TARGET_VERSION_KEY)):
        target = Optional[String](_text(table, String(TARGET_VERSION_KEY)))
    return Settings(units, port, record_dir^, target^)
