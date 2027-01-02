# =============================================================================
# scripted.mojo -- a scripted double of the `Tool` port, for the tests of this package and of the coordinator's console.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/scripted.rs (feature `testing` there; an ordinary module here): each `open` of `Scripted`
# takes the next script, which either refuses the session or answers its commands in turn, and everything the double was asked is
# recorded. `Scripted.sol_session` scripts the checks' session and then an activation (`Scripted.activate`) whose streams' other
# end, the host's serial port, the test holds (`SolHost`). It starts no process and opens no socket.
#
# Clones share their scripts and what was seen (an `ArcPointer`), as the Rust clones do, so the tool the coordinator holds and the
# one the test scripts are one.
#
# Differences from the Rust:
#   * The serial port's two channels are queues that never wait: `SolHost.say` answers whether the bytes were taken (False while
#     the tool has not read the last message: each queue holds `capacity` messages, 1 by default, as the Rust channels), and the
#     activation's `write_some` takes a write only while the queue has room (0 bytes otherwise) and `read_some` answers
#     `NOTHING_YET` for an open port with nothing said. `SolHost.take_typed` is the Rust `typed.try_recv()`.
#   * A held session (`held_session`) keeps its open waiting for `Held.release` by looking at a flag again and again: a test that
#     holds a session runs the call that opens it on a thread of its own and releases it from the test's; a single-threaded test
#     releases it before the call (the open then sets `entered` and goes on). No time is involved.
#   * Activations record `Closed` once, when `end` is called; one that is dropped without `end` records nothing, as in Rust.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_steps._sys import yield_now

from hostkeeper_console.ipmi import (
    Activation,
    Shell,
    DeviceError,
    Invocation,
    NOTHING_YET,
    ShellError,
    Tool,
    ToolText,
)


struct Seen(Copyable, Equatable, Movable, Writable):
    """What the double was asked, in order."""

    comptime OPEN = 0
    """A session was asked for with these `args`, and this was the `password` the invocation held for the environment."""
    comptime ASK = 1
    """A command was sent in the open session."""
    comptime CLOSED = 2
    """The open session was dropped, or its streams ended."""

    var kind: Int
    var args: List[String]
    """For `OPEN`, the tool's arguments."""
    var escape: Optional[UInt8]
    """For `OPEN`, the escape byte of a session that activates Serial over LAN."""
    var password: String
    """For `OPEN`, the password the invocation hands to the environment."""
    var command: String
    """For `ASK`, the command."""

    def __init__(
        out self,
        kind: Int,
        args: List[String],
        escape: Optional[UInt8],
        password: String,
        command: String,
    ):
        self.kind = kind
        self.args = args.copy()
        self.escape = escape
        self.password = password.copy()
        self.command = command.copy()

    @staticmethod
    def open(args: List[String], escape: Optional[UInt8], password: String) -> Self:
        return Self(Self.OPEN, args, escape, password, String())

    @staticmethod
    def ask(command: String) -> Self:
        return Self(Self.ASK, List[String](), Optional[UInt8](), String(), command)

    @staticmethod
    def closed() -> Self:
        return Self(Self.CLOSED, List[String](), Optional[UInt8](), String(), String())

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.ASK:
            return self.command == other.command
        if self.kind == Self.OPEN:
            return self.args == other.args and self.escape == other.escape and self.password == other.password
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.OPEN:
            writer.write("Open { args: ", len(self.args), " args, escape: ")
            if self.escape:
                writer.write("Some(", Int(self.escape.value()), ")")
            else:
                writer.write("None")
            writer.write(" }")
        elif self.kind == Self.ASK:
            writer.write("Ask(", self.command, ")")
        else:
            writer.write("Closed")


struct Answer(Copyable, Movable):
    """What a scripted session gives for one command: a text, or an error that ends the program at that command."""

    var failed: Bool
    var text: String
    var error: ShellError

    def __init__(out self, failed: Bool, text: String, error: ShellError):
        self.failed = failed
        self.text = text.copy()
        self.error = error.copy()

    @staticmethod
    def said(text: String) -> Self:
        """The answer `text`."""
        return Self(False, text, ShellError.start())

    @staticmethod
    def error_of(error: ShellError) -> Self:
        """The error `error`, which ends the program at that command."""
        return Self(True, String(), error)


def one(a: String) -> List[String]:
    """The list of the one text `a`."""
    var out = List[String]()
    out.append(a)
    return out^


def two(a: String, b: String) -> List[String]:
    """The list of the texts `a` and `b`."""
    var out = one(a)
    out.append(b)
    return out^


def three(a: String, b: String, c: String) -> List[String]:
    """The list of the texts `a`, `b` and `c`."""
    var out = two(a, b)
    out.append(c)
    return out^


def four(a: String, b: String, c: String, d: String) -> List[String]:
    """The list of the texts `a`, `b`, `c` and `d`."""
    var out = three(a, b, c)
    out.append(d)
    return out^


struct _HoldCell(Movable):
    var entered: Bool
    var released: Bool

    def __init__(out self):
        self.entered = False
        self.released = False


