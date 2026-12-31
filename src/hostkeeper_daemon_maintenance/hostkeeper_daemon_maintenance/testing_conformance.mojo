# =============================================================================
# testing_conformance.mojo -- the maintenance hook run through komira's conformance harness: a fake service, an in-process runner and the world they share.
# =============================================================================
#
# The hook is not an executable the harness can start (the daemon's `maintenance-hook` is one command of the daemon binary and its kinds are type parameters), so the
# `HookRunner` here runs `main_with` IN PROCESS: it reads the step word from the command line the harness builds, ignores the TOML parameters file (the hook's
# parameters are the JSON of a `Maintain` beside its run record), takes the parameters from `record/params.json` and the world from the environment the fake names
# (`HOOK_WORLD`), and gives back what the hook wrote to its standard output and the exit code of its outcome. The kinds are the real `linux` and `reboot` kinds
# (`linux_kinds`), the real stage, check and upgrader, over `WorldHost`: one handle that is the package manager's programs, its disk, its lock waiter, the own
# packages and the services' health, all answering from and writing to files under the sandbox's `world/` only. The rebooter writes the marker `world/reboot-requested`
# (the same bytes each time), the boot id is fixed, and the run record is the real `StoreRecord` over `record/`.
#
# What runs: checks 1 (well-formed ends), 2 (run twice) and 3 (nothing outside the record) for prepare, cutover and verify, through the harness's
# `fresh`, `twice` and `exec_at`. Not run: the checks about rollback and cleanup (the hook has neither), kill points (the hook has no gate), the sequences,
# the record lock, unknown reserved keys and drain; the hook's own tests cover what applies. A deferral is judged by `exec_at` and `StepReport.from_stdout`
# (komira's `exec` would refuse a 75 without `retry_after_secs`, which the hook's deferral line does not carry).
#
# Deviations: no kill point is reached (`StepRun.parked` is never true); `Fault`s cannot be injected (`inject` answers False). Added to the port's
# plan: `MaintenanceRunner.writing_outside()`, a runner whose rebooter writes beside `record/` in `outside/`, the negative case of check 3.
# =============================================================================

from hostkeeper_hook.conformance import Conformance, FakeService, Fault, HookCommand, HookRunner, Sandbox, StepRun
from hostkeeper_hook.params import Params
from hostkeeper_hook.step import Step
from hostkeeper_proto.agent import Health
from hostkeeper_steps._sys import IoError, join, mkdir_p, write_atomic
from hostkeeper_config.names import ServiceName
from hostkeeper_steps.maintenance_record import Kind as RecordKind, MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceStore
from hostkeeper_daemon_maintenance.collect_listing import LockWait, LockWaiter
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook import HookPorts, HookStep, main_with
from hostkeeper_daemon_maintenance.hook_input import FileInput
from hostkeeper_daemon_maintenance.hook_linux_check import LinuxCheck, ServiceHealth
from hostkeeper_daemon_maintenance.hook_linux_kinds import Checked, kinds
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import RebootError, Rebooter
from hostkeeper_daemon_maintenance.hook_registry import Registry
from hostkeeper_daemon_maintenance.hook_store import StoreRecord
from hostkeeper_daemon_maintenance.host import HostFacts
from hostkeeper_daemon_maintenance.linux_apt import AptUpgrade
from hostkeeper_daemon_maintenance.linux_kinds import LinuxKind, RebootKind
from hostkeeper_daemon_maintenance.look_apt import Apt
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.reboot import RebootNeed
from hostkeeper_daemon_maintenance.reboot_check import RebootCheck
from hostkeeper_daemon_maintenance.stage import Stage
from hostkeeper_daemon_maintenance.stage_programs import Disk, Programs
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, RUN, FakeBootId
from hostkeeper_daemon_maintenance.texts import parse_u64
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput, ToolRunner

