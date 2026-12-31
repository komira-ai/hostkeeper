# =============================================================================
# cli_kit.mojo -- the kit of the tests of the command line: a command line run through `run` over a serve that records the flags
# it is given (or refuses, or must not be reached) and a hook host whose `systemctl` answers from a queue.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-pxe/src/cli_tests.rs (`run_with`, `unreached_serve`, `run_step`). Where this
# differs from the Rust: the serve doubles are handles, as `hook_kit`'s are (copies share what they record); a serve that must
# not be reached refuses with `serve is not reached`, which a test sees as an exit status of 1 where the Rust panics; the exit
# status, the output and the errors of a run are one `Ran`; the arguments do not hold the program's name.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_pxe.cli import Serve, run
from hostkeeper_pxe.hook_host import BootFetch, Host
from hostkeeper_pxe.hook_kit import FakeSystemctl, Unreached
from hostkeeper_pxe.hook_systemctl import Systemctl
from hostkeeper_pxe.serve_flags import ServeFlags
from hostkeeper_pxe.serve_text import Why


struct Ran(Copyable, Movable, Writable):
    """What a command line ended as: the exit status, standard output and standard error."""

    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, out_text: String, err_text: String):
        self.status = status
        self.out = out_text.copy()
        self.err = err_text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Ran { status: ", self.status, ", out: ", self.out, ", err: ", self.err, " }")


struct _Seen(Movable):
    var flags: List[ServeFlags]
    var calls: Int

    def __init__(out self):
        self.flags = List[ServeFlags]()
        self.calls = 0


struct Recording(Serve, Copyable, Movable):
    """A serve that records the flags it is given, and ends as it was made to: well, or with a refusal."""

    var _seen: ArcPointer[_Seen]
    var _refuse: Optional[String]

    def __init__(out self):
        """A serve that stops well."""
        self._seen = ArcPointer[_Seen](_Seen())
        self._refuse = None

    @staticmethod
    def refusing(text: String) -> Self:
        """A serve that records its flags and refuses with `text`."""
        var serve = Self()
        serve._refuse = Optional[String](text.copy())
        return serve^

    @staticmethod
    def unreached() -> Self:
        """A serve that refuses with `serve is not reached`, for a test in which it must not be called."""
        return Self.refusing("serve is not reached")

    def serve(self, flags: ServeFlags) raises Why:
        self._seen[].calls += 1
        self._seen[].flags.append(flags.copy())
        if self._refuse:
            raise Why(self._refuse.value())

    def calls(self) -> Int:
        """How many times the serve was run."""
        return self._seen[].calls

    def flags(self, index: Int) -> ServeFlags:
        """The flags of the run `index`."""
        return self._seen[].flags[index].copy()


def run_with[V: Serve, S: Systemctl, F: BootFetch](args: List[String], serve: V, host: Host[S, F]) -> Ran:
    """Runs the command line `args` (after the program name) through `serve` and the hook `host`."""
    var out = String()
    var err = String()
    var status = run(args, serve, host, out, err)
    return Ran(status, out, err)


def run_step(args: List[String], owner: UInt32, codes: List[Int]) -> Ran:
    """Runs `args` where `serve` is not reached and a step uses the fake `systemctl` of `codes`."""
    var host = Host[FakeSystemctl, Unreached](owner, FakeSystemctl.answering(codes), Unreached())
    return run_with(args, Recording.unreached(), host)


def host_of(owner: UInt32) -> Host[FakeSystemctl, Unreached]:
    """A hook host of `owner` whose `systemctl` answers 0 and whose fetch is not reached."""
    return Host[FakeSystemctl, Unreached](owner, FakeSystemctl(), Unreached())