struct Held(Copyable, Movable):
    """Holds an open of a held session until released: `entered` says the open has begun, and the open returns once `release` was
    called."""

    var _cell: ArcPointer[_HoldCell]

    def __init__(out self):
        self._cell = ArcPointer[_HoldCell](_HoldCell())

    def entered(self) -> Bool:
        """Whether the held open has begun."""
        return self._cell[].entered

    def release(self):
        """Lets the held open return."""
        self._cell[].released = True

    def released(self) -> Bool:
        """Whether `release` was called."""
        return self._cell[].released


struct _Port(Movable):
    """The tool's side and the test's side of a scripted serial port."""

    var said: List[List[UInt8]]
    """What the host said and the tool has not printed."""
    var typed: List[List[UInt8]]
    """What was written to the tool's standard input and the test has not taken."""
    var capacity: Int
    var saying_closed: Bool
    """The host's side ended (`exit`, or the activation's `end`): what was said is printed, then the end of the stream."""
    var typing_closed: Bool
    """The test dropped its end of what is typed: a write fails as a write to a closed pipe does."""
    var stderr: String

    def __init__(out self, capacity: Int):
        self.said = List[List[UInt8]]()
        self.typed = List[List[UInt8]]()
        self.capacity = capacity
        self.saying_closed = False
        self.typing_closed = False
        self.stderr = String()


struct SolHost(Copyable, Movable):
    """The test's end of a scripted serial port: the host's side of a session scripted with `Scripted.sol_session` once it is
    activated."""

    var _port: ArcPointer[_Port]

    def __init__(out self, port: ArcPointer[_Port]):
        self._port = port

    def say(self, bytes: Span[UInt8, _]) -> Bool:
        """The host says `bytes`: the tool prints them. False when the tool has not yet printed what the host said before (the
        queue holds its capacity), and nothing is taken; nothing happens once the streams ended (True)."""
        if self._port[].saying_closed:
            return True
        if len(self._port[].said) >= self._port[].capacity:
            return False
        var message = List[UInt8]()
        for i in range(len(bytes)):
            message.append(bytes[i])
        self._port[].said.append(message^)
        return True

    def exit(self, stderr: String):
        """The tool ends on its own, having written `stderr` to its standard error."""
        self._port[].stderr = stderr.copy()
        self._port[].saying_closed = True

    def take_typed(self) -> Optional[List[UInt8]]:
        """The oldest write to the tool's standard input the test has not taken, in the write it came in."""
        if len(self._port[].typed) == 0:
            return Optional[List[UInt8]]()
        return Optional[List[UInt8]](self._port[].typed.pop(0))

    def typed_count(self) -> Int:
        """How many writes wait to be taken."""
        return len(self._port[].typed)

    def close_typed(self):
        """The test drops its end of what is typed: the next write to the tool's standard input fails."""
        self._port[].typing_closed = True


struct _Script(Copyable, Movable):
    """The next session: refused, answering its commands in turn, or an activation's streams."""

    comptime REFUSE = 0
    comptime ANSWER = 1
    comptime ACTIVATE = 2

    var kind: Int
    var refusal: ShellError
    var answers: List[Answer]
    var hold: Optional[Held]
    var port: Optional[ArcPointer[_Port]]

    def __init__(
        out self,
        kind: Int,
        refusal: ShellError,
        var answers: List[Answer],
        hold: Optional[Held],
        port: Optional[ArcPointer[_Port]],
    ):
        self.kind = kind
        self.refusal = refusal.copy()
        self.answers = answers^
        self.hold = hold.copy()
        self.port = port


struct _State(Movable):
    var scripts: List[_Script]
    var seen: List[Seen]

    def __init__(out self):
        self.scripts = List[_Script]()
        self.seen = List[Seen]()


struct ScriptedShell(Movable, Shell):
    """An open session of the double."""

    var _state: ArcPointer[_State]
    var _answers: List[Answer]
    var _closed: Bool

    def __init__(out self, state: ArcPointer[_State], var answers: List[Answer]):
        self._state = state
        self._answers = answers^
        self._closed = False

    def ask(mut self, command: String) raises ShellError -> String:
        self._state[].seen.append(Seen.ask(command))
        if len(self._answers) == 0:
            raise ShellError.ended(ToolText(String()))
        var answer = self._answers.pop(0)
        if answer.failed:
            raise answer.error.copy()
        return answer.text.copy()

    def close(mut self):
        if not self._closed:
            self._closed = True
            self._state[].seen.append(Seen.closed())

    def __deinit__(deinit self):
        self.close()


