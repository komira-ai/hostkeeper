# =============================================================================
# run.mojo -- what the bootstrap does on each start.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/run.rs (docs/design/mac-bootstrap.md, sections 3, 6 and 9): install hostkeeper first and let its
# daemon enroll. The bootstrap does no enrollment and carries no certificate.
#
# 1. A Mac that has hostkeeper (the binary its pkg installs) or a host certificate (`Paths.pki_current`) is not installed again, but launchd
#    is asked whether the daemon's job is loaded (`launchctl print system/dev.hostkeeper.hostkeeper`). A loaded job is done:
#    `Outcome.ALREADY_SET_UP`, nothing touched. A job that is not loaded (launchd does not load a job marked disabled in its override
#    database, so a Mac whose job was left disabled has none running after a restart) is enabled (`launchctl enable`) and loaded
#    (`launchctl bootstrap system` of `Paths.daemon_plist`): `Outcome.LOADED`. A bootstrap that fails is followed by one more `print`: a job
#    loaded by then (launchd loads the jobs of a booting Mac while this one starts) is success, and one still not loaded is an error of the
#    attempt. No other tool runs, and no file is written. Settings are not needed for this step; their tool timeout is used when they can be
#    read, else the default.
# 2. The settings are read (`settings`), the repository's descriptor and pointer name the pkg (`package.locate`), and the pkg is downloaded
#    to a root-only staging file, held to the pointer's size and SHA-256.
# 3. `pkgutil --check-signature` must show a Developer ID Installer identity of the pinned Team ID that Apple issued (`signer`). A pkg that
#    fails any check is deleted and nothing else is written or run.
# 4. `hostkeeper.toml` and `macos-pkg.toml` are written when absent (`files`), and so is the update-account file when the settings name the
#    update account (`update_account`, root's, mode 0600; one that is there must be root's with mode 0600 and is kept). Then
#    `installer -pkg <file> -target /` runs, whose postinstall loads the daemon's job; the daemon finds its config and enrolls through the
#    normal approval flow. When a write or `installer` fails, the files this attempt made are removed.
#
# A failed attempt, whether it checked the job or installed, is retried after a pause until the sum of the pauses reaches `wait_secs`; then
# `run` gives up with the last error, the program exits non-zero and launchd starts it again. A step changes nothing it has not finished, so
# each attempt is safe to repeat.
#
# Deviations from the Rust: the ports are traits (`Pause`, `Log`, komira-style handles) in a `Ports` struct of four type parameters, where the
# Rust holds `&dyn` references and a closure; `Error` is `RunError` (`Error` is a name of Mojo's own) and one struct with a `kind`; the
# `NotUtf8` error of a path is not ported (a path is a `String`, always UTF-8); the signers file text is checked by
# `hostkeeper_install.macos_signers.parse`, which the Rust reads from `hostkeeper_install::macos_pkg::signers`.
#
# Not ported: nothing.
# =============================================================================

from std.io.file_descriptor import FileDescriptor

from libc.at_calls import OpenFlags
from libc.path_calls import FileStat
from toml import TomlKind, TomlValue, write_toml

from hostkeeper_bootstrap.files import FileError, Written, write_if_absent, write_private
from hostkeeper_bootstrap.package import Located, PackageError, download, locate
from hostkeeper_bootstrap.settings import HEADER, Bounds, Settings, SettingsError, Sources
from hostkeeper_bootstrap.signer import SignerError, check
from hostkeeper_bootstrap.update_account import UPDATE_ACCOUNT_FILE
from hostkeeper_install._sys import lstat, mkdir_p, open_path, unlink
from hostkeeper_install.macos_signers import Fingerprint, SignersError, parse
from hostkeeper_install.tools import Tool, ToolError, ToolOutput, Tools, last_line
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import EXIT_NOT_LOADED, NOT_LOADED_TEXT, bootstrap_args, enable_args, print_args
from hostkeeper_launchd.plist import INSTALLED_BINARY
from hostkeeper_launchd.postinstall import Postinstall
from hostkeeper_package.net import Transport
from hostkeeper_steps._sys import IoError, join, sleep_secs
from hostkeeper_steps._text import utf8_lossy

