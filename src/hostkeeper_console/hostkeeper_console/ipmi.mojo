# =============================================================================
# ipmi.mojo -- the `ipmitool` port (decision D6 and section 17.3 of the console broker's design): how the coordinator runs the
# BMC tool, and what a run of it is to `bmc.mojo`.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/ipmi.rs. The coordinator runs `ipmitool` as one interactive session per command:
# `ipmitool -I lanplus -H <address> -U <user> -E -C <cipher> -L <privilege> -N <timeout> -R <retries> shell`, on pipes. The tool
# opens its RMCP+ session at start, before it reads a command, and then answers one command at a time, each answer ending at its
# prompt (`ipmitool> `). The password reaches it in the environment (`-E` reads `PASSWORD_VARIABLE`) and never in its arguments;
# the user name is an argument, since the tool takes it nowhere else. Nothing in this module prints either: an `Invocation` and a
# `ToolText` print redacted.
#
# A Serial over LAN session is not a shell: after the checks of a shell session, the coordinator runs `ipmitool ... sol activate`
# as a run of its own (`Invocation.sol`, `Tool.activate`), handed over as its raw streams. It is started with the escape byte
# `SOL_ESCAPE` (`-e`), which UTF-8 never contains. `Tool` is the port: the coordinator's implementation starts the process, and
# `testing.mojo` is the double the tests script.
#
# Differences from the Rust:
#   * `dyn Tool`, `Box<dyn Shell>` and `Activated` are traits with associated types: `Tool` names the `Shell` and the `Activation`
#     it opens, and `Bmc` is generic over the tool. A `Shell` ends with its `close` (Mojo destroys a value after its last use, not
#     at the end of its scope, so the places that must end a session before the next step call `close` themselves; a value
#     destroyed without it is closed by its own destructor, and `close` of a closed one does nothing).
#   * `Activated.input`, `.output` and `.end` are one `Activation` that never waits: `write_some` takes what the program's input
#     takes now (0: nothing), `read_some` answers the bytes that are there (`NOTHING_YET` for none yet, 0 for the end of the
#     stream), and `end` stops the program and answers what it wrote to its standard error (the Rust `Ending`). What the Rust does
#     on a blocked thread the caller of these does on its next step.
#   * An `Invocation` holds the credential in an `ArcPointer`, as `BmcCredential` is not copied.
#   * `Send + Sync` has no counterpart: the coordinator's tool holds its own lock.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_console.address import Address
from hostkeeper_console.credential import BmcCredential

comptime PROMPT: StaticString = "ipmitool> "
"""What the tool prints when it waits for the next command."""

comptime PASSWORD_VARIABLE: StaticString = "IPMI_PASSWORD"
"""The environment variable `-E` reads the password from."""

comptime SOL_ESCAPE: UInt8 = 0xFF
"""The escape byte of a Serial over LAN session (`-e`): 0xff, which UTF-8 never contains, so no browser terminal sends it, and the
bridge drops it from any client's input."""

comptime NOTHING_YET: Int = -1
"""What `Activation.read_some` answers when no byte has arrived and the program still runs."""


