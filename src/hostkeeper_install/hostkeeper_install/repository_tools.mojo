# =============================================================================
# repository_tools.mojo -- the tools a repository installer runs, by absolute path, and the port they run behind
# (packages.md section 5.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/tools.rs. Every run is a transient unit (packages-repositories.md
# section 4.6): offline (`PrivateNetwork=yes`) but for a backend's two fetch commands, which run confined to the work
# directory (`ProtectSystem=strict`, `ReadWritePaths=`).
#
# Deviations from the Rust: `Tool` and `Network` are values with `comptime` constants (`Tool.all()` is the Rust `ALL`);
# the environment of a run is a `List[EnvVar]`, `EnvVar` being the step launcher's `ToolEnv` (name and value) that a run
# is handed to the launcher as; paths are `String`s; `ToolError` writes its text; `Tools` and `Pause` are traits, and a
# port is a type parameter (`Pause`'s `Sleep` is the host's pause, `std.time.sleep`).
# =============================================================================

from std.time import sleep

from hostkeeper_steps.launcher import ToolEnv

from hostkeeper_install._text import trim, utf8_lossy

comptime EnvVar = ToolEnv
"""One variable of a run's environment: a name and a value."""


@fieldwise_init
struct Tool(Equatable, ImplicitlyCopyable, Movable):
    """A tool of the host's own, run by its absolute path."""

    var _value: Int

    comptime APT_GET = Tool(0)
    """`/usr/bin/apt-get`: the index fetch, the simulation, the download and the install."""
    comptime APT_CACHE = Tool(1)
    """`/usr/bin/apt-cache`: the index's stanza of one version."""
    comptime APT_MARK = Tool(2)
    """`/usr/bin/apt-mark`: the hold."""
    comptime DPKG = Tool(3)
    """`/usr/bin/dpkg`: the architecture and the purge."""
    comptime DPKG_DEB = Tool(4)
    """`/usr/bin/dpkg-deb`: the control fields, the control members and the extraction."""
    comptime DPKG_QUERY = Tool(5)
    """`/usr/bin/dpkg-query`: the installed version."""
    comptime SYSTEMCTL = Tool(6)
    """`/usr/bin/systemctl`: the service manager's reload after the units changed."""

    @staticmethod
    def all() -> List[Tool]:
        """Every tool."""
        var out = List[Tool]()
        out.append(Self.APT_GET)
        out.append(Self.APT_CACHE)
        out.append(Self.APT_MARK)
        out.append(Self.DPKG)
        out.append(Self.DPKG_DEB)
        out.append(Self.DPKG_QUERY)
        out.append(Self.SYSTEMCTL)
        return out^

    def name(self) -> String:
        """The tool's short name, as a unit name and a report spell it."""
        if self == Self.APT_GET:
            return "apt-get"
        if self == Self.APT_CACHE:
            return "apt-cache"
        if self == Self.APT_MARK:
            return "apt-mark"
        if self == Self.DPKG:
            return "dpkg"
        if self == Self.DPKG_DEB:
            return "dpkg-deb"
        if self == Self.DPKG_QUERY:
            return "dpkg-query"
        return "systemctl"

    def path(self) -> String:
        """The tool's absolute path on a host."""
        return "/usr/bin/" + self.name()

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct Network(Equatable, ImplicitlyCopyable, Movable):
    """Whether a run may reach the network."""

    var _value: Int

    comptime OFFLINE = Network(0)
    """No network: every run but a fetch."""
    comptime FETCH = Network(1)
    """The network, from the one repository the work directory names: a backend's two fetch commands only, which run no
    package script and are always confined."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


def _same_list(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Run(Copyable, Equatable, Movable):
    """One run of a tool."""

    var tool: Tool
    """The tool."""
    var args: List[String]
    """Its arguments, after the program."""
    var network: Network
    """Whether it may reach the network."""
    var writable: Optional[List[String]]
    """`Some`: the only paths it may write (`ProtectSystem=strict`); `None`: the host's system, as an install and a purge
    must."""
    var working_dir: Optional[String]
    """The directory it runs in, when it writes there (`apt-get download`)."""
    var env: List[EnvVar]
    """Its environment, beside the service manager's own."""
    var bound_secs: UInt64
    """Its bound, in seconds."""

    def __init__(
        out self,
        tool: Tool,
        var args: List[String],
        network: Network,
        var writable: Optional[List[String]],
        var working_dir: Optional[String],
        var env: List[EnvVar],
        bound_secs: UInt64,
    ):
        self.tool = tool
        self.args = args^
        self.network = network
        self.writable = writable^
        self.working_dir = working_dir^
        self.env = env^
        self.bound_secs = bound_secs

    @staticmethod
    def offline(tool: Tool, var args: List[String], bound_secs: UInt64) -> Run:
        """An offline run of `tool` with `args`, unconfined, in no directory, with `LC_ALL=C` so its messages are the ones
        the backend reads."""
        var env = List[EnvVar]()
        env.append(EnvVar("LC_ALL", "C"))
        return Run(tool, args^, Network.OFFLINE, None, None, env^, bound_secs)

    def writing(self, paths: List[String]) -> Run:
        """The run, confined to writing `paths`."""
        var out = self.copy()
        out.writable = Optional[List[String]](paths.copy())
        return out^

    def fetching(self) -> Run:
        """The run, with the network."""
        var out = self.copy()
        out.network = Network.FETCH
        return out^

    def in_dir(self, dir: String) -> Run:
        """The run, in `dir`."""
        var out = self.copy()
        out.working_dir = Optional[String](dir.copy())
        return out^

    def with_env(self, name: String, value: String) -> Run:
        """The run, with `name` set to `value` too."""
        var out = self.copy()
        out.env.append(EnvVar(name, value))
        return out^

    def __eq__(self, other: Self) -> Bool:
        if self.tool != other.tool or self.network != other.network or self.bound_secs != other.bound_secs:
            return False
        if not _same_list(self.args, other.args):
            return False
        if Bool(self.writable) != Bool(other.writable):
            return False
        if self.writable and not _same_list(self.writable.value(), other.writable.value()):
            return False
        if Bool(self.working_dir) != Bool(other.working_dir):
            return False
        if self.working_dir and self.working_dir.value() != other.working_dir.value():
            return False
        return self.env == other.env

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ToolOutput(Copyable, Equatable, Movable):
    """What a tool printed, and how it exited (`None`: killed by a signal or by its bound)."""

    var code: Optional[Int]
    """The exit code."""
    var stdout: List[UInt8]
    """What it wrote to its standard output, as far as it was kept."""
    var stderr: List[UInt8]
    """What it wrote to its standard error, as far as it was kept."""
    var cut: Bool
    """Whether either stream lost its beginning, so a listing read from it is incomplete."""

    def __init__(out self):
        """The output of a run with no exit code and nothing printed."""
        self.code = None
        self.stdout = List[UInt8]()
        self.stderr = List[UInt8]()
        self.cut = False

    def __init__(out self, var code: Optional[Int], var stdout: List[UInt8], var stderr: List[UInt8], cut: Bool):
        self.code = code^
        self.stdout = stdout^
        self.stderr = stderr^
        self.cut = cut

    @staticmethod
    def empty() -> ToolOutput:
        """The output of a run with no exit code and nothing printed: `ToolOutput::default()`."""
        return ToolOutput()

    @staticmethod
    def exit(code: Int, stdout: String) -> ToolOutput:
        """An output that exited with `code` and printed `stdout`."""
        var out = List[UInt8]()
        out.extend(stdout.as_bytes())
        return ToolOutput(Optional[Int](code), out^, List[UInt8](), False)

    def succeeded(self) -> Bool:
        """Whether the tool exited 0."""
        if self.code:
            return self.code.value() == 0
        return False

    def stdout_text(self) -> String:
        """Standard output as text, `String::from_utf8_lossy`."""
        return utf8_lossy(Span(self.stdout))

    def stderr_text(self) -> String:
        """Standard error as text, `String::from_utf8_lossy`."""
        return utf8_lossy(Span(self.stderr))

    def text(self) -> String:
        """Both streams as text, standard error after standard output."""
        return utf8_lossy(Span(self.stdout)) + "\n" + utf8_lossy(Span(self.stderr))

    def last_line(self) -> String:
        """The last line of either stream that holds anything, from its standard error first, then its standard output:
        what a failure report quotes. An `E:` line of apt's wins over any other."""
        var err = _lines(self.stderr)
        var out = _lines(self.stdout)
        var at = len(out)
        while at > 0:
            at -= 1
            if out[at].startswith("E:"):
                return out[at].copy()
        at = len(err)
        while at > 0:
            at -= 1
            if err[at].startswith("E:"):
                return err[at].copy()
        if len(err) > 0:
            return err[len(err) - 1].copy()
        if len(out) > 0:
            return out[len(out) - 1].copy()
        return String()

    def __eq__(self, other: Self) -> Bool:
        if self.cut != other.cut or self.stdout != other.stdout or self.stderr != other.stderr:
            return False
        if Bool(self.code) != Bool(other.code):
            return False
        if self.code:
            return self.code.value() == other.code.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _lines(bytes: List[UInt8]) -> List[String]:
    """The lines of a stream that hold anything, trimmed, in order."""
    var out = List[String]()
    for line in utf8_lossy(Span(bytes)).split("\n"):
        var text = trim(String(line))
        if text.byte_length() > 0:
            out.append(text^)
    return out^