comptime PKI_CURRENT = "/etc/updater/pki/current"
"""The current generation of the host certificate the daemon keeps: its presence means the Mac enrolled before."""
comptime CONFIG_DIR = "/etc/hostkeeper"
"""The directory of the daemon's config files."""
comptime STAGING_DIR = "/var/lib/hostkeeper-bootstrap"
"""The root-only directory the pkg is staged in."""
comptime STAGED = "hostkeeper.pkg"
"""The staged pkg's name, ending in `.pkg`, which `installer` requires."""
comptime MARKER = "installed"
"""The marker's name."""
comptime DAEMON_CONFIG = "hostkeeper.toml"
"""The daemon config's file name."""
comptime SIGNERS_FILE = "macos-pkg.toml"
"""The signers file's name."""


struct Paths(Copyable, Equatable, Movable):
    """Where the bootstrap reads and writes."""

    var sources: Sources
    var binary: String
    """The binary the hostkeeper pkg installs."""
    var pki_current: String
    """The host certificate's `current`."""
    var config_dir: String
    """The directory of `hostkeeper.toml` and `macos-pkg.toml`."""
    var staging_dir: String
    """The staging directory, made 0700 when it is not there."""
    var update_account: String
    """The update-account file."""
    var daemon_plist: String
    """The daemon's launchd plist, which the hostkeeper pkg installs and `launchctl bootstrap` loads when the job is not loaded."""

    def __init__(
        out self,
        var sources: Sources,
        binary: String,
        pki_current: String,
        config_dir: String,
        staging_dir: String,
        update_account: String,
        daemon_plist: String,
    ):
        self.sources = sources^
        self.binary = binary.copy()
        self.pki_current = pki_current.copy()
        self.config_dir = config_dir.copy()
        self.staging_dir = staging_dir.copy()
        self.update_account = update_account.copy()
        self.daemon_plist = daemon_plist.copy()

    @staticmethod
    def host() -> Paths:
        """The Mac's own paths."""
        return Paths(
            Sources.host(),
            INSTALLED_BINARY,
            PKI_CURRENT,
            CONFIG_DIR,
            STAGING_DIR,
            UPDATE_ACCOUNT_FILE,
            Postinstall.pkg().plist,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.sources == other.sources
            and self.binary == other.binary
            and self.pki_current == other.pki_current
            and self.config_dir == other.config_dir
            and self.staging_dir == other.staging_dir
            and self.update_account == other.update_account
            and self.daemon_plist == other.daemon_plist
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Pause(Copyable, Deinitable, Movable):
    """The pause between attempts."""

    def pause(self, secs: UInt64):
        ...


struct ThreadPause(Pause, Copyable, Movable):
    """The real pause: the thread sleeps."""

    def __init__(out self):
        pass

    def pause(self, secs: UInt64):
        sleep_secs(secs)


trait Log(Copyable, Deinitable, Movable):
    """Where progress and each failed attempt's reason are told, one line each."""

    def line(self, text: String):
        ...


struct Ports[T: Transport, K: Tools, P: Pause, L: Log](Movable):
    """What the bootstrap runs against."""

    var transport: Self.T
    """The HTTPS transport of the downloads."""
    var tools: Self.K
    """`pkgutil`, `installer` and `launchctl`."""
    var pause: Self.P
    var log: Self.L

    def __init__(out self, var transport: Self.T, var tools: Self.K, var pause: Self.P, var log: Self.L):
        self.transport = transport^
        self.tools = tools^
        self.pause = pause^
        self.log = log^


struct Outcome(Copyable, Movable, Writable):
    """What a run did."""

    comptime ALREADY_SET_UP: Int = 0
    """Hostkeeper was there already and launchd has the daemon's job loaded; nothing was touched."""
    comptime LOADED: Int = 1
    """Hostkeeper was there already and launchd did not have the daemon's job loaded: the job was enabled and loaded."""
    comptime INSTALLED: Int = 2
    """The pkg of `version` was installed."""
    var kind: Int
    var version: String
    var daemon_config: Written
    var signers_file: Written
    var update_account: Optional[Written]
    """The update-account file; nothing when the settings name no update account."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.version = String()
        self.daemon_config = Written.KEPT
        self.signers_file = Written.KEPT
        self.update_account = Optional[Written]()

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ALREADY_SET_UP:
            writer.write("hostkeeper is installed; nothing to do")
        elif self.kind == Self.LOADED:
            writer.write("hostkeeper is installed and its job was not loaded: enabled and loaded it")
        else:
            writer.write(
                "installed hostkeeper ",
                self.version,
                " (hostkeeper.toml ",
                self.daemon_config,
                ", macos-pkg.toml ",
                self.signers_file,
                ", ",
            )
            if self.update_account:
                writer.write("update-account ", self.update_account.value(), ")")
            else:
                writer.write("no update account)")


struct RunError(Copyable, Movable, Writable):
    """Why an attempt failed."""

    comptime SETTINGS: Int = 0
    comptime PACKAGE: Int = 1
    comptime SIGNER: Int = 2
    comptime FILE: Int = 3
    comptime TOOL: Int = 4
    comptime INSTALLER: Int = 5
    comptime LAUNCHCTL: Int = 6
    comptime SIGNERS: Int = 7
    comptime STAGING: Int = 8
    comptime STAGING_NOT_TRUSTED: Int = 9
    var kind: Int
    var text: String
    """What the error says."""
    var tool: String
    """For `TOOL`: the program's own name."""
    var verb: String
    """For `LAUNCHCTL`: the command."""
    var code: Optional[Int]
    """For `INSTALLER` and `LAUNCHCTL`: the exit code."""
    var file_kind: Int
    """For `FILE`: the `FileError` kind."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()
        self.tool = String()
        self.verb = String()
        self.code = Optional[Int]()
        self.file_kind = -1

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _debug_code(code: Optional[Int]) -> String:
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def _launchctl_error(verb: String, output: ToolOutput) -> RunError:
    var error = RunError(
        RunError.LAUNCHCTL, "launchctl " + verb + " exited " + _debug_code(output.code) + ": " + last_line(output)
    )
    error.verb = verb.copy()
    error.code = output.code
    return error^


struct GaveUp(Copyable, Movable, Writable):
    """The run that ended without an install: every attempt failed until the wait was used up."""

    var attempts: Int
    var last: RunError

    def __init__(out self, attempts: Int, var last: RunError):
        self.attempts = attempts
        self.last = last^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("gave up after ", self.attempts, " attempt(s); the last failed: ", self.last)


def installed_marker(paths: Paths) -> String:
    """The marker of a finished install, in the staging directory: made after `installer` exited 0."""
    return join(paths.staging_dir, MARKER)


def _there(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


def is_set_up(paths: Paths) -> Bool:
    """Whether hostkeeper's files are on this Mac (the daemon's job may still not be loaded, which `run` checks): the Mac holds a host
    certificate, or the binary its pkg installs is there and an install of ours finished (the marker). The pkg lays its payload down before
    its postinstall runs, so a binary alone can be an install that failed half way; that Mac is installed again, which loads the job."""
    return _there(paths.pki_current) or (_there(paths.binary) and _there(installed_marker(paths)))


def run[T: Transport, K: Tools, P: Pause, L: Log](paths: Paths, ports: Ports[T, K, P, L]) raises GaveUp -> Outcome:
    """One run, as the module says."""
    var waited: UInt64 = 0
    var attempts = 0
    while True:
        attempts += 1
        var settings = Optional[Settings]()
        var refused = Optional[SettingsError]()
        try:
            settings = Optional[Settings](paths.sources.load())
        except e:
            refused = Optional[SettingsError](e^)
        var bounds = Bounds()
        if settings:
            bounds = settings.value().bounds
        var failure = Optional[RunError]()
        try:
            if is_set_up(paths):
                return _ensure_job_loaded(paths, ports, bounds)
            if not settings:
                raise RunError(RunError.SETTINGS, String(refused.value()))
            return _install(paths, ports, settings.value())
        except e:
            failure = Optional[RunError](e^)
        ports.log.line("attempt " + String(attempts) + " failed: " + String(failure.value()))
        if waited + bounds.retry_secs > bounds.wait_secs:
            raise GaveUp(attempts, failure.take())
        ports.log.line("trying again in " + String(bounds.retry_secs) + " seconds")
        ports.pause.pause(bounds.retry_secs)
        waited += bounds.retry_secs
    raise GaveUp(attempts, RunError(RunError.STAGING, String()))


def _run_tool[K: Tools](tools: K, tool: Tool, args: List[String], deadline: UInt64) raises RunError -> ToolOutput:
    # The program's own name, the last part of its absolute path.
    var path = tool.path()
    var name = String(path[byte = path.rfind("/") + 1 :])
    try:
        return tools.run(tool, args, deadline)
    except e:
        var error = RunError(RunError.TOOL, name + " could not be run: " + String(e))
        error.tool = name^
        raise error^


def _job_is_loaded[K: Tools](tools: K, label: Label, deadline: UInt64) raises RunError -> Bool:
    """Whether launchd has the daemon's job loaded: `launchctl print system/<label>` exits 0 for a job it holds, and for one it does not hold
    exits `EXIT_NOT_LOADED` or says `NOT_LOADED_TEXT`. Any other end is an error."""
    var printed = _run_tool(tools, Tool.LAUNCHCTL, print_args(label), deadline)
    if printed.code and printed.code.value() == 0:
        return True
    if (
        (printed.code and printed.code.value() == EXIT_NOT_LOADED)
        or NOT_LOADED_TEXT in utf8_lossy(Span(printed.stdout))
        or NOT_LOADED_TEXT in utf8_lossy(Span(printed.stderr))
    ):
        return False
    raise _launchctl_error("print", printed)


def _exited_zero(output: ToolOutput) -> Bool:
    return Bool(output.code) and output.code.value() == 0


def _ensure_job_loaded[
    T: Transport, K: Tools, P: Pause, L: Log
](paths: Paths, ports: Ports[T, K, P, L], bounds: Bounds) raises RunError -> Outcome:
    """Step 1: a Mac that has hostkeeper has the daemon's job loaded, else it is enabled and loaded. The `enable` comes first because
    `launchctl bootstrap` does not load a job that is marked disabled."""
    var label = Label.daemon()
    var deadline = bounds.tool_timeout_secs
    if _job_is_loaded(ports.tools, label, deadline):
        return Outcome(Outcome.ALREADY_SET_UP)
    ports.log.line(String(label) + " is not loaded; enabling and loading it")
    var enabled = _run_tool(ports.tools, Tool.LAUNCHCTL, enable_args(label), deadline)
    if not _exited_zero(enabled):
        raise _launchctl_error("enable", enabled)
    var loaded = _run_tool(ports.tools, Tool.LAUNCHCTL, bootstrap_args(paths.daemon_plist), deadline)
    # A failed bootstrap is not an error when launchd has the job by now.
    if not _exited_zero(loaded) and not _job_is_loaded(ports.tools, label, deadline):
        raise _launchctl_error("bootstrap", loaded)
    return Outcome(Outcome.LOADED)


def _render_signers(own: List[String]) raises -> String:
    """The text of the signers file of `own`, held to the daemon's own reader of it."""
    var table = TomlValue(TomlKind.TABLE)
    table.set("signers", TomlValue(strings=own))
    var text = HEADER + write_toml(table)
    _ = parse(text.as_bytes())
    return text^