struct Privilege(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The privilege level the session asks for (`-L`)."""

    comptime USER = Privilege(0)
    """`USER`."""
    comptime OPERATOR = Privilege(1)
    """`OPERATOR`: enough for Serial over LAN and for power."""
    comptime ADMINISTRATOR = Privilege(2)
    """`ADMINISTRATOR`, the default."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def as_str(self) -> String:
        """The level as `-L` takes it."""
        if self.index == 0:
            return String("USER")
        if self.index == 1:
            return String("OPERATOR")
        return String("ADMINISTRATOR")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        if self.index == 0:
            writer.write("User")
        elif self.index == 1:
            writer.write("Operator")
        else:
            writer.write("Administrator")


struct Settings(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How each session is run: the coordinator's `--console-ipmi-*` flags."""

    var cipher: UInt8
    """The RMCP+ cipher suite (`-C`, `--console-ipmi-cipher`)."""
    var privilege: Privilege
    """The privilege level (`-L`, `--console-ipmi-privilege`)."""
    var timeout_secs: UInt32
    """The seconds the tool waits for each answer (`-N`, `--console-ipmi-timeout-s`)."""
    var retries: UInt32
    """How often the tool sends a request again that had no answer (`-R`, `--console-ipmi-retries`)."""

    def __init__(out self, cipher: UInt8, privilege: Privilege, timeout_secs: UInt32, retries: UInt32):
        self.cipher = cipher
        self.privilege = privilege
        self.timeout_secs = timeout_secs
        self.retries = retries

    @staticmethod
    def default() -> Self:
        """The design's defaults: cipher suite 3, `ADMINISTRATOR`, 1 second, 2 retries."""
        return Self(3, Privilege.ADMINISTRATOR, 1, 2)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cipher == other.cipher
            and self.privilege == other.privilege
            and self.timeout_secs == other.timeout_secs
            and self.retries == other.retries
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ToolText(Copyable, Equatable, Movable, Writable):
    """Text the tool wrote to its standard error. It may hold the user name, so it is read by `bmc.mojo` to name a failure and is
    never printed: writing it gives its length only."""

    var _text: String

    def __init__(out self, text: String):
        self._text = text.copy()

    def as_str(self) -> String:
        """The text, to be matched and never shown."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ToolText(<", len(self._text.as_bytes()), " bytes>)")


struct ShellError(Copyable, Equatable, Movable, Writable):
    """Why a run of the tool gave no answer."""

    comptime START = 0
    """The program could not be started."""
    comptime DEADLINE = 1
    """No prompt came within the run's deadline, and the program was killed."""
    comptime ENDED = 2
    """The program ended before its next prompt, having written `text` to its standard error."""

    var kind: Int
    var text: ToolText
    """For `ENDED`, what the program wrote to its standard error."""

    def __init__(out self, kind: Int, text: ToolText):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def start() -> Self:
        return Self(Self.START, ToolText(String()))

    @staticmethod
    def deadline() -> Self:
        return Self(Self.DEADLINE, ToolText(String()))

    @staticmethod
    def ended(text: ToolText) -> Self:
        return Self(Self.ENDED, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.START:
            writer.write("Start")
        elif self.kind == Self.DEADLINE:
            writer.write("Deadline")
        else:
            writer.write("Ended(", self.text, ")")


struct DeviceError(Copyable, Equatable, Movable, Writable):
    """Why the streams of an activated run could not be written or read (the Rust `io::Error` of them): the text says which."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


struct Invocation(Copyable, Movable, Writable):
    """One run of the tool: its arguments and, for its environment only, the password. Printed, it shows neither the arguments
    (the user name is among them) nor the password."""

    var _args: List[String]
    var _escape: Optional[UInt8]
    var _credential: ArcPointer[BmcCredential]

    def __init__(out self, var args: List[String], escape: Optional[UInt8], credential: ArcPointer[BmcCredential]):
        self._args = args^
        self._escape = escape
        self._credential = credential

    @staticmethod
    def new(
        address: Address, credential: ArcPointer[BmcCredential], settings: Settings, verbose: Bool
    ) -> Self:
        """The shell session at `address` as `credential`, run as `settings` say; with `verbose`, the tool also says why a
        session could not be opened (`-v`), which is all such a run is for."""
        var args = List[String]()
        args.append("-I")
        args.append("lanplus")
        args.append("-H")
        args.append(String(address))
        args.append("-U")
        args.append(credential[].user())
        args.append("-E")
        args.append("-C")
        args.append(String(settings.cipher))
        args.append("-L")
        args.append(settings.privilege.as_str())
        args.append("-N")
        args.append(String(settings.timeout_secs))
        args.append("-R")
        args.append(String(settings.retries))
        if verbose:
            args.append("-v")
        args.append("shell")
        return Self(args^, Optional[UInt8](), credential)

    @staticmethod
    def sol(address: Address, credential: ArcPointer[BmcCredential], settings: Settings) -> Self:
        """The run that activates Serial over LAN at `address` as `credential`, run as `settings` say: `sol activate` in place
        of `shell`, with the escape byte `SOL_ESCAPE`."""
        var run = Self.new(address, credential, settings, False)
        _ = run._args.pop()
        run._args.append("sol")
        run._args.append("activate")
        run._escape = Optional[UInt8](SOL_ESCAPE)
        return run^

    def args(self) -> List[String]:
        """The tool's arguments, after the program and the escape byte."""
        return self._args.copy()

    def escape(self) -> Optional[UInt8]:
        """The escape byte, which `-e` gives as one raw byte before `args`, when the run activates Serial over LAN."""
        return self._escape

    def password(self) -> String:
        """The password, for the value of `PASSWORD_VARIABLE` in the tool's environment and for nothing else."""
        return self._credential[].password()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Invocation { <redacted> }")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("Invocation { <redacted> }")


trait Shell(Deinitable, Movable):
    """An open session of the tool. Closing it ends the session and the program."""

    def ask(mut self, command: String) raises ShellError -> String:
        """Sends `command` and answers what the tool printed for it, up to its next prompt. Raises `ShellError` when no prompt
        came in time, or the program ended."""
        ...

    def close(mut self):
        """Ends the session and the program. Closing a session that is closed does nothing."""
        ...


trait Activation(Deinitable, Movable):
    """A run of the tool handed over as its raw streams."""

    def write_some(mut self, data: Span[UInt8, _]) raises DeviceError -> Int:
        """Writes the first bytes of `data` to the tool's standard input, as many as it takes now, and says how many (0 when it
        takes none yet: the caller offers the rest later). Raises when the program's input is closed."""
        ...

    def read_some(mut self, mut dst: List[UInt8], max: Int) raises DeviceError -> Int:
        """Appends at most `max` (at least 1) of the bytes the tool printed to `dst` and says how many; `NOTHING_YET` when none
        came and the program still runs; 0 at the end of the stream, once the program ended and every byte was read."""
        ...

    def end(mut self) -> ToolText:
        """Stops the program, if it still runs, sends it nothing more and answers what it wrote to its standard error (never
        `exit`: on an activated run that would be a line typed at the host). Ending a run that ended does nothing more."""
        ...


trait Tool(Copyable, Deinitable, Movable):
    """The BMC tool: one session per call of `open` or `activate`."""

    comptime ShellT: Shell
    """The session `open` gives."""
    comptime ActivationT: Activation
    """The run `activate` gives."""

    def open(self, invocation: Invocation) raises ShellError -> Self.ShellT:
        """Starts the tool as `invocation` says and waits for its first prompt, which comes once its session with the BMC is
        open. Raises `ShellError`: it could not be started, gave no prompt in time, or ended first (no answer at the address, a
        refused credential, no free session)."""
        ...

    def activate(self, invocation: Invocation) raises ShellError -> Self.ActivationT:
        """Starts the tool as `invocation` (one of `Invocation.sol`) says and hands it over as its raw streams at once: whether
        its session opened is told by what it prints, and its end by the end of its output and what it wrote to its standard
        error. Raises `ShellError.START` when it could not be started."""
        ...
