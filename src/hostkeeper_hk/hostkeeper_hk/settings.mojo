# =============================================================================
# settings.mojo -- the settings file `$HOME/.hostkeeper/hk.toml` and
# `hk settings init`.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/settings.rs, but `fill_mac` (the `--mac`
# of the Xcode verbs, which this `hk` does not have). The file gives the
# default of the global flags `--endpoint`, `--ca-file` and `--token-file`, as
# the keys `endpoint`, `ca_file` and `token_file`, all strings. `fill` is what
# a gateway call runs before it checks them: a flag given on the command line
# wins, and a flag neither gives stays missing.
#
#   * The file is read only when a flag a verb needs is missing, so a command
#     line that gives all of them never fails because of the file.
#   * `token_file` is a default only when no other credential is given.
#   * `~/.hostkeeper` and the file must be the user's own, not links, and not
#     writable by group or others (`home`).
#   * A key of another name is ignored with `hk: <path>: unknown key <name>
#     ignored` on stderr; a known key that is not a string is a usage error.
#     The key `xcode_mac` is known, and read as a string, and used by no verb
#     of this `hk`.
#
# `hk settings init` writes the file: mode 0600, and never over a file that is
# there, after one `Xcode.List` call with the three values that is answered.
# =============================================================================

from libc.path_calls import lstat
from toml import TomlKind, TomlValue, parse_toml, write_toml

from hostkeeper_hk.args import Given, Globals
from hostkeeper_hk.call import exchange, is_endpoint
from hostkeeper_hk.help_text import SETTINGS_HELP
from hostkeeper_hk.home import Home, os_error
from hostkeeper_hk.text import flag_of, starts_with
from hostkeeper_hk.world import PROGRAM, Stop, World


comptime LIST_PATH = "/hostkeeper.operator.v1.Xcode/List"
"""The path of the method `hk settings init` calls to show that the values
work."""


struct _Settings(Copyable, Movable):
    """What the file gives."""

    var endpoint: Optional[String]
    var ca_file: Optional[String]
    var token_file: Optional[String]

    def __init__(out self):
        self.endpoint = None
        self.ca_file = None
        self.token_file = None


def _load(w: World) raises Stop -> Optional[_Settings]:
    """The settings file of the user, `None` when there is none (no home, no
    `~/.hostkeeper`, no file). Unknown keys are said on stderr."""
    var home = Home.of(w)
    if not home:
        return None
    var path = home.value().settings()
    if not home.value().exists() or not home.value().check_file(path):
        return None
    var bytes: List[UInt8]
    try:
        with open(path, "r") as f:
            bytes = f.read_bytes()
    except e:
        raise Stop.usage("cannot read " + path + ": " + os_error(String(e)))
    var text: String
    try:
        text = String(from_utf8=Span(bytes))
    except:
        raise Stop.usage(path + " is not text")
    var table: TomlValue
    var keys: List[String]
    try:
        table = parse_toml(text.as_bytes())
        keys = table.keys()
    except e:
        raise Stop.usage(path + ": " + e.message)
    # The Rust table is a sorted map: its keys come in byte order.
    sort(keys)
    var settings = _Settings()
    for key in keys:
        if (
            key != "endpoint"
            and key != "ca_file"
            and key != "token_file"
            and key != "xcode_mac"
        ):
            w.err(String(PROGRAM) + ": " + path + ": unknown key " + key + " ignored\n")
            continue
        var value = Optional[String](None)
        try:
            ref found = table.get(key)
            if found.kind() == TomlKind.STRING:
                value = found.as_string()
        except:
            pass
        if not value:
            raise Stop.usage(path + ": " + key + " must be a string")
        if key == "endpoint":
            settings.endpoint = value^
        elif key == "ca_file":
            settings.ca_file = value^
        elif key == "token_file":
            settings.token_file = value^
    return settings^


def fill(w: World, mut globals: Globals) raises Stop:
    """Gives each of `--endpoint`, `--ca-file` and `--token-file` that
    `globals` lack the value the settings file has for it, when it has
    one."""
    var token_default = (
        not globals.token_file and not globals.token_stdin and not globals.audience
    )
    if globals.endpoint and globals.ca_file and not token_default:
        return
    var file = _load(w)
    if not file:
        return
    if not globals.endpoint:
        globals.endpoint = file.value().endpoint
    if not globals.ca_file:
        globals.ca_file = file.value().ca_file
    if token_default:
        globals.token_file = file.value().token_file


