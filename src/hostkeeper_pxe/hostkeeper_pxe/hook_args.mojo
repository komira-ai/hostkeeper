# =============================================================================
# hook_args.mojo -- the command line of an update-hook step: `Invocation::parse` and `ArgsError` of
# crates/hostkeeper-hook/src/step.rs, which `pxe update-hook` reads with (crates/hostkeeper-pxe/src/cli.rs).
# =============================================================================
#
# The grammar is `<step> [<staged release>] --params <file>`: the first argument is the step's word, which is any of the
# eight (`prepare`, `cutover`, `verify`, `rollback`, `cleanup`, `uninstall`, `drain`, `resume`); `--params` takes the next
# argument; `prepare`, and only `prepare`, takes one positional argument, the staged release directory; any other argument
# is refused, and `prepare` without its directory is too.
#
# Deviations from the Rust: komira's `Step.parse` knows the five steps of an update only, so the eight words are mapped
# here (`step_named`); `Invocation` is hostkeeper_steps' struct (komira's hostkeeper_hook has none), whose `parse` this is;
# an argument is text (the Rust takes `OsString`s and writes an unreadable one lossily, which a Mojo argument never is).
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_hook import Step
from hostkeeper_steps.launcher import Invocation


struct ArgsError(Copyable, Equatable, Movable, Writable):
    """Why a hook's command line was refused. It writes the Rust `Display`."""

    comptime MISSING_STEP: Int = 0
    """No argument at all."""
    comptime UNKNOWN_STEP: Int = 1
    """The first argument is not a step's word; `word` holds it."""
    comptime MISSING_ARTIFACT: Int = 2
    """`prepare` without the staged release directory."""
    comptime UNEXPECTED: Int = 3
    """An argument the step does not take; `word` holds it."""
    comptime MISSING_PARAMS_FILE: Int = 4
    """`--params` as the last argument."""
    comptime DUPLICATE_PARAMS: Int = 5
    """`--params` twice."""
    var kind: Int
    var word: String
    """`UNKNOWN_STEP`: the word; `UNEXPECTED`: the argument; empty otherwise."""

    def __init__(out self, kind: Int, word: String):
        self.kind = kind
        self.word = word.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.word == other.word

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MISSING_STEP:
            writer.write("no step given")
        elif self.kind == Self.UNKNOWN_STEP:
            writer.write("unknown step ", debug_str(self.word))
        elif self.kind == Self.MISSING_ARTIFACT:
            writer.write("prepare needs the staged release directory")
        elif self.kind == Self.UNEXPECTED:
            writer.write("unexpected argument ", debug_str(self.word))
        elif self.kind == Self.MISSING_PARAMS_FILE:
            writer.write("--params needs a file")
        else:
            writer.write("--params given twice")


def step_named(word: String) raises ArgsError -> Step:
    """The step whose word is `word`, exactly: any of the eight (`Step::from_str`)."""
    var steps = Step.all()
    steps.append(Step.UNINSTALL)
    steps.append(Step.DRAIN)
    steps.append(Step.RESUME)
    for step in steps:
        if step.name() == word:
            return step
    raise ArgsError(ArgsError.UNKNOWN_STEP, word)


def parse_invocation(args: List[String]) raises ArgsError -> Invocation:
    """Parses the arguments that follow the hook's command (`update-hook`), the step first."""
    if len(args) == 0:
        raise ArgsError(ArgsError.MISSING_STEP, String())
    var step = step_named(args[0])
    var artifact = Optional[String]()
    var params = Optional[String]()
    var at = 1
    while at < len(args):
        var arg = args[at].copy()
        at += 1
        if arg == "--params":
            if at >= len(args):
                raise ArgsError(ArgsError.MISSING_PARAMS_FILE, String())
            var file = args[at].copy()
            at += 1
            if params:
                raise ArgsError(ArgsError.DUPLICATE_PARAMS, String())
            params = Optional[String](file^)
        elif step == Step.PREPARE and not artifact:
            artifact = Optional[String](arg^)
        else:
            raise ArgsError(ArgsError.UNEXPECTED, arg)
    if step == Step.PREPARE and not artifact:
        raise ArgsError(ArgsError.MISSING_ARTIFACT, String())
    return Invocation(step, artifact^, params^)