comptime WORLD_VAR: String = "HOOK_WORLD"
"""The environment entry that names the world directory."""
comptime FREE_BYTES_VAR: String = "HOOK_FREE_BYTES"
"""The entry that names the bytes free the world's disk reports (decimal)."""
comptime KERNEL_UPDATE_VAR: String = "HOOK_KERNEL_UPDATE"
"""The entry "1" when the fake install leaves a newer kernel, else "0"."""
comptime PARAMS_FILE: String = "params.json"
"""The hook's parameters, in the sandbox's `record/`."""
comptime REBOOT_MARKER: String = "reboot-requested"
"""The file the world's rebooter writes in `world/`."""
comptime INSTALLED_MARKER: String = "var/lib/conformance/installed"
"""The `world/` file the fake install writes."""
comptime ARCHIVE_MARKER: String = "var/cache/apt/archives/conformance-archive"
"""The `world/` file the fake download writes."""
comptime OLD_KERNEL: String = "6.8.0-40-generic"
"""The kernel the world runs (uname answers it) and has installed."""
comptime NEW_KERNEL: String = "6.8.0-45-generic"
"""The kernel an install leaves in /lib/modules when the fake is `with_kernel_update`."""
comptime EXECUTABLE: String = "maintenance-hook"
"""The program name the harness is given (never started)."""
comptime LOCK_WAIT_SECS: UInt64 = 300
comptime _ARCHIVE_LINE: String = "'http://archive.example.com/libc6.deb' libc6.deb 1000 SHA512:1\n"
comptime _LIBC_LINE: String = "Inst libc6 [2.39-0ubuntu8.2] (2.39-0ubuntu8.3 Ubuntu:24.04/noble-security [amd64])\n"
comptime _KERNEL_LINE: String = "Inst linux-image-6.8.0-45-generic (6.8.0-45.45 Ubuntu:24.04/noble-security [amd64])\n"


def _kinds_text(kinds: List[Kind]) -> String:
    var out = String("[")
    for i in range(len(kinds)):
        if i > 0:
            out += ","
        out += '"' + kinds[i].wire().json_name() + '"'
    out += "]"
    return out^


def conformance_params_text(kinds: List[Kind]) -> String:
    """The JSON the daemon writes for run RUN, action RUN, `kinds` (in the order given) and linuxScope LINUX_SCOPE_SECURITY."""
    return (
        '{"runId":"' + RUN + '","action":"MAINTAIN_ACTION_RUN","kinds":' + _kinds_text(kinds) + ',"linuxScope":"LINUX_SCOPE_SECURITY"}'
    )


def _put(root: String, relative: String, text: String) raises IoError:
    """Writes `text` to `<root>/<relative>`, its directories made."""
    var cut = relative.rfind("/").or_else(-1)
    var dir = root
    var name = relative
    if cut >= 0:
        dir = join(root, String(relative[byte=:cut]))
        name = String(relative[byte = cut + 1 :])
    mkdir_p(dir)
    write_atomic(dir, name, Span(text.as_bytes()))


def _base(program: String) -> String:
    var cut = program.rfind("/").or_else(-1)
    if cut < 0:
        return program
    return String(program[byte = cut + 1 :])


def _has(args: List[String], word: String) -> Bool:
    for i in range(len(args)):
        if args[i] == word:
            return True
    return False


def _mentions(args: List[String], part: String) -> Bool:
    for i in range(len(args)):
        if part in args[i]:
            return True
    return False


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _success(text: String) -> ToolOutput:
    return ToolOutput(Optional[Int](0), _bytes(text), List[UInt8]())


def _lines(text: String) -> List[String]:
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        if i + 1 == len(parts) and parts[i].byte_length() == 0:
            break
        out.append(String(parts[i]))
    return out^


