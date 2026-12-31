# =============================================================================
# testing_linux.mojo -- a scratch Linux host and the fakes of its programs, for the tests of the Linux kinds.
# =============================================================================
#
# The port of the support of crates/hostkeeper-daemon/tests/maintenance_linux.rs (lines 38-230): `Own` (`ScriptedOwn`), `put`,
# `kernel`, `check` (`reboot_check_over`), `Linux` (`LinuxHost`): a scratch directory standing for the host's files (os-release, a
# boot id, the running kernel's modules directory), `uname -r` answering the old kernel, one `apt-get`/`apt-mark`/`env` runner whose
# refresh and simulation answer, the install scripted by each test, a registry of the real `LinuxKind` over `AptUpgrade` and the real
# `RebootKind`, and the hook's fakes (`testing_hook.Host`: record, rebooter, boot id) logging to one `Effects`. The reboot of the
# host is the test changing the boot id and the kernel on the scratch host (`reboot_into_new_kernel`) and running the same cutover
# again.
#
# Deviations:
#   * the Rust's four `FakeLaunchctl`s (refresh, simulate, mark, install) are one `KeyedToolRunner` (`apt`) answering by program and
#     exact arguments, so the package calls are `apt.calls()`; the two reboot programs share one runner (`needrestart`;
#     `needs-restarting` is never scripted: a call to it is a failure, as the Rust's unscripted fake). The coordinator end to end
#     tests (tests/maintenance_linux_e2e.rs, tests/support_linux/{mod,machine}.rs) are not ported here: they need the coordinator
#     world (H10-H15, H28);
#   * the helpers the tests of the upgraders share are public here instead of repeated in each file: `base_root` (the scratch host
#     without any fake), `uname_answering`, `apt_rig` (the refresh, the simulation and the hold answered), `apt_install_args` (the
#     arguments of the install), the argument makers of the refresh and the simulation, `line`/`rendered` (a call as one text, so a
#     whole sequence of calls is one list comparison), `assert_ran`/`assert_call` (a call's program, arguments and deadline) and the
#     makers of the wire kinds and scopes of a run.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope, MaintainAction, MaintenanceKind as WireKind
from hostkeeper_steps._sys import IoError, join, mkdir_p, unlink_if_there, write_atomic
from hostkeeper_steps.fakes import scratch
from runtime_paths import test_tmpdir

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook import Ending as HookEnding, HookStep, run_step
from hostkeeper_daemon_maintenance.hook_params import MaintainParams, ParamsError, maintain_of
from hostkeeper_daemon_maintenance.hook_registry import Registry
from hostkeeper_daemon_maintenance.host import HostFacts, UNAME
from hostkeeper_daemon_maintenance.linux_apt import APT_MARK, AptUpgrade, ENV, scripts_env
from hostkeeper_daemon_maintenance.linux_kinds import LinuxKind, NoStage, RebootKind
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.reboot import RebootNeed
from hostkeeper_daemon_maintenance.reboot_check import RebootCheck
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, BOOT_B, Effects, Host, LineEnd, RUN
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, success
from hostkeeper_daemon_maintenance.texts import name_set
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolOutput

comptime OLD_KERNEL: String = "6.8.0-40-generic"
"""The kernel the scratch host runs before its reboot."""
comptime NEW_KERNEL: String = "6.8.0-45-generic"
"""The kernel an install leaves on the scratch host."""
comptime LOCK_WAIT: UInt64 = 300
"""The lock wait the upgrader is built with."""
comptime SIMULATION: String = "Inst libc6 [2.39-0ubuntu8.2] (2.39-0ubuntu8.3 Ubuntu:24.04/noble-security [amd64])\n"
"""What `apt-get --simulate dist-upgrade` prints: one security update."""
comptime UNSCRIPTED: String = "could not be run: the fake has no answer"
"""The text of a call no answer was scripted for."""
comptime BOOT_ID_TEXT: String = "5f1d6a0e-33c4-4b9e-8d2a-0c7b9e1f4a21\n"
"""The boot id file of the scratch host (the hook's boot id is the fake's `BOOT_A`/`BOOT_B`)."""
comptime LinuxWork = LinuxKind[AptUpgrade[KeyedToolRunner], ScriptedOwn, KeyedToolRunner, KeyedToolRunner, NoStage]
"""The kind of a scratch host."""
comptime RebootWork = RebootKind[KeyedToolRunner, KeyedToolRunner]
"""The reboot kind of a scratch host."""
comptime LinuxRegistry = Registry[LinuxWork, RebootWork]
"""The two kinds of a scratch host."""


struct ScriptedOwn(OwnPackages, Copyable, Movable):
    """The packages hostkeeper installs, as the test sets them (a handle-free value)."""

    var result: Optional[List[String]]
    var error: String

    def __init__(out self, var result: Optional[List[String]], error: String):
        self.result = result^
        self.error = error

    @staticmethod
    def of(var names: List[String]) -> Self:
        """`names()` answers `names`, byte-sorted and each once."""
        return Self(Optional[List[String]](name_set(names)), String(""))

    @staticmethod
    def failing(error: String) -> Self:
        """`names()` raises `error`."""
        return Self(Optional[List[String]](), error)

    def names(self) raises String -> List[String]:
        if self.result:
            return self.result.value().copy()
        raise self.error