struct ToolError(Copyable, Equatable, Movable, Writable):
    """Why a tool did not run to its end."""

    var message: String
    """What the report says."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait Tools(Copyable, Deinitable, Movable):
    """Runs a tool and waits for it to end within its bound."""

    def run(self, run: Run) raises ToolError -> ToolOutput:
        ...


struct LockWait(Copyable, Equatable, Movable):
    """A wait for the package manager's lock, as it is reported while it lasts (`lock_wait`)."""

    var tool: Tool
    """The tool that found the lock held: `dpkg` (the purge) or `apt-mark` (the hold)."""
    var waited_secs: UInt64
    """The seconds waited so far."""
    var bound_secs: UInt64
    """The seconds the step waits at most (`--package-lock-wait-secs`)."""
    var holder: String
    """The tool's last line, which names the process holding the lock."""

    def __init__(out self, tool: Tool, waited_secs: UInt64, bound_secs: UInt64, holder: String):
        self.tool = tool
        self.waited_secs = waited_secs
        self.bound_secs = bound_secs
        self.holder = holder.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tool == other.tool
            and self.waited_secs == other.waited_secs
            and self.bound_secs == other.bound_secs
            and self.holder == other.holder
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Pause(Copyable, Deinitable, Movable):
    """Waits between two tries of a tool whose lock is held (dpkg and apt-mark have no lock timeout of their own), and says
    that it waits."""

    def pause(self, secs: UInt64):
        """Waits `secs` seconds."""
        ...

    def lock_wait(self, wait: LockWait):
        """Reports a wait for the package manager's lock that is going on."""
        ...


struct Sleep(Copyable, Movable, Pause):
    """The host's pause: the thread sleeps; a wait is reported nowhere."""

    def __init__(out self):
        pass

    def pause(self, secs: UInt64):
        sleep(Float64(secs))

    def lock_wait(self, wait: LockWait):
        pass
