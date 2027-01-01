# =============================================================================
# testing_xcode.mojo -- the harness of the `xcode` kind's tests: scripted programs that can make files, archives with their SHA-256, version lists.
# =============================================================================
#
# `FakePrograms` answers each program's calls from a queue (a call with none left is a spawn failure) and records every call; an answer
# may make files below the call's working directory, as `xip --expand` makes the app. `archive_of` gives an entry for some bytes, with the
# SHA-256 of those bytes; `version_plist` is the text of an app's `Contents/version.plist`.
#
# Deviations from the Rust: the Rust's `FakePrograms` and `FakeStore` (xcode/fakes.rs) are these and `xcode_store.FakeStore`.
# Not ported: nothing of the file.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from crypto import Sha256, hex_lower_array_32
from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_steps._sys import join, mkdir_p, write_atomic

from hostkeeper_daemon_maintenance.testing_look import put
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput
from hostkeeper_daemon_maintenance.xcode_programs import Programs
from hostkeeper_daemon_maintenance.xcode_signature import APPLE_ROOT_CA_SHA256

comptime APPLE_REPORT_TEXT = (
    'Package "Xcode.xip":\n   Status: signed Apple Software\n   Certificate Chain:\n    1. Software Signing\n       SHA256 Fingerprint:\n           D8 4D\n    2. Apple Root CA\n       SHA256 Fingerprint:\n           B0 B1 73 0E CB C7 FF 45 05 14 2C 49 F1 29 5E 6E\n           DA 6B CA ED 7E 2C 68 C5 BE 91 B5 A1 10 01 F0 24\n'
)


def apple_report() -> String:
    """The report of `pkgutil --check-signature` for an archive Apple signed."""
    return String(APPLE_REPORT_TEXT)


def version_plist(version: String, build: String) -> String:
    """The text of an app's `Contents/version.plist` naming `version` and `build`."""
    return String(
        '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>',
        "<key>CFBundleShortVersionString</key><string>",
        version,
        "</string><key>ProductBuildVersion</key><string>",
        build,
        "</string></dict></plist>\n",
    )


def bytes_text(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def sha256_of(data: List[UInt8]) -> String:
    """The lower-case hex SHA-256 of `data`."""
    var hasher = Sha256()
    hasher.update(Span(data))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return hex_lower_array_32(digest)


def entry_of(data: List[UInt8], version: String, build: String) -> XcodeEntry:
    """The order's entry for an archive holding `data`: its size and SHA-256."""
    return XcodeEntry(version, build, UInt64(len(data)), sha256_of(data))


def chunks_of(data: List[UInt8], size: Int) -> List[List[UInt8]]:
    """`data` cut into chunks of `size` bytes (the last may be shorter)."""
    var out = List[List[UInt8]]()
    var at = 0
    while at < len(data):
        var chunk = List[UInt8]()
        for i in range(at, min(at + size, len(data))):
            chunk.append(data[i])
        out.append(chunk^)
        at += size
    return out^


struct ProgramCall(Copyable, Equatable, Movable):
    """One call of a `FakePrograms`."""

    var program: String
    var args: List[String]
    var cwd: String
    var secs: UInt64

    def __init__(out self, program: String, var args: List[String], cwd: String, secs: UInt64):
        self.program = program.copy()
        self.args = args^
        self.cwd = cwd.copy()
        self.secs = secs

    def __eq__(self, other: Self) -> Bool:
        return (
            self.program == other.program
            and self.args == other.args
            and self.cwd == other.cwd
            and self.secs == other.secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Answer(Copyable, Movable):
    var program: String
    var output: Optional[ToolOutput]
    var failure: Optional[ToolFailure]
    var paths: List[String]
    var texts: List[String]

    def __init__(out self, program: String):
        self.program = program.copy()
        self.output = None
        self.failure = None
        self.paths = List[String]()
        self.texts = List[String]()


struct _State(Movable):
    var lock: SpinMutex
    var answers: List[_Answer]
    var calls: List[ProgramCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.answers = List[_Answer]()
        self.calls = List[ProgramCall]()


struct FakePrograms(Programs, Copyable, Movable):
    """Programs that answer from a queue per program and record each call. A handle: copies share the queue and the record."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        self._state = ArcPointer[_State](_State())

    def _push(self, var answer: _Answer):
        self._state[].lock.lock()
        self._state[].answers.append(answer^)
        self._state[].lock.unlock()

    def then(self, program: String, code: Int, stdout: String, stderr: String):
        """The next call of `program` exits `code`."""
        var answer = _Answer(program)
        answer.output = Optional[ToolOutput](ToolOutput(Optional[Int](code), bytes_text(stdout), bytes_text(stderr)))
        self._push(answer^)

    def then_making(self, program: String, stdout: String, var paths: List[String], var texts: List[String]):
        """The next call of `program` exits 0, after making the files `paths` (below its working directory) with `texts`."""
        var answer = _Answer(program)
        answer.output = Optional[ToolOutput](ToolOutput(Optional[Int](0), bytes_text(stdout), List[UInt8]()))
        answer.paths = paths^
        answer.texts = texts^
        self._push(answer^)

    def then_failure(self, program: String, var failure: ToolFailure):
        """The next call of `program` fails to run, as `failure` says."""
        var answer = _Answer(program)
        answer.failure = Optional[ToolFailure](failure^)
        self._push(answer^)

    def then_signaled(self, program: String):
        """The next call of `program` is ended by a signal."""
        var answer = _Answer(program)
        answer.output = Optional[ToolOutput](ToolOutput(Optional[Int](), List[UInt8](), List[UInt8]()))
        self._push(answer^)

    def calls(self) -> List[ProgramCall]:
        """Every call, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(
        self, program: String, args: List[String], cwd: String, deadline_secs: UInt64
    ) raises ToolFailure -> ToolOutput:
        self._state[].lock.lock()
        self._state[].calls.append(ProgramCall(program, args.copy(), cwd, deadline_secs))
        var found = Optional[_Answer]()
        for i in range(len(self._state[].answers)):
            if self._state[].answers[i].program == program:
                found = Optional[_Answer](self._state[].answers.pop(i))
                break
        self._state[].lock.unlock()
        if not found:
            raise ToolFailure.spawn("the fake has no answer")
        var answer = found.take()
        if answer.failure:
            raise answer.failure.take()
        for i in range(len(answer.paths)):
            var full = join(cwd, answer.paths[i])
            var cut = full.rfind("/").or_else(-1)
            try:
                mkdir_p(String(full[byte=0:cut]))
                write_atomic(String(full[byte=0:cut]), String(full[byte = cut + 1 :]), answer.texts[i].as_bytes())
            except e:
                raise ToolFailure.spawn(String(e))
        return answer.output.take()