def own() -> ScriptedOwn:
    """`ScriptedOwn.of(["hostkeeper"])`."""
    var names: List[String] = ["hostkeeper"]
    return ScriptedOwn.of(names^)


def put(root: String, path: String, text: String) raises IoError:
    """Writes `text` to `<root>/<path>`, its directories made."""
    var cut = path.rfind("/").or_else(-1)
    var dir = root.copy()
    var name = path.copy()
    if cut >= 0:
        dir = join(root, String(path[byte=:cut]))
        name = String(path[byte = cut + 1 :])
    mkdir_p(dir)
    write_atomic(dir, name, text.as_bytes())


def kernel(root: String, release: String) raises IoError:
    """Makes `<root>/lib/modules/<release>/kernel/`."""
    mkdir_p(join(root, "lib/modules/" + release + "/kernel"))


def remove(root: String, path: String) raises IoError:
    """Removes `<root>/<path>` when there is one."""
    _ = unlink_if_there(join(root, path))


def base_root(name: String) raises IoError -> String:
    """A new scratch host running `OLD_KERNEL` with that kernel alone installed: os-release of Ubuntu 24.04 and a boot id."""
    var base: String
    try:
        base = test_tmpdir()
    except e:
        raise IoError.own(IoError.OTHER, String(e))
    var root = scratch(base, name)
    put(root, "etc/os-release", "ID=ubuntu\nVERSION_ID=\"24.04\"\n")
    put(root, "proc/sys/kernel/random/boot_id", BOOT_ID_TEXT)
    kernel(root, OLD_KERNEL)
    return root^


def uname_answering(release: String) -> KeyedToolRunner:
    """A `uname` that names `release` as the running kernel."""
    var tool = KeyedToolRunner()
    tool.always(UNAME, ["-r"], success(release + "\n"))
    return tool^


def reboot_check_over(
    root: String, uname: KeyedToolRunner, needrestart: KeyedToolRunner
) -> RebootCheck[KeyedToolRunner, KeyedToolRunner]:
    """The reboot check over the scratch host `root`, `uname` and `needrestart` (which also stands for `needs-restarting`)."""
    return RebootCheck[KeyedToolRunner, KeyedToolRunner](
        HostFacts[KeyedToolRunner](uname.copy(), HostRoot.at(root)),
        RebootNeed[KeyedToolRunner](needrestart.copy(), needrestart.copy(), HostRoot.at(root)),
    )


def lock_option(lock: UInt64) -> String:
    """The dpkg lock option of an `apt-get` given `lock` seconds of waiting."""
    return "DPkg::Lock::Timeout=" + String(lock)


def refresh_args(lock: UInt64) -> List[String]:
    """The arguments of the index refresh."""
    return ["-o", lock_option(lock), "update", "-qq"]


def simulate_args(lock: UInt64) -> List[String]:
    """The arguments of the simulated dist-upgrade."""
    return ["-o", lock_option(lock), "--simulate", "-qq", "dist-upgrade"]


def hold_args() -> List[String]:
    """The arguments of the hold of the own package."""
    return ["hold", "hostkeeper"]


def apt_rig(simulation: String, lock: UInt64) -> KeyedToolRunner:
    """One runner for `apt-get`, `apt-mark` and `env`: the refresh succeeds, the simulation prints `simulation` and the hold of
    `hostkeeper` succeeds; the install is scripted by each test."""
    var tool = KeyedToolRunner()
    tool.always(APT_GET, refresh_args(lock), success(""))
    tool.always(APT_GET, simulate_args(lock), success(simulation))
    tool.always(APT_MARK, hold_args(), success(""))
    return tool^


def apt_install_args(lock: UInt64, rest: List[String]) -> List[String]:
    """The arguments of the install `env` is asked for: the environment, `apt-get` and its options, then `rest`."""
    var out = scripts_env()
    out.append(APT_GET)
    out.append("-o")
    out.append(lock_option(lock))
    out.append("-o")
    out.append("Dpkg::Options::=--force-confdef")
    out.append("-o")
    out.append("Dpkg::Options::=--force-confold")
    out.append("-qq")
    out.append("-y")
    for i in range(len(rest)):
        out.append(rest[i])
    return out^


def line(program: String, args: List[String]) -> String:
    """A call as one text: the program and each argument, a space between."""
    var text = program.copy()
    for i in range(len(args)):
        text += " " + args[i]
    return text^


def rendered(calls: List[ToolCall]) -> List[String]:
    """Each call of `calls` as `line` writes it."""
    var out = List[String]()
    for i in range(len(calls)):
        out.append(line(calls[i].program, calls[i].args))
    return out^


def assert_ran(call: ToolCall, program: String, args: List[String]) raises:
    """`call` ran `program` with exactly `args`."""
    assert_equal(call.program, program)
    assert_equal(call.args, args)