def _signers_text(settings: Settings, leaf: Fingerprint) raises RunError -> String:
    """The text of the signers file: the settings' signers, else the leaf of the checked pkg."""
    var own = List[String]()
    if len(settings.macos_pkg_signers) == 0:
        own.append(leaf.as_str())
    else:
        own = settings.macos_pkg_signers.copy()
    try:
        return _render_signers(own)
    except e:
        # Every value is a list of strings the writer writes, and the file is the leaf's or the settings' checked signers: the check
        # of the text the daemon reads is one the Rust makes too.
        raise RunError(RunError.SIGNERS, "the signers file text is refused: " + String(e))


def _staging_error(path: String, e: IoError) -> RunError:
    return RunError(RunError.STAGING, "the staging directory " + path + ": " + String(e))


def _remove(path: String):
    """Removes `path`; it is not an error that it is not there."""
    try:
        unlink(path)
    except:
        pass


def _install[
    T: Transport, K: Tools, P: Pause, L: Log
](paths: Paths, ports: Ports[T, K, P, L], settings: Settings) raises RunError -> Outcome:
    """One attempt, with the staged pkg removed however it ends."""
    var staging = paths.staging_dir.copy()
    try:
        mkdir_p(staging, 0o700)
    except e:
        raise _staging_error(staging, e)
    var meta: FileStat
    try:
        meta = lstat(staging).value()
    except e:
        raise _staging_error(staging, e)
    # One test of both: the owner differing, or any write bit of the group or others.
    if (meta.uid ^ paths.sources.trusted_uid) != 0 or (meta.mode & 0o022) != 0:
        raise RunError(
            RunError.STAGING_NOT_TRUSTED,
            "the staging directory "
            + staging
            + " must be owned by uid "
            + String(paths.sources.trusted_uid)
            + " and not writable by others",
        )
    var pkg = join(staging, STAGED)
    _remove(pkg)
    var outcome = Optional[Outcome]()
    var failure = Optional[RunError]()
    try:
        outcome = Optional[Outcome](_stage_and_install(paths, ports, settings, pkg))
    except e:
        failure = Optional[RunError](e^)
    _remove(pkg)
    if failure:
        raise failure.take()
    return outcome.take()


