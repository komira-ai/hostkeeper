# =============================================================================
# plist.mojo -- the plists of the daemon's job, of a step's job and of a service's job.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/plist.rs. Each writer builds the property list's keys in order and has komira's
# `plist.write_plist_xml` render it: the launchd layout (the header, one tab for each level, text escaped as `&amp; &lt; &gt;
# &quot; &apos;`, `<true/>` and `<false/>`, a line feed after each line), byte for byte the goldens of
# crates/hostkeeper-launchd/tests/golden.
#
# - the daemon's job (`daemon_plist`): `Label`, `ProgramArguments` (the program, `daemon`), `RunAtLoad` true, `KeepAlive` true and the
#   two output paths;
# - a step's job (`step_plist`): `Label`, `ProgramArguments`, `RunAtLoad` true, `AbandonProcessGroup` false and the two output paths,
#   with no `KeepAlive`;
# - a service's job (`service_plist`): `Label`, `ProgramArguments`, `RunAtLoad` false, a `KeepAlive` of `PathState` with the watched
#   path true, and the two output paths.
#
# A text with a control character (Unicode category Cc) is refused, the whole text named, before anything is written: a plist has
# no way to carry one.
#
# Deviations from the Rust: the paths are `String`s (a Mojo string is always UTF-8), so the refusal of text that is not UTF-8 is not
# ported; the rendering is komira's, which refuses the same characters (U+0000 to U+001F, U+007F to U+009F).
# =============================================================================

from plist import PlistKind, PlistValue, write_plist_xml

from hostkeeper_config.debug_text import debug_str
from hostkeeper_launchd.label import Label

comptime DAEMON_STATE_DIR = "/var/lib/updater/state"
"""The daemon's state directory, which the pkg's payload names."""
comptime INSTALLED_BINARY = "/usr/local/bin/hostkeeper"
"""The binary the pkg installs, and the program of the daemon's job."""
comptime DAEMON_LOG_DIR = "/var/log/hostkeeper"
"""Where the daemon job's output goes."""


struct PlistError(Copyable, Equatable, Movable, Writable):
    """Why a plist could not be written."""

    var value: String
    """The text that holds a control character."""

    def __init__(out self, value: String):
        self.value = value.copy()

    @staticmethod
    def control_character(value: String) -> Self:
        return Self(value)

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("plist text ", debug_str(self.value), " holds a control character")


struct DaemonJob(Copyable, Movable):
    """The daemon's job."""

    var label: Label
    var program: String
    var stdout: String
    var stderr: String

    def __init__(out self, label: Label, program: String, stdout: String, stderr: String):
        self.label = label.copy()
        self.program = program.copy()
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()

    @staticmethod
    def standard() -> Self:
        """The job the pkg installs: the installed binary, logging under `DAEMON_LOG_DIR`."""
        return Self(
            Label.daemon(),
            INSTALLED_BINARY,
            String(DAEMON_LOG_DIR) + "/daemon.out.log",
            String(DAEMON_LOG_DIR) + "/daemon.err.log",
        )


struct StepJob(Copyable, Movable):
    """The job a step of a hook runs in."""

    var label: Label
    var program: String
    var args: List[String]
    var stdout: String
    var stderr: String

    def __init__(out self, var label: Label, program: String, var args: List[String], stdout: String, stderr: String):
        self.label = label^
        self.program = program.copy()
        self.args = args^
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()


struct ServiceJob(Copyable, Movable):
    """The job of a service of a package, kept alive while a path exists."""

    var label: Label
    var program: String
    var args: List[String]
    var run_while: String
    var stdout: String
    var stderr: String

    def __init__(
        out self,
        var label: Label,
        program: String,
        var args: List[String],
        run_while: String,
        stdout: String,
        stderr: String,
    ):
        self.label = label^
        self.program = program.copy()
        self.args = args^
        self.run_while = run_while.copy()
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()


def _is_control(cp: Int) -> Bool:
    return cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)


def _text(value: String) raises PlistError -> PlistValue:
    """`value` as a plist string, refused when it holds a control character."""
    for c in value.codepoints():
        if _is_control(Int(c.to_u32())):
            raise PlistError(value)
    return PlistValue(string=value)


def _push(mut array: PlistValue, var value: PlistValue) raises PlistError:
    try:
        array.append(value^)
    except e:
        raise PlistError(String(e))


def _strings(items: List[String]) raises PlistError -> PlistValue:
    var array = PlistValue(PlistKind.ARRAY)
    for item in items:
        var text = _text(item)
        _push(array, text^)
    return array^


def _insert(mut dict: PlistValue, key: String, var value: PlistValue) raises PlistError:
    """`key` is `value` in `dict`; a key is text too."""
    for c in key.codepoints():
        if _is_control(Int(c.to_u32())):
            raise PlistError(key)
    try:
        dict.insert(key.copy(), value^)
    except e:
        raise PlistError(String(e))


def _render(dict: PlistValue) raises PlistError -> String:
    try:
        return write_plist_xml(dict)
    except e:
        # Every text was checked on its way in: komira refuses what this module has not seen.
        raise PlistError(String(e))


def _arguments(program: String, args: List[String]) raises PlistError -> PlistValue:
    var all = List[String]()
    all.append(program.copy())
    for arg in args:
        all.append(arg.copy())
    return _strings(all)


def daemon_plist(job: DaemonJob) raises PlistError -> String:
    """The plist of the daemon's job: runs `<program> daemon` at load and keeps it alive."""
    var dict = PlistValue(PlistKind.DICTIONARY)
    _insert(dict, "Label", _text(job.label.as_str()))
    var args = List[String]()
    args.append("daemon")
    _insert(dict, "ProgramArguments", _arguments(job.program, args))
    _insert(dict, "RunAtLoad", PlistValue(boolean=True))
    _insert(dict, "KeepAlive", PlistValue(boolean=True))
    _insert(dict, "StandardOutPath", _text(job.stdout))
    _insert(dict, "StandardErrorPath", _text(job.stderr))
    return _render(dict)


def step_plist(job: StepJob) raises PlistError -> String:
    """The plist of a step's job: runs at load, abandons no process group and has no `KeepAlive`."""
    var dict = PlistValue(PlistKind.DICTIONARY)
    _insert(dict, "Label", _text(job.label.as_str()))
    _insert(dict, "ProgramArguments", _arguments(job.program, job.args))
    _insert(dict, "RunAtLoad", PlistValue(boolean=True))
    _insert(dict, "AbandonProcessGroup", PlistValue(boolean=False))
    _insert(dict, "StandardOutPath", _text(job.stdout))
    _insert(dict, "StandardErrorPath", _text(job.stderr))
    return _render(dict)


def service_plist(job: ServiceJob) raises PlistError -> String:
    """The plist of a service's job: not run at load, kept alive only while `run_while` exists."""
    var dict = PlistValue(PlistKind.DICTIONARY)
    _insert(dict, "Label", _text(job.label.as_str()))
    _insert(dict, "ProgramArguments", _arguments(job.program, job.args))
    _insert(dict, "RunAtLoad", PlistValue(boolean=False))
    var watched = PlistValue(PlistKind.DICTIONARY)
    _insert(watched, job.run_while, PlistValue(boolean=True))
    var path_state = PlistValue(PlistKind.DICTIONARY)
    _insert(path_state, "PathState", watched^)
    _insert(dict, "KeepAlive", path_state^)
    _insert(dict, "StandardOutPath", _text(job.stdout))
    _insert(dict, "StandardErrorPath", _text(job.stderr))
    return _render(dict)