def assert_call(call: ToolCall, program: String, args: List[String], deadline_secs: UInt64) raises:
    """`call` ran `program` with exactly `args`, bounded by `deadline_secs`."""
    assert_ran(call, program, args)
    assert_equal(call.deadline_secs, deadline_secs)


def kinds_linux() -> List[WireKind]:
    """The kinds of a run of `linux`."""
    return [WireKind(WireKind.MAINTENANCE_KIND_LINUX)]


def kinds_reboot() -> List[WireKind]:
    """The kinds of a run of `reboot`."""
    return [WireKind(WireKind.MAINTENANCE_KIND_REBOOT)]


def kinds_linux_and_reboot() -> List[WireKind]:
    """The kinds of a run of `linux` and `reboot`."""
    return [WireKind(WireKind.MAINTENANCE_KIND_LINUX), WireKind(WireKind.MAINTENANCE_KIND_REBOOT)]


def scope_security() -> WireScope:
    """The security scope of the wire."""
    return WireScope(WireScope.LINUX_SCOPE_SECURITY)


def scope_all() -> WireScope:
    """The all scope of the wire."""
    return WireScope(WireScope.LINUX_SCOPE_ALL)


def scope_unspecified() -> WireScope:
    """No scope on the wire."""
    return WireScope(WireScope.LINUX_SCOPE_UNSPECIFIED)


struct LinuxHost(Copyable, Movable):
    """A scratch Linux host and the fakes of its programs."""

    var root: String
    """The scratch directory."""
    var uname: KeyedToolRunner
    """`uname -r` answers `OLD_KERNEL`."""
    var needrestart: KeyedToolRunner
    """The reboot programs; nothing scripted."""
    var apt: KeyedToolRunner
    """`apt-get`, `apt-mark` and `env`: refresh and simulate answered; the install scripted by each test."""
    var host: Host[LinuxRegistry]
    """The hook's fakes over the registry."""

    def __init__(
        out self,
        var root: String,
        var uname: KeyedToolRunner,
        var needrestart: KeyedToolRunner,
        var apt: KeyedToolRunner,
        var host: Host[LinuxRegistry],
    ):
        self.root = root^
        self.uname = uname^
        self.needrestart = needrestart^
        self.apt = apt^
        self.host = host^

    @staticmethod
    def new(name: String, var own: ScriptedOwn, with_apt: Bool) raises IoError -> Self:
        """A host running `OLD_KERNEL` with that kernel alone installed; `with_apt` False gives the linux kind no upgrader."""
        var root = base_root(name)
        var uname = uname_answering(OLD_KERNEL)
        var needrestart = KeyedToolRunner()
        var apt = apt_rig(SIMULATION, LOCK_WAIT)
        var upgrader = Optional[AptUpgrade[KeyedToolRunner]]()
        if with_apt:
            upgrader = Optional[AptUpgrade[KeyedToolRunner]](AptUpgrade[KeyedToolRunner](apt.copy(), LOCK_WAIT))
        var linux = LinuxWork(upgrader^, own^, reboot_check_over(root, uname, needrestart), NoStage())
        var reboot = RebootWork(reboot_check_over(root, uname, needrestart))
        var host = Host[LinuxRegistry](Effects(), LinuxRegistry(linux^, reboot^))
        return Self(root^, uname^, needrestart^, apt^, host^)

    def path(self) -> String:
        """The scratch root."""
        return self.root.copy()

    def script_install(self, rest: List[String], var answer: ToolOutput):
        """The install `apt-get` is asked for after its common arguments, answered with `answer`."""
        self.apt.always(ENV, apt_install_args(LOCK_WAIT, rest), answer^)

    def script_security_install(self):
        """The install of the security scope: libc6, the one security update of the simulation."""
        self.script_install(["install", "--only-upgrade", "libc6"], success(""))

    def reboot_into_new_kernel(self) raises IoError:
        """The host after a reboot into `NEW_KERNEL`: the new boot id, the new kernel running and installed, no reboot asked for."""
        remove(self.root, "run/reboot-required")
        kernel(self.root, NEW_KERNEL)
        self.uname.always(UNAME, ["-r"], success(NEW_KERNEL + "\n"))
        self.host.boot.set(BOOT_B)

    def package_calls(self) -> Int:
        """Every call the package programs (`apt-get`, `apt-mark`, `env`) got."""
        return len(self.apt.calls())

    def cutover_ending(self, kinds: List[WireKind], scope: WireScope) raises ParamsError -> HookEnding:
        """The hook's `cutover` of `kinds` with `scope`, for the run `RUN`."""
        var maintain = maintain_of(RUN, kinds)
        maintain.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN)
        maintain.linux_scope = scope
        var params = MaintainParams.new(maintain^)
        return run_step(HookStep.cutover(), params, self.host.ports())

    def cutover(self, kinds: List[WireKind], scope: WireScope) raises ParamsError -> LineEnd:
        """`cutover_ending` as the outcome and the report line."""
        var ending = self.cutover_ending(kinds, scope)
        return LineEnd(ending.outcome, ending.line())

    def security(self) raises ParamsError -> LineEnd:
        """The `cutover` of `linux` with the security scope."""
        return self.cutover(kinds_linux(), scope_security())
