# =============================================================================
# fakes_exec.mojo -- an `Exec` that answers from a script and records each call.
# =============================================================================
#
# The fake of the `Script` of crates/xtask/src/coordinator_update/tests_engine.rs:
# it answers from a queue, records each call (the program and its arguments),
# and reads the request body file named by `--data-binary @<dir>/engine-request.json`
# at the moment of the call, because the engine removes it after. Its state is
# shared (`ArcPointer`), so the copies held by a `CurlEngine` and a `CurlProbe`
# and the test see one record. Nothing is started.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_update.engine import REQUEST_BODY
from hostkeeper_coordinator_update.files import meta, read_bytes
from hostkeeper_coordinator_update.ports import Exec, Ran


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


struct FakeReply(Copyable, Movable):
    """One scripted answer of the fake: a run that ended, or a program that
    could not be started."""

    var cannot_start: Bool
    """Whether the program could not be started (`why` is the error)."""
    var why: String
    """The error text of a program that could not be started."""
    var ran: Ran
    """How a program that ran ended."""

    def __init__(out self, cannot_start: Bool, why: String, ran: Ran):
        self.cannot_start = cannot_start
        self.why = why.copy()
        self.ran = ran.copy()

    @staticmethod
    def ended(success: Bool, stdout: List[UInt8], stderr: List[UInt8]) -> FakeReply:
        """A run that ended as `success` says and printed `stdout` and `stderr`."""
        return FakeReply(False, "", Ran(success, stdout.copy(), stderr.copy()))

    @staticmethod
    def says_bytes(status: Int, body: List[UInt8]) -> FakeReply:
        """A curl run that printed `body` and the status line `--write-out`
        adds."""
        var out = body.copy()
        var tail = String("\n" + String(status))
        out.extend(Span(tail.as_bytes()))
        return FakeReply.ended(True, out, List[UInt8]())

    @staticmethod
    def says(status: Int, body: String) -> FakeReply:
        """`says_bytes` with a text body."""
        return FakeReply.says_bytes(status, bytes_of(body))

    @staticmethod
    def cannot(why: String) -> FakeReply:
        """A program that could not be started, for the reason `why`."""
        return FakeReply(True, why, Ran(False, List[UInt8](), List[UInt8]()))


struct _ExecState(Movable):
    var replies: List[FakeReply]
    var next: Int
    var calls: List[List[String]]
    var bodies: List[String]
    var modes: List[Int]

    def __init__(out self, var replies: List[FakeReply]):
        self.replies = replies^
        self.next = 0
        self.calls = List[List[String]]()
        self.bodies = List[String]()
        self.modes = List[Int]()


struct FakeExec(Copyable, Exec, Movable):
    """An `Exec` that answers from a queue and records each call, reading the
    request body file at the moment of the call."""

    var state: ArcPointer[_ExecState]
    """The script and the record, shared by every copy."""

    def __init__(out self, var state: ArcPointer[_ExecState]):
        self.state = state^

    @staticmethod
    def answering(var replies: List[FakeReply]) -> FakeExec:
        """A fake that answers `replies` in order; a call past them cannot be
        started (`not scripted`)."""
        return FakeExec(ArcPointer[_ExecState](_ExecState(replies^)))

    def spawn(mut self, program: String, args: List[String]) raises -> Ran:
        var call = List[String]()
        call.append(program)
        call.extend(args.copy())
        var body = String()
        var mode = -1
        for i in range(len(args)):
            if args[i] != "--data-binary" or i + 1 >= len(args):
                continue
            var arg = args[i + 1]
            if arg.startswith("@") and arg.endswith(REQUEST_BODY):
                var path = String(arg[byte=1:])
                try:
                    mode = meta(path).permissions() & 0o777
                    var raw = read_bytes(path)
                    body = String(from_utf8_lossy=Span(raw))
                except e:
                    raise Error(String(e))
            break
        self.state[].calls.append(call^)
        self.state[].bodies.append(body^)
        self.state[].modes.append(mode)
        if self.state[].next >= len(self.state[].replies):
            raise Error("not scripted")
        var reply = self.state[].replies[self.state[].next].copy()
        self.state[].next += 1
        if reply.cannot_start:
            raise Error(reply.why)
        return reply.ran.copy()

    def calls(self) -> List[List[String]]:
        """Each call so far: the program, then its arguments."""
        return self.state[].calls.copy()

    def bodies(self) -> List[String]:
        """For each call, the content of its `engine-request.json` body file
        as it was during the call; empty for a call that named none."""
        return self.state[].bodies.copy()

    def body_modes(self) -> List[Int]:
        """For each call, the permission bits of its body file during the
        call; -1 for a call that named none."""
        return self.state[].modes.copy()