def _stage_and_install[
    T: Transport, K: Tools, P: Pause, L: Log
](paths: Paths, ports: Ports[T, K, P, L], settings: Settings, pkg: String) raises RunError -> Outcome:
    var located: Located
    try:
        located = locate(ports.transport, settings)
    except e:
        raise RunError(RunError.PACKAGE, String(e))
    ports.log.line("fetching hostkeeper " + located.version + " from " + located.url)
    try:
        download(ports.transport, settings, located, pkg)
    except e:
        raise RunError(RunError.PACKAGE, String(e))
    var checked = _run_tool(
        ports.tools, Tool.PKGUTIL, _args2("--check-signature", pkg), settings.bounds.tool_timeout_secs
    )
    var leaf: Fingerprint
    try:
        leaf = check(checked.code, utf8_lossy(Span(checked.stdout)), settings.team_id)
    except e:
        raise RunError(RunError.SIGNER, "the pkg is refused: " + String(e))
    var signers = _signers_text(settings, leaf)
    var made = List[String]()
    var outcome = Outcome(Outcome.INSTALLED)
    var failure = Optional[RunError]()
    try:
        _write_and_install(paths, ports, settings, signers, pkg, made, outcome)
    except e:
        failure = Optional[RunError](e^)
    if failure:
        # The files this attempt made are not authoritative: the next attempt reads the settings again, so a corrected value is not
        # shadowed by a stale file.
        for path in made:
            _remove(path)
        raise failure.take()
    var marker = installed_marker(paths)
    try:
        _ = open_path(marker, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o666)
    except e:
        raise RunError(RunError.STAGING, "the staging directory " + marker + ": " + String(e))
    outcome.version = located.version.copy()
    return outcome^


