# =============================================================================
# say.mojo -- where the Mac's start says what it did.
# =============================================================================
#
# The `say: &dyn Fn(&str)` of crates/hostkeeper-daemon/src/{auto_install,keep_awake,update_account_make}.rs and the
# `eprintln!("hostkeeper daemon: {line}")` of their `at_host_start`: a line of text, said once.
#
# Deviations from the Rust: a closure is the trait `Say`, of a handle; `StderrSay` is the closure of the `at_host_start`s, and
# `KeptSay` is the closure the tests give, which keeps each line.
# =============================================================================

from std.io.file_descriptor import FileDescriptor
from std.memory import ArcPointer

from sync import SpinMutex


trait Say(Copyable, Deinitable, Movable):
    """Takes the lines a start says. A handle: its copies say to one place."""

    def say(self, line: String):
        """Says one line."""
        ...


struct StderrSay(Say, Copyable, Movable):
    """Says each line on standard error as `hostkeeper daemon: <line>`."""

    def __init__(out self):
        pass

    def say(self, line: String):
        print("hostkeeper daemon: " + line, file=FileDescriptor(2))


struct _Kept(Movable):
    var lock: SpinMutex
    var lines: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.lines = List[String]()


struct KeptSay(Say, Copyable, Movable):
    """Keeps each line it is given, for a test to read back."""

    var _state: ArcPointer[_Kept]

    def __init__(out self):
        self._state = ArcPointer[_Kept](_Kept())

    def say(self, line: String):
        self._state[].lock.lock()
        self._state[].lines.append(line.copy())
        self._state[].lock.unlock()

    def lines(self) -> List[String]:
        """The lines said so far, in order."""
        self._state[].lock.lock()
        var out = self._state[].lines.copy()
        self._state[].lock.unlock()
        return out^
