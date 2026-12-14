# =============================================================================
# hello/fakes.mojo -- the hook on fake ports, for the tests: the units as files
# in a world directory, a server that answers from that world, the conformance
# harness's kill points, and a record directory that passes for root's.
# =============================================================================
#
# What the harness of `hostkeeper_hook.conformance` drives: `HelloRunner` runs
# the hook in the test's own process (it spawns nothing), on `FakeUnits`,
# `FakeServer` and `HarnessGate`; `HelloFake` is the service the harness
# changes and the faults it injects. The tests of the steps use the same
# fakes.
#
# The world: `<world>/units/<unit>` exists while that unit runs:
# `hello@<slot>.service` for systemd, `hello.<slot>` for launchd. A fault is the file `<faults>/<step>` and holds one word, read by
# the step of that name:
#
#   fail                `systemctl start` exits 1; `GET /readyz` answers 503
#   defer               nothing answers on the port
#   stop=<n>            `systemctl stop` exits <n>
#   unrunnable          no unit command can be run
#   status=<n>          `GET /readyz` answers <n>
#   version-status=<n>  `GET /version` answers <n>
#   runs=<version>      `GET /version` answers <version>
# =============================================================================

from std.os import listdir, makedirs, remove
from std.os.path import exists, isdir

from hostkeeper_hook import DirStat, OsError, Params, Scalar, StatFn, Step
from hostkeeper_hook.conformance import (
    COUNT_FILE,
    GATE_DIR_VAR,
    KILL_AT_VAR,
    TARGET_VERSION,
    FakeService,
    Fault,
    HookRunner,
    Sandbox,
    StepRun,
)

from hello.cli import HOOK_WORD
from hello.hook import Hook, KillPoints
from hello.ports import Answer, Probe, Runner

comptime PROGRAM = "hello"
"""The `executable` of the `HookCommand` that `HelloRunner` runs."""

comptime WORLD_VAR = "HELLO_WORLD"
"""The variable that names the world directory to the fakes."""

comptime FAULTS_VAR = "HELLO_FAULTS"
"""The variable that names the directory of the faults."""

comptime PORT = 9310
"""The port the fake params give the hook (nothing listens on it)."""


def env_get(env: List[String], name: String) -> Optional[String]:
    """The value of `name` in `KEY=VALUE` entries."""
    var prefix = name + "="
    for i in range(len(env)):
        if env[i].startswith(prefix):
            return Optional[String](String(env[i][byte = prefix.byte_length() :]))
    return None


def read_word(path: String) -> String:
    """The text of the file at `path` without its surrounding blanks; empty
    when there is no such file."""
    if not exists(path):
        return String()
    try:
        with open(path, "r") as f:
            return String(f.read().strip())
    except:
        return String()