struct WorldHost(ToolRunner, Programs, Disk, LockWaiter, OwnPackages, ServiceHealth, Copyable, Movable):
    """The package manager, disk, waiter, own packages and services of the world: every answer comes from and every write goes to files under `world`."""

    var world: String
    """The world directory (`sandbox.world()`)."""
    var kernel_update: Bool
    """The fake install also leaves NEW_KERNEL installed (so the host needs a reboot)."""
    var free: UInt64
    """What `free_bytes` answers."""

    def __init__(out self, world: String, kernel_update: Bool, free: UInt64):
        self.world = world
        self.kernel_update = kernel_update
        self.free = free

    def _installed(self) -> Bool:
        return HostRoot.at(self.world).exists("/" + INSTALLED_MARKER)

    def _simulation(self) -> String:
        if self._installed():
            return String()
        var text = _LIBC_LINE
        if self.kernel_update:
            text += _KERNEL_LINE
        return text^

    def _apt(self, args: List[String]) raises ToolFailure -> ToolOutput:
        if _has(args, "--simulate") or _has(args, "-s"):
            return _success(self._simulation())
        if _has(args, "--print-uris"):
            return _success(_ARCHIVE_LINE)
        if _has(args, "--download-only"):
            try:
                _put(self.world, ARCHIVE_MARKER, "archive\n")
            except e:
                raise ToolFailure.spawn(String(e))
            return _success("")
        if _has(args, "update"):
            return _success("")
        raise ToolFailure.spawn("the conformance world has no apt-get step " + String(len(args)))

    def _install(self) raises ToolFailure -> ToolOutput:
        try:
            _put(self.world, INSTALLED_MARKER, "installed\n")
            if self.kernel_update:
                mkdir_p(join(self.world, "lib/modules/" + NEW_KERNEL + "/kernel"))
        except e:
            raise ToolFailure.spawn(String(e))
        return _success("")

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        var base = _base(program)
        if base == "uname":
            return _success(OLD_KERNEL + "\n")
        if base == "apt-get":
            return self._apt(args)
        if base == "apt-mark":
            return _success("")
        if base == "env" and _mentions(args, "apt-get") and _has(args, "install"):
            return self._install()
        raise ToolFailure.spawn("the conformance world has no program " + program)

    def command(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        return self.run(program, args, deadline_secs)

    def listing(self, program: String, args: List[String], deadline_secs: UInt64, mut lines: List[String]) raises String -> Optional[Int]:
        var output: ToolOutput
        try:
            output = self.run(program, args, deadline_secs)
        except e:
            raise String(e)
        var cut = _lines(output.stdout_text())
        for i in range(len(cut)):
            lines.append(cut[i].copy())
        return output.code

    def make_dir(self, dir: String) raises String:
        try:
            mkdir_p(self.world + dir)
        except e:
            raise String(e)

    def free_bytes(self, dir: String) raises String -> UInt64:
        return self.free

    def wait(self, secs: UInt64):
        """The world's lock is never held: nothing to wait for."""
        pass

    def names(self) raises String -> List[String]:
        var out = List[String]()
        out.append("hostkeeper")
        return out^

    def services(self) raises String -> List[Tuple[String, Health]]:
        return List[Tuple[String, Health]]()


struct WorldRebooter(Rebooter, Copyable, Movable):
    """Asks for the reboot by writing `REBOOT_MARKER` in `world` (the same bytes each time: asking twice leaves the world as it was)."""

    var world: String

    def __init__(out self, world: String):
        self.world = world

    def reboot(self) raises RebootError:
        try:
            _put(self.world, REBOOT_MARKER, "reboot requested\n")
        except e:
            raise RebootError.failed(String(e))


comptime WorldLinux = LinuxKind[AptUpgrade[WorldHost], WorldHost, WorldHost, WorldHost, Stage[WorldHost, WorldHost, WorldHost, WorldHost]]
comptime WorldReboot = RebootKind[WorldHost, WorldHost]
comptime WorldCheck = LinuxCheck[HostFacts[WorldHost], RebootNeed[WorldHost], Apt[WorldHost, WorldHost], WorldHost, WorldHost]
comptime WorldKinds = Registry[Checked[WorldLinux, WorldCheck], Checked[WorldReboot, WorldCheck]]


def _reboot_check(host: WorldHost) -> RebootCheck[WorldHost, WorldHost]:
    var root = HostRoot.at(host.world)
    return RebootCheck[WorldHost, WorldHost](
        HostFacts[WorldHost](host.copy(), root.copy()), RebootNeed[WorldHost](host.copy(), host.copy(), root.copy())
    )


def world_kinds(host: WorldHost, lock_wait_secs: UInt64) -> WorldKinds:
    """The real linux kind (AptUpgrade over `host`, `host` as own packages, the reboot check over the world, the stage over the world), the real reboot kind and
    the real check (Apt over `host` and its lock wait as the package manager), put together by `kinds`."""
    var root = HostRoot.at(host.world)
    var linux = WorldLinux(
        Optional[AptUpgrade[WorldHost]](AptUpgrade[WorldHost](host.copy(), lock_wait_secs)),
        host.copy(),
        _reboot_check(host),
        Stage[WorldHost, WorldHost, WorldHost, WorldHost](
            root.copy(), host.copy(), host.copy(), host.copy(), host.copy(), lock_wait_secs
        ),
    )
    var reboot = WorldReboot(_reboot_check(host))
    var check = WorldCheck(
        HostFacts[WorldHost](host.copy(), root.copy()),
        RebootNeed[WorldHost](host.copy(), host.copy(), root.copy()),
        Optional[Apt[WorldHost, WorldHost]](
            Apt[WorldHost, WorldHost](host.copy(), LockWait[WorldHost](host.copy(), lock_wait_secs))
        ),
        host.copy(),
        host.copy(),
    )
    return kinds(check^, linux^, reboot^)


def _record_kinds(kinds: List[Kind]) -> List[RecordKind]:
    """The record's kinds (ordinals 0 to 5) of the hook's kinds (wire numbers 1 to 6)."""
    var out = List[RecordKind]()
    for i in range(len(kinds)):
        out.append(RecordKind(kinds[i].value - 1))
    return out^


struct MaintenanceFake(FakeService, Movable):
    """The world the maintenance hook acts on."""

    var kinds: List[Kind]
    """The kinds of the run (default [linux])."""
    var kernel_update: Bool
    """The fake install leaves a newer kernel (default False)."""
    var free: UInt64
    """The bytes the world's disk reports free (default 1 TiB)."""

    def __init__(out self):
        self.kinds = List[Kind]()
        self.kinds.append(Kind.linux())
        self.kernel_update = False
        self.free = 1099511627776

    def with_kinds(var self, var kinds: List[Kind]) -> Self:
        self.kinds = kinds^
        return self^

    def with_kernel_update(var self) -> Self:
        self.kernel_update = True
        return self^

    def with_free_bytes(var self, bytes: UInt64) -> Self:
        """For example 0: prepare defers free_space_short."""
        self.free = bytes
        return self^

    def init(mut self, sandbox: Sandbox) raises:
        """The world: apt-get, os-release, boot id, boot time and the old kernel; the record: a new run of the kinds and its parameters file."""
        var world = sandbox.world()
        _put(world, "usr/bin/apt-get", "")
        _put(world, "etc/os-release", 'ID=ubuntu\nVERSION_ID="24.04"\n')
        _put(world, "proc/sys/kernel/random/boot_id", BOOT_A + "\n")
        _put(world, "proc/stat", "cpu  1 2 3 4\nbtime 1795143600\n")
        mkdir_p(join(world, "lib/modules/" + OLD_KERNEL + "/kernel"))
        MaintenanceStore(sandbox.record()).save(
            MaintenanceRecord.new(RUN, "order-1", 1, _record_kinds(self.kinds), List[ServiceName]())
        )
        _put(sandbox.record(), PARAMS_FILE, conformance_params_text(self.kinds))

    def env(self, sandbox: Sandbox) -> List[String]:
        var out = List[String]()
        out.append(WORLD_VAR + "=" + sandbox.world())
        out.append(FREE_BYTES_VAR + "=" + String(self.free))
        out.append(KERNEL_UPDATE_VAR + "=" + ("1" if self.kernel_update else "0"))
        return out^

    def params(self) -> Params:
        return Params()

    def inject(mut self, sandbox: Sandbox, step: Step, fault: Fault) raises -> Bool:
        """No step can be made to fail from outside."""
        return False

    def residue(self, sandbox: Sandbox) raises -> List[String]:
        return List[String]()

    def start_work(mut self, sandbox: Sandbox) raises -> Bool:
        return False


def _env_value(env: List[String], key: String) -> Optional[String]:
    var prefix = key + "="
    for i in range(len(env)):
        if env[i].startswith(prefix):
            return Optional[String](String(env[i][byte = prefix.byte_length() :]))
    return None


struct MaintenanceRunner(HookRunner, Movable):
    """Runs one step of the hook in process."""

    var outside: Bool
    """The rebooter writes in `outside/` and not in the world (the negative case of check 3)."""

    def __init__(out self):
        self.outside = False

    @staticmethod
    def writing_outside() -> MaintenanceRunner:
        """A runner whose rebooter writes beside `record/`, in `outside/`: a hook the harness must refuse."""
        var runner = MaintenanceRunner()
        runner.outside = True
        return runner^

    def run(mut self, program: String, args: List[String], env: List[String], cwd: String) raises -> StepRun:
        """Step = the first argument's word; the artifact and `--params <file>` of the harness are ignored; the parameters are `record/params.json`; the world,
        the kernel update and the free bytes are read from `env` (never from the process's environment)."""
        var step = Optional[HookStep]()
        if len(args) > 0:
            step = HookStep.from_word(args[0])
        if not step:
            var word = args[0] if len(args) > 0 else String()
            raise Error("the runner does not know the step word '" + word + "'")
        var world = _env_value(env, WORLD_VAR)
        if not world:
            raise Error("the environment names no " + WORLD_VAR)
        var kernel_update = _env_value(env, KERNEL_UPDATE_VAR)
        var free = _env_value(env, FREE_BYTES_VAR)
        var bytes = UInt64.max
        if free:
            var parsed = parse_u64(free.value())
            if parsed:
                bytes = parsed.value()
        var host = WorldHost(world.value(), Bool(kernel_update) and kernel_update.value() == "1", bytes)
        var reboots_in = (cwd + "/outside") if self.outside else world.value()
        var ports = HookPorts(
            world_kinds(host, LOCK_WAIT_SECS),
            StoreRecord(MaintenanceStore(cwd + "/record")),
            WorldRebooter(reboots_in),
            FakeBootId(BOOT_A),
        )
        var stdout = String()
        var outcome = main_with(step.value(), FileInput(cwd + "/record/" + PARAMS_FILE), ports^, stdout)
        return StepRun(Optional[Int](outcome.code()), stdout^, String(), False)


def hook_command() -> HookCommand:
    """The command the harness is given: the step word is the first argument."""
    return HookCommand(EXECUTABLE).with_hook_args(List[String]())


def conformance_over(base: String, var fake: MaintenanceFake) -> Conformance[MaintenanceFake, MaintenanceRunner]:
    """The harness over `fake`; `base` is a scratch directory it fills."""
    return Conformance[MaintenanceFake, MaintenanceRunner](hook_command(), fake^, MaintenanceRunner(), base)


def conformance_writing_outside(base: String, var fake: MaintenanceFake) -> Conformance[MaintenanceFake, MaintenanceRunner]:
    """The same harness over a hook whose rebooter writes outside the record."""
    return Conformance[MaintenanceFake, MaintenanceRunner](hook_command(), fake^, MaintenanceRunner.writing_outside(), base)
