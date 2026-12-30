# =============================================================================
# testing_linux_check.mojo -- the fakes of the Linux check's tests: collectors, own packages and services that answer what the test sets and log what they are asked.
# =============================================================================
#
# The port of the support of crates/hostkeeper-daemon/tests/maintenance_hook_linux.rs (lines 36-225): `FakeCollector`, `FakeOwn`, `FakeServices`, `Facts`
# (with `good`, `check`, `host_of`), `kernels`, `due`, `openssl`, `verify`, `scoped`, `RUNNING`, `NEWER`. Each fake logs to one `Effects` (testing_hook) as "<name> <Scope> [<own,...>]" for a
# collector, "own packages" and "services"; the effects are taken by the test in order.
#
# Deviations from the Rust: the struct-update syntax (`Facts { host: .., ..Facts::good() }`) is the builders `with_*`; the fakes are values holding their answer
# (no handle needed: the test reads the shared `Effects`); `Section.default()` is `Section.empty()`.
# =============================================================================

from hostkeeper_proto.agent import Health
from hostkeeper_proto.agent_maintenance import DueItem, LinuxScope as WireScope, Maintain, MaintenanceKind as WireKind
from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, linux_item, reboot_item
from hostkeeper_daemon_maintenance.collect_proto import new_section_host
from hostkeeper_daemon_maintenance.hook import HookStep, run_step
from hostkeeper_daemon_maintenance.hook_kind import Unsupported
from hostkeeper_daemon_maintenance.hook_linux_check import LinuxCheck, ServiceHealth
from hostkeeper_daemon_maintenance.hook_linux_kinds import Checked, kinds as checked_kinds
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, ParamsError
from hostkeeper_daemon_maintenance.hook_ports import KindState
from hostkeeper_daemon_maintenance.hook_registry import KindSet, Registry
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.testing_hook import BOOT_B, Effects, Host, LineEnd, maintain
from hostkeeper_daemon_maintenance.testing_tool import args

comptime RUNNING: String = "6.8.0-45-generic"
"""The kernel the host runs."""
comptime NEWER: String = "6.8.0-51-generic"
"""A newer kernel, installed and not running."""


struct FakeCollector(Collector, Copyable, Movable):
    """A collector named `label` that answers what it was given, logging "<name> <Scope> [<own packages joined by ,>]" for each look."""

    var label: String
    var section: Section
    var error: Optional[String]
    var effects: Effects

    def __init__(out self, label: String, var section: Section, var error: Optional[String], effects: Effects):
        self.label = label
        self.section = section^
        self.error = error^
        self.effects = effects.copy()

    def name(self) -> String:
        return self.label

    def collect(self, look: Look) raises String -> Section:
        var own = String()
        for i in range(len(look.own_packages)):
            if i > 0:
                own += ","
            own += look.own_packages[i]
        self.effects.push(self.label + " " + String(look.scope) + " [" + own + "]")
        if self.error:
            raise self.error.value()
        return self.section.copy()


struct FakeOwn(OwnPackages, Copyable, Movable):
    """The packages hostkeeper installs as the test sets them, logging "own packages"."""

    var answer: List[String]
    var error: Optional[String]
    var effects: Effects

    def __init__(out self, var answer: List[String], var error: Optional[String], effects: Effects):
        self.answer = answer^
        self.error = error^
        self.effects = effects.copy()

    def names(self) raises String -> List[String]:
        self.effects.push("own packages")
        if self.error:
            raise self.error.value()
        return self.answer.copy()


struct FakeServices(ServiceHealth, Copyable, Movable):
    """The services' health as the test sets it, logging "services"."""

    var answer: List[Tuple[String, Health]]
    var error: Optional[String]
    var effects: Effects

    def __init__(out self, var answer: List[Tuple[String, Health]], var error: Optional[String], effects: Effects):
        self.answer = answer^
        self.error = error^
        self.effects = effects.copy()

    def services(self) raises String -> List[Tuple[String, Health]]:
        self.effects.push("services")
        if self.error:
            raise self.error.value()
        return self.answer.copy()


comptime FakeCheck = LinuxCheck[FakeCollector, FakeCollector, FakeCollector, FakeOwn, FakeServices]
comptime CheckedKinds = Registry[Checked[Unsupported, FakeCheck], Checked[Unsupported, FakeCheck]]


struct SectionAnswer(Copyable, Movable):
    """What a fake collector answers: a section, or why it could not."""

    var section: Section
    var error: Optional[String]

    def __init__(out self, var section: Section, var error: Optional[String]):
        self.section = section^
        self.error = error^

    @staticmethod
    def ok(var section: Section) -> SectionAnswer:
        return SectionAnswer(section^, None)

    @staticmethod
    def failing(why: String) -> SectionAnswer:
        return SectionAnswer(Section.empty(), Optional[String](why))