def write_text(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _number_after(word: String, prefix: String) -> Optional[Int]:
    if not word.startswith(prefix):
        return None
    try:
        return Optional[Int](Int(atol(String(word[byte = prefix.byte_length() :]))))
    except:
        return None


def running(world: String) raises -> List[String]:
    """The units that run in `world`, sorted."""
    var dir = world + "/units"
    var out = List[String]()
    if not isdir(dir):
        return out^
    var names = listdir(dir)
    for i in range(len(names)):
        out.append(names[i])
    sort(out)
    return out^


struct FakeUnits(Movable, Runner):
    """`Runner` over the world's units: the commands `systemctl` and
    `launchctl` are given, played on files. `ran` keeps every command line."""

    var root: String
    """The world directory."""
    var fault: String
    var ran: List[String]

    def __init__(out self, var root: String, var fault: String):
        self.root = root^
        self.fault = fault^
        self.ran = List[String]()

    def run(mut self, argv: List[String]) raises -> Int:
        var shown = String()
        for i in range(len(argv)):
            if i > 0:
                shown += " "
            shown += argv[i]
        self.ran.append(shown)
        if self.fault == "unrunnable":
            raise Error("No such file or directory (os error 2)")
        var unit = argv[len(argv) - 1]
        if unit.startswith("system/"):
            var bare = String(unit[byte=7:])
            unit = bare^
        var path = self.root + "/units/" + unit
        var verb = argv[1]
        if verb == "start" or verb == "kickstart":
            if self.fault == "fail":
                return 1
            makedirs(self.root + "/units", exist_ok=True)
            write_text(path, "running")
            return 0
        if exists(path):
            remove(path)
        var code = _number_after(self.fault, "stop=")
        return code.or_else(0)


struct FakeServer(Movable, Probe):
    """`Probe` of the world: the server answers while a unit runs."""

    var root: String
    """The world directory."""
    var fault: String

    def __init__(out self, var root: String, var fault: String):
        self.root = root^
        self.fault = fault^

    def get(mut self, port: Int, path: String) raises -> Answer:
        var address = "127.0.0.1:" + String(port)
        if self.fault == "defer" or len(running(self.root)) == 0:
            raise Error(
                "cannot connect to " + address + ": Connection refused (os error 111)"
            )
        if path == "/readyz":
            if self.fault == "fail":
                return Answer(503, "not ready\n")
            var status = _number_after(self.fault, "status=")
            return Answer(status.or_else(200), "ready\n")
        var status = _number_after(self.fault, "version-status=")
        var runs = String(TARGET_VERSION)
        if self.fault.startswith("runs="):
            runs = String(self.fault[byte=5:])
        return Answer(status.or_else(200), runs + "\n")


struct HarnessGate(KillPoints, Movable):
    """The harness's kill points: each point adds one byte to
    `<dir>/gate-count`, and the step stops at the point whose byte makes the
    count `kill_at`. No directory: no point is counted and none stops."""

    var dir: Optional[String]
    var kill_at: Int

    def __init__(out self, var dir: Optional[String], kill_at: Int):
        self.dir = dir^
        self.kill_at = kill_at

    @staticmethod
    def from_env(env: List[String]) -> HarnessGate:
        var at = 0
        var kill_at = env_get(env, String(KILL_AT_VAR))
        if kill_at:
            try:
                at = Int(atol(kill_at.value()))
            except:
                at = 0
        return HarnessGate(env_get(env, String(GATE_DIR_VAR)), at)

    def stop_here(mut self) -> Bool:
        if not self.dir:
            return False
        var path = self.dir.value() + "/" + String(COUNT_FILE)
        var count: Int
        try:
            with open(path, "a") as f:
                f.write(".")
            with open(path, "r") as f:
                count = len(f.read_bytes())
        except:
            return False
        return count == self.kill_at


struct AsRoot(Movable, StatFn):
    """`StatFn` that sees every folder as root's own, mode 0700: the record
    directory of a test passes the checks the machine's root-owned one
    does."""

    def __init__(out self):
        pass

    def stat(mut self, path: String, fd: Int32) raises OsError -> DirStat:
        return DirStat(False, True, 0, 0, 0o700)


def run_in_process(args: List[String], env: List[String]) -> StepRun:
    """Runs the hook as `hello <args>` would, in this process, on the fakes
    `env` names: `[update-hook] <step> [<artifact>] --params <file>`."""
    var rest = args.copy()
    if len(rest) > 0 and rest[0] == HOOK_WORD:
        _ = rest.pop(0)
    var world = env_get(env, String(WORLD_VAR)).or_else(String())
    var faults = env_get(env, String(FAULTS_VAR)).or_else(String())
    var fault = String()
    if len(rest) > 0 and faults.byte_length() > 0:
        fault = read_word(faults + "/" + rest[0])
    var hook = Hook(
        FakeUnits(world, fault), FakeServer(world, fault), HarnessGate.from_env(env)
    )
    var stat = AsRoot()
    var end = hook.run(rest, stat)
    if end.parked:
        return StepRun(None, String(), String(), True)
    return StepRun(Optional[Int](end.code), end.stdout.copy(), end.stderr.copy(), False)


struct HelloRunner(HookRunner, Movable):
    """`HookRunner` that runs hello's hook in this process instead of
    spawning it: the program must be `PROGRAM`."""

    def __init__(out self):
        pass

    def run(
        mut self, program: String, args: List[String], env: List[String], cwd: String
    ) raises -> StepRun:
        if program != PROGRAM:
            raise Error(program + ": No such file or directory (os error 2)")
        return run_in_process(args, env)


struct HelloFake(FakeService, Movable):
    """`hello` as the harness's service. On an update the world starts with
    slot `a` serving and the record saying so; on a first install the world
    and the record start empty."""

    var first_install: Bool
    var record: String

    def __init__(out self, first_install: Bool):
        self.first_install = first_install
        self.record = String()

    def init(mut self, sandbox: Sandbox) raises:
        self.record = sandbox.record()
        makedirs(sandbox.artifact() + "/bin", exist_ok=True)
        write_text(sandbox.artifact() + "/bin/hello", "the program\n")
        makedirs(sandbox.root() + "/faults", exist_ok=True)
        makedirs(sandbox.world() + "/units", exist_ok=True)
        if not self.first_install:
            write_text(sandbox.world() + "/units/hello@a.service", "running")
            makedirs(sandbox.record() + "/slots", exist_ok=True)
            write_text(sandbox.record() + "/slots/a", "")
            write_text(sandbox.record() + "/active", "a")

    def env(self, sandbox: Sandbox) -> List[String]:
        var out = List[String]()
        out.append(String(WORLD_VAR) + "=" + sandbox.world())
        out.append(String(FAULTS_VAR) + "=" + sandbox.root() + "/faults")
        return out^

    def params(self) -> Params:
        var params = Params()
        params.insert("port", Scalar.integer(Int64(PORT)))
        params.insert("record_dir", Scalar.text(self.record.copy()))
        params.insert("units", Scalar.text("systemd"))
        return params^

    def inject(mut self, sandbox: Sandbox, step: Step, fault: Fault) raises -> Bool:
        """What hello can be made to do: fail `prepare` (no program staged),
        `cutover` (the start of the new slot) and `rollback` of an update (the
        start of the old slot), fail `verify` (503) or defer it (nothing
        answers). hello's hook never halts, defers no other step, and fails
        no `cleanup` after a `verify` that succeeded."""
        var word = String()
        var fails = not (fault == Fault.DEFER) and not (fault == Fault.HALT)
        if fails:
            if step == Step.PREPARE:
                remove(sandbox.artifact() + "/bin/hello")
                return True
            if step == Step.CUTOVER or step == Step.VERIFY:
                word = "fail"
            elif step == Step.ROLLBACK and not self.first_install:
                word = "fail"
        elif fault == Fault.DEFER and step == Step.VERIFY:
            word = "defer"
        if word.byte_length() == 0:
            return False
        write_text(sandbox.root() + "/faults/" + String(step.name()), word)
        return True

    def residue(self, sandbox: Sandbox) raises -> List[String]:
        """The keys of the record only an update in progress has."""
        var left = List[String]()
        var keys: List[String] = ["cutover", "next", "prepared"]
        for i in range(len(keys)):
            if exists(sandbox.record() + "/" + keys[i]):
                left.append(keys[i])
        return left^

    def start_work(mut self, sandbox: Sandbox) raises -> Bool:
        """`hello` has no `drain` and no work to put in flight."""
        return False