struct ScriptedActivation(Activation, Movable):
    """The streams of an activation of the double."""

    var _state: ArcPointer[_State]
    var _port: ArcPointer[_Port]
    var _ended: Bool
    var _rest: List[UInt8]
    """What is left of the message being printed."""

    def __init__(out self, state: ArcPointer[_State], port: ArcPointer[_Port]):
        self._state = state
        self._port = port
        self._ended = False
        self._rest = List[UInt8]()

    def write_some(mut self, data: Span[UInt8, _]) raises DeviceError -> Int:
        if self._ended or self._port[].typing_closed:
            raise DeviceError("broken pipe")
        if len(self._port[].typed) >= self._port[].capacity:
            return 0
        var message = List[UInt8]()
        for i in range(len(data)):
            message.append(data[i])
        self._port[].typed.append(message^)
        return len(data)

    def read_some(mut self, mut dst: List[UInt8], max: Int) raises DeviceError -> Int:
        if max < 1:
            raise DeviceError("a read must ask for at least one byte")
        if len(self._rest) == 0:
            if len(self._port[].said) > 0:
                self._rest = self._port[].said.pop(0)
            elif self._port[].saying_closed or self._ended:
                return 0
            else:
                return NOTHING_YET
        var taken = min(len(self._rest), max)
        for i in range(taken):
            dst.append(self._rest[i])
        var rest = List[UInt8]()
        for i in range(taken, len(self._rest)):
            rest.append(self._rest[i])
        self._rest = rest^
        return taken

    def end(mut self) -> ToolText:
        if not self._ended:
            self._ended = True
            self._port[].saying_closed = True
            self._state[].seen.append(Seen.closed())
        return ToolText(self._port[].stderr)


struct Scripted(Copyable, Movable, Tool):
    """The double. Clones share their scripts and what was seen."""

    comptime ShellT = ScriptedShell
    comptime ActivationT = ScriptedActivation

    var _state: ArcPointer[_State]

    def __init__(out self):
        """A double with nothing scripted: every session is refused as a tool that cannot start."""
        self._state = ArcPointer[_State](_State())

    def session(self, answers: List[String]):
        """The next session opens and answers each command with the next of `answers`; past them, the program ends with nothing
        on its standard error."""
        self._push(_Script(_Script.ANSWER, ShellError.start(), _texts(answers), Optional[Held](), Optional[ArcPointer[_Port]]()))

    def session_with(self, var answers: List[Answer]):
        """The next session opens and gives each of `answers` in turn, an error among them ending the program at that command."""
        self._push(_Script(_Script.ANSWER, ShellError.start(), answers^, Optional[Held](), Optional[ArcPointer[_Port]]()))

    def sol_session(self, answers: List[String], capacity: Int = 1) -> SolHost:
        """As `session` for the checks, and then the next activation: the host's end of its streams is answered. Each queue
        holds `capacity` messages (1, as each Rust channel does)."""
        self.session(answers)
        var port = ArcPointer[_Port](_Port(max(capacity, 1)))
        self._push(
            _Script(
                _Script.ACTIVATE, ShellError.start(), List[Answer](), Optional[Held](), Optional[ArcPointer[_Port]](port)
            )
        )
        return SolHost(port)

    def held_session(self, answers: List[String]) -> Held:
        """As `session`, and its open waits until released."""
        var held = Held()
        self._push(
            _Script(
                _Script.ANSWER,
                ShellError.start(),
                _texts(answers),
                Optional[Held](held.copy()),
                Optional[ArcPointer[_Port]](),
            )
        )
        return held^

    def refuse(self, why: ShellError):
        """The next session is refused with `why`."""
        self._push(_Script(_Script.REFUSE, why, List[Answer](), Optional[Held](), Optional[ArcPointer[_Port]]()))

    def end_at_start(self, stderr: String):
        """The next session ends at its start, the program having written `stderr`."""
        self.refuse(ShellError.ended(ToolText(stderr)))

    def seen(self) -> List[Seen]:
        """Everything asked so far, in order."""
        return self._state[].seen.copy()

    def unused(self) -> Int:
        """How many scripts are still unused."""
        return len(self._state[].scripts)

    def _push(self, var script: _Script):
        self._state[].scripts.append(script^)

    def _next(self, invocation: Invocation) -> Optional[_Script]:
        """Records the open of `invocation` and takes the next script."""
        self._state[].seen.append(Seen.open(invocation.args(), invocation.escape(), invocation.password()))
        if len(self._state[].scripts) == 0:
            return Optional[_Script]()
        return Optional[_Script](self._state[].scripts.pop(0))

    def open(self, invocation: Invocation) raises ShellError -> ScriptedShell:
        var next = self._next(invocation)
        if not next:
            raise ShellError.start()
        var script = next.take()
        if script.kind == _Script.REFUSE:
            raise script.refusal.copy()
        if script.kind != _Script.ANSWER:
            raise ShellError.start()
        if script.hold:
            var held = script.hold.take()
            held._cell[].entered = True
            while not held._cell[].released:
                yield_now()
        return ScriptedShell(self._state, script.answers.copy())

    def activate(self, invocation: Invocation) raises ShellError -> ScriptedActivation:
        var next = self._next(invocation)
        if not next:
            raise ShellError.start()
        var script = next.take()
        if script.kind != _Script.ACTIVATE or not script.port:
            raise ShellError.start()
        return ScriptedActivation(self._state, script.port.value())


def _texts(answers: List[String]) -> List[Answer]:
    var out = List[Answer]()
    for i in range(len(answers)):
        out.append(Answer.said(answers[i]))
    return out^