struct Facts(Copyable, Movable):
    """What the fakes of a host answer."""

    var host: SectionAnswer
    var reboot: SectionAnswer
    var packages: Optional[SectionAnswer]
    """None: the host has no package manager."""
    var own: List[String]
    var own_error: Optional[String]
    var services: List[Tuple[String, Health]]
    var services_error: Optional[String]

    def __init__(
        out self,
        var host: SectionAnswer,
        var reboot: SectionAnswer,
        var packages: Optional[SectionAnswer],
        var own: List[String],
        var own_error: Optional[String],
        var services: List[Tuple[String, Health]],
        var services_error: Optional[String],
    ):
        self.host = host^
        self.reboot = reboot^
        self.packages = packages^
        self.own = own^
        self.own_error = own_error^
        self.services = services^
        self.services_error = services_error^

    @staticmethod
    def good() -> Facts:
        """An updated, rebooted and healthy host: it runs the newest kernel installed, needs no reboot, has nothing due, and its services are healthy or have no health check."""
        var services = List[Tuple[String, Health]]()
        services.append((String("js-agent"), Health(Health.HEALTH_HEALTHY)))
        services.append((String("tierstore"), Health(Health.HEALTH_UNSPECIFIED)))
        return Facts(
            SectionAnswer.ok(kernels(RUNNING, RUNNING)),
            SectionAnswer.ok(Section.empty()),
            Optional[SectionAnswer](SectionAnswer.ok(Section.empty())),
            args("hostkeeper", "js-agent"),
            None,
            services^,
            None,
        )

    def with_host(var self, var answer: SectionAnswer) -> Facts:
        self.host = answer^
        return self^

    def with_reboot(var self, var answer: SectionAnswer) -> Facts:
        self.reboot = answer^
        return self^

    def with_packages(var self, var answer: SectionAnswer) -> Facts:
        self.packages = Optional[SectionAnswer](answer^)
        return self^

    def without_packages(var self) -> Facts:
        self.packages = None
        return self^

    def with_own_failing(var self, why: String) -> Facts:
        self.own_error = Optional[String](why)
        return self^

    def with_services(var self, var services: List[Tuple[String, Health]]) -> Facts:
        self.services = services^
        return self^

    def with_services_failing(var self, why: String) -> Facts:
        self.services_error = Optional[String](why)
        return self^

    def check(self, effects: Effects) -> FakeCheck:
        """The check over fakes named "host", "reboot" and "packages" (none when `packages` is none), each logging to `effects`."""
        var packages = Optional[FakeCollector]()
        if self.packages:
            var answer = self.packages.value().copy()
            packages = Optional[FakeCollector](FakeCollector("packages", answer.section.copy(), answer.error.copy(), effects))
        return FakeCheck(
            FakeCollector("host", self.host.section.copy(), self.host.error.copy(), effects),
            FakeCollector("reboot", self.reboot.section.copy(), self.reboot.error.copy(), effects),
            packages^,
            FakeOwn(self.own.copy(), self.own_error.copy(), effects),
            FakeServices(self.services.copy(), self.services_error.copy(), effects),
        )

    def host_of(self, effects: Effects, applied: List[Kind]) -> Host[CheckedKinds]:
        """The host of fakes: `kinds(check, Unsupported(linux), Unsupported(reboot))`, boot BOOT_B, each kind of `applied` recorded applied."""
        var registry = checked_kinds(self.check(effects), Unsupported(Kind.linux()), Unsupported(Kind.reboot()))
        var host = Host[CheckedKinds](effects, registry^)
        host.boot.set(BOOT_B)
        for i in range(len(applied)):
            host.record.set(applied[i], KindState.applied())
        return host^


def kernels(running: String, newest: String) -> Section:
    """The host section of a host running `running` with `newest` the newest kernel installed, and the reboot a newer one makes due, as the collector `host` gives it."""
    var section = Section.empty()
    section.host = new_section_host("ubuntu", "24.04", running, newest, BOOT_B, 0)
    if running != newest:
        section.due.append(reboot_item("kernel", running))
    return section^


def due(var items: List[DueItem]) -> Section:
    """A section with `items` alone."""
    var section = Section.empty()
    section.due = items^
    return section^


def openssl() -> DueItem:
    """The security update of openssl."""
    return linux_item("openssl", "3.0.13-0ubuntu3.4", "3.0.13-0ubuntu3.5", True, False)


def verify[K: KindSet](host: Host[K], maintain: Maintain) raises ParamsError -> LineEnd:
    """Runs `verify` of the run `maintain` on `host`: the outcome and the report line."""
    var params = MaintainParams.new(maintain.copy())
    var ending = run_step(HookStep.verify(), params, host.ports())
    return LineEnd(ending.outcome, ending.line())


def scoped(kinds: List[WireKind], scope: WireScope) -> Maintain:
    """A `maintain` of `kinds` under `scope`."""
    var order = maintain(kinds)
    order.linux_scope = scope
    return order^


def due_of(var item: DueItem) -> Section:
    """A section with the one due item `item` alone."""
    var items = List[DueItem]()
    items.append(item^)
    return due(items^)


def taken_text(effects: Effects) -> String:
    """What the fakes were asked since the last look, one a line, in order; the log is emptied."""
    var all = effects.taken()
    var out = String()
    for i in range(len(all)):
        out += all[i] + "\n"
    return out^


def lines_of(*lines: String) -> String:
    """The lines a test expects of `taken_text`, one a line."""
    var out = String()
    for line in lines:
        out += String(line) + "\n"
    return out^