def _args2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _file_error(e: FileError) -> RunError:
    var error = RunError(RunError.FILE, String(e))
    error.file_kind = e.kind
    return error^


def _write_and_install[
    T: Transport, K: Tools, P: Pause, L: Log
](
    paths: Paths,
    ports: Ports[T, K, P, L],
    settings: Settings,
    signers: String,
    pkg: String,
    mut made: List[String],
    mut outcome: Outcome,
) raises RunError:
    """Writes the files of step 4, each path it made pushed to `made`, then runs `installer`."""
    var config = join(paths.config_dir, DAEMON_CONFIG)
    try:
        outcome.daemon_config = write_if_absent(config, settings.daemon_config(), 0o600)
    except e:
        raise _file_error(e)
    if outcome.daemon_config == Written.MADE:
        made.append(config^)
    var signers_path = join(paths.config_dir, SIGNERS_FILE)
    try:
        outcome.signers_file = write_if_absent(signers_path, signers, 0o644)
    except e:
        raise _file_error(e)
    if outcome.signers_file == Written.MADE:
        made.append(signers_path^)
    if settings.update_account:
        var written: Written
        try:
            written = write_private(
                paths.update_account, settings.update_account.value().file_text(), paths.sources.trusted_uid
            )
        except e:
            raise _file_error(e)
        outcome.update_account = Optional[Written](written)
        if written == Written.MADE:
            made.append(paths.update_account.copy())
    var args = List[String]()
    args.append("-pkg")
    args.append(pkg)
    args.append("-target")
    args.append("/")
    var installed = _run_tool(ports.tools, Tool.INSTALLER, args, settings.bounds.installer_timeout_secs)
    if not _exited_zero(installed):
        var error = RunError(
            RunError.INSTALLER, "installer exited " + _debug_code(installed.code) + ": " + last_line(installed)
        )
        error.code = installed.code
        raise error^


def log_line(text: String) -> String:
    """A line of the program's log: its name, a colon, the text and a newline."""
    return "hostkeeper-bootstrap: " + text + "\n"


struct StderrLog(Log, Copyable, Movable):
    """The program's log: each line on standard error."""

    def __init__(out self):
        pass

    def line(self, text: String):
        print(log_line(text), end="", file=FileDescriptor(2))