def settings(w: World, var globals: Globals, args: List[String]) raises Stop:
    """`hk settings`: `args` are the words after `settings`, among which the
    global flags are taken; `globals` are those given before it."""
    var words = List[String]()
    var at = 0
    while at < len(args):
        var arg = args[at]
        if arg == "--help" or arg == "-h":
            w.out(String(SETTINGS_HELP) + "\n")
            return
        var took = globals.take(args, at)
        if took > 0:
            at += took
            continue
        if starts_with(arg, "-"):
            raise Stop.usage(String(PROGRAM) + " settings has no flag " + flag_of(arg))
        words.append(arg)
        at += 1
    if len(words) == 0:
        w.err(String(SETTINGS_HELP) + "\n")
        raise Stop.exit(2)
    if len(words) == 1 and words[0] == "init":
        _init(w, globals)
        return
    raise Stop.usage(
        "settings takes the one word init; '"
        + String(PROGRAM)
        + " settings --help' says what it does"
    )


def _text(value: String, flag: String) raises Stop -> String:
    """The text of a flag's value, or the usage error that it is not
    text."""
    try:
        return String(from_utf8=value.as_bytes())
    except:
        raise Stop.usage(flag + " is kept in the settings file as text")


def _absolute(value: String, flag: String) raises Stop -> String:
    """A path that is kept in the file is absolute, so that it means the same
    from any directory."""
    if not starts_with(value, "/"):
        raise Stop.usage(
            flag + " is kept in the settings file, so it takes an absolute path"
        )
    return _text(value, flag)


def _init(w: World, globals: Globals) raises Stop:
    """`hk settings init`: the file for the three global flags, after one
    call that uses them."""
    var name = String(PROGRAM)
    if globals.token_stdin or globals.audience or globals.response_file:
        raise Stop.usage(
            name
            + " settings init takes --token-file only: --token-stdin, "
            "--github-oidc-audience and --response-file are not for it"
        )
    if not (globals.endpoint and globals.ca_file and globals.token_file):
        raise Stop.usage(
            name + " settings init needs --endpoint, --ca-file and --token-file"
        )
    var endpoint = globals.endpoint.value()
    if not is_endpoint(endpoint):
        raise Stop.usage("--endpoint takes https://<host>[:<port>]")
    var found = -1
    for i in range(len(w.table)):
        if w.table[i].path == LIST_PATH:
            found = i
            break
    if found < 0:
        raise Stop.fail(
            "this " + name + " has no Xcode.List method to try the settings with"
        )
    # The usage errors of the values come first, outside the `try` that
    # turns the TOML writer's errors into failures.
    var endpoint_text = _text(endpoint, "--endpoint")
    var ca_file = _absolute(globals.ca_file.value(), "--ca-file")
    var token_file = _absolute(globals.token_file.value(), "--token-file")
    var values = TomlValue(TomlKind.TABLE)
    var text: String
    try:
        values.set("endpoint", TomlValue(string=endpoint_text))
        values.set("ca_file", TomlValue(string=ca_file))
        values.set("token_file", TomlValue(string=token_file))
        text = write_toml(values)
    except e:
        raise Stop.fail(String(e))
    var home = Home.of(w)
    if not home:
        raise Stop.fail(
            name + " settings init keeps its file under $HOME, which is not set"
        )
    var path = home.value().settings()
    _ = home.value().ensure()
    var exists = False
    try:
        exists = Bool(lstat(path))
    except:
        pass
    if exists:
        raise Stop.usage(path + " exists; settings init does not replace it")
    ref command = w.table[found]
    var given = Given(command.fields)
    try:
        _ = exchange(w, globals, command, given, None)
    except stop:
        if stop.kind == Stop.USAGE:
            raise Stop.usage(stop.message + "; " + path + " was not written")
        if stop.kind == Stop.FAIL:
            raise Stop.fail(stop.message + "; " + path + " was not written")
        w.err(name + ": " + path + " was not written\n")
        raise stop^
    home.value().create_file(path, text.as_bytes())
    w.out("wrote " + path + "; the coordinator answered Xcode.List\n")
