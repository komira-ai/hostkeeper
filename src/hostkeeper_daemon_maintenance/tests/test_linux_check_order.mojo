# =============================================================================
# test_linux_check_order.mojo -- the Linux check's order of facts, its reach, what it cannot read, and the check put in front of each kind's work.
# =============================================================================
#
# The port of tests 7 to 12 of crates/hostkeeper-daemon/tests/maintenance_hook_linux.rs, over the fakes of testing_linux_check, and three new tests
# of what the Mojo port made explicit (`package_if_any`, `Checked.restart`, the reboot kind beside linux). The first six tests are test_linux_check's.
#
# - test_one_service_unhealthy_fails_service_unhealthy_naming_it: one installed service unhealthy by its own check fails service_unhealthy naming it
#   (the first such in name order), and so does one absent and one whose health is the coordinator's word silent; a service with no health check
#   passes. Catches a host put back while a service it runs is down after the reboot.
# - test_the_first_wrong_fact_is_the_one_named: with the kernel old, a reboot needed, an update due and a service unhealthy at once, verify names the
#   kernel; without the kernel, the reboot; without both, the update; and only then the service. Catches a reason that names a later fact while an
#   earlier one is wrong, which sends the operator after the wrong cause.
# - test_a_kind_not_in_the_order_is_not_checked: a reboot run reads no package manager and not the packages hostkeeper installs (an update due, and
#   those packages unreadable, do not fail it) and does not look at linux in the run record; a linux run does not look at reboot in it. Catches a
#   reboot-only run halted for an update nobody ordered, or a run halted for a kind it does not hold.
# - test_a_host_with_no_package_manager_checks_the_rest: a host with no package manager the look knows checks no updates; its kernel, its reboot and
#   its services still are. Catches a verify that fails, or skips the rest, on a host whose updates nobody can list.
# - test_a_fact_that_cannot_be_read_fails_verify_naming_it: a collector's failure is facts_unreadable naming the collector, the packages hostkeeper
#   installs unreadable is facts_unreadable too, and services whose health cannot be listed are health_unreadable; each ends in failure. Catches a
#   check that reads an error as "nothing due" and puts back a host it never looked at.
# - test_the_check_is_put_in_front_of_the_work_of_each_kind: prepare, cutover and after_reboot are the work's (a cutover across a reboot records the
#   version the work answers after it) and verify is the check's, the work's own verify never asked. Catches the check wired in place of the install,
#   or the install's stub verify left in front of the check.
# - test_package_if_any_gives_none_for_no_package_manager_and_the_collector_otherwise: a package collector of kind none gives none, an apt one gives
#   itself under its name. Catches a host with no package manager given a collector that fails every look.
# - test_checked_does_not_forward_a_restart_of_its_work: a kind behind the check answers no restart of its own and does not ask its work, which would
#   log it. Catches a restart forwarded, so the work restarts the host where the host's rebooter is meant to.
# - test_a_reboot_next_to_linux_checks_nothing_more: the check of reboot in a run that also holds linux reads nothing (linux's check is the reboot check
#   and more, so the host is read once); the same check in a run of reboot alone reads the host's facts and the services. Catches a host read twice
#   for one run, or a reboot-only run that checks nothing.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Outcome
from hostkeeper_proto.agent import Health
from hostkeeper_daemon_maintenance.collect import Section, reboot_item
from hostkeeper_daemon_maintenance.collect_listing import LockWait
from hostkeeper_daemon_maintenance.collectors import PackageCollector
from hostkeeper_daemon_maintenance.hook import HookStep, REASON_NOT_APPLIED
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_linux_check import (
    REASON_FACTS_UNREADABLE,
    REASON_HEALTH_UNREADABLE,
    REASON_KERNEL_NOT_NEWEST,
    REASON_REBOOT_NEEDED,
    REASON_SERVICE_UNHEALTHY,
    REASON_UPDATE_DUE,
    package_if_any,
)
from hostkeeper_daemon_maintenance.hook_linux_kinds import Checked, kinds as checked_kinds
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_registry import Registry
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    Effects,
    FakeKind,
    Host,
    RUN,
    kind_list,
    done,
    failed,
    maintain,
    params,
    rebooting,
    wires,
)
from hostkeeper_daemon_maintenance.testing_linux_check import (
    FakeCheck,
    Facts,
    NEWER,
    RUNNING,
    SectionAnswer,
    due_of,
    kernels,
    lines_of,
    openssl,
    taken_text,
    verify,
)
from hostkeeper_daemon_maintenance.testing_tool import RecordedWaits
from hostkeeper_daemon_maintenance.tool_runner import FakeToolRunner

comptime _Fronted = Registry[Checked[FakeKind, FakeCheck], Checked[FakeKind, FakeCheck]]


def _health(value: Int) -> Health:
    return Health(value)


def _services(tierstore: Int) -> List[Tuple[String, Health]]:
    """js-agent healthy, tierstore as given, zeta unhealthy."""
    var out = List[Tuple[String, Health]]()
    out.append((String("js-agent"), _health(Health.HEALTH_HEALTHY)))
    out.append((String("tierstore"), _health(tierstore)))
    out.append((String("zeta"), _health(Health.HEALTH_UNHEALTHY)))
    return out^


def test_one_service_unhealthy_fails_service_unhealthy_naming_it() raises:
    var healths = List[Int]()
    healths.append(Health.HEALTH_UNHEALTHY)
    healths.append(Health.HEALTH_ABSENT)
    healths.append(Health.HEALTH_SILENT)
    var words = List[String]()
    words.append("unhealthy")
    words.append("absent")
    words.append("silent")
    for i in range(len(healths)):
        var effects = Effects()
        var facts = Facts.good().with_services(_services(healths[i]))
        var host = facts.host_of(effects, kind_list(Kind.reboot()))
        var ended = verify(host, maintain(wires(Kind.reboot())))
        assert_equal(ended, failed(REASON_SERVICE_UNHEALTHY, "the service tierstore is " + words[i]))
        assert_equal(ended.outcome.code(), 1)
        assert_equal(taken_text(effects), lines_of("host Security []", "reboot Security []", "services"))


def _all_wrong() -> Facts:
    var services = List[Tuple[String, Health]]()
    services.append((String("tierstore"), _health(Health.HEALTH_UNHEALTHY)))
    return (
        Facts.good()
        .with_host(SectionAnswer.ok(kernels(RUNNING, NEWER)))
        .with_reboot(SectionAnswer.ok(due_of(reboot_item("needrestart", RUNNING))))
        .with_packages(SectionAnswer.ok(due_of(openssl())))
        .with_services(services^)
    )


def test_the_first_wrong_fact_is_the_one_named() raises:
    var steps = List[Facts]()
    var reasons = List[String]()
    var details = List[String]()
    steps.append(_all_wrong())
    reasons.append(REASON_KERNEL_NOT_NEWEST)
    details.append("the host runs kernel " + RUNNING + ", and " + NEWER + " is installed")
    steps.append(_all_wrong().with_host(SectionAnswer.ok(kernels(NEWER, NEWER))))
    reasons.append(REASON_REBOOT_NEEDED)
    details.append("the host still needs a reboot: needrestart")
    steps.append(_all_wrong().with_host(SectionAnswer.ok(kernels(NEWER, NEWER))).with_reboot(SectionAnswer.ok(Section.empty())))
    reasons.append(REASON_UPDATE_DUE)
    details.append("openssl 3.0.13-0ubuntu3.5 is still due")
    steps.append(
        _all_wrong()
        .with_host(SectionAnswer.ok(kernels(NEWER, NEWER)))
        .with_reboot(SectionAnswer.ok(Section.empty()))
        .with_packages(SectionAnswer.ok(Section.empty()))
    )
    reasons.append(REASON_SERVICE_UNHEALTHY)
    details.append("the service tierstore is unhealthy")
    for i in range(len(steps)):
        var effects = Effects()
        var host = steps[i].host_of(effects, kind_list(Kind.linux()))
        assert_equal(verify(host, maintain(wires(Kind.linux()))), failed(reasons[i], details[i]), String(i))


def test_a_kind_not_in_the_order_is_not_checked() raises:
    var effects = Effects()
    var facts = Facts.good().with_packages(SectionAnswer.ok(due_of(openssl()))).with_own_failing(
        "placed.json could not be read"
    )
    var host = facts.host_of(effects, kind_list(Kind.reboot()))
    assert_equal(verify(host, maintain(wires(Kind.reboot()))), done())
    assert_equal(taken_text(effects), lines_of("host Security []", "reboot Security []", "services"))

    var other = Facts.good().host_of(effects, kind_list(Kind.linux()))
    assert_equal(verify(other, maintain(wires(Kind.linux()))), done())
    assert_equal(
        verify(other, maintain(wires(Kind.linux(), Kind.reboot()))),
        failed(REASON_NOT_APPLIED, "reboot is not recorded applied"),
    )


def test_a_host_with_no_package_manager_checks_the_rest() raises:
    var effects = Effects()
    var host = Facts.good().without_packages().host_of(effects, kind_list(Kind.linux()))
    assert_equal(verify(host, maintain(wires(Kind.linux()))), done())
    assert_equal(taken_text(effects), lines_of("host Security []", "reboot Security []", "services"))


def test_a_fact_that_cannot_be_read_fails_verify_naming_it() raises:
    var cases = List[Facts]()
    var reasons = List[String]()
    var details = List[String]()
    cases.append(Facts.good().with_host(SectionAnswer.failing("uname -r exited 1: uname: not found")))
    reasons.append(REASON_FACTS_UNREADABLE)
    details.append("host: uname -r exited 1: uname: not found")
    cases.append(Facts.good().with_reboot(SectionAnswer.failing("needrestart -b did not end by its deadline")))
    reasons.append(REASON_FACTS_UNREADABLE)
    details.append("reboot: needrestart -b did not end by its deadline")
    cases.append(Facts.good().with_packages(SectionAnswer.failing("apt-get update exited 100")))
    reasons.append(REASON_FACTS_UNREADABLE)
    details.append("packages: apt-get update exited 100")
    cases.append(Facts.good().with_own_failing("placed.json could not be read"))
    reasons.append(REASON_FACTS_UNREADABLE)
    details.append("own packages: placed.json could not be read")
    cases.append(Facts.good().with_services_failing("/var/lib/hostkeeper/packages: permission denied"))
    reasons.append(REASON_HEALTH_UNREADABLE)
    details.append("/var/lib/hostkeeper/packages: permission denied")
    for i in range(len(cases)):
        var effects = Effects()
        var host = cases[i].host_of(effects, kind_list(Kind.linux()))
        var ended = verify(host, maintain(wires(Kind.linux())))
        assert_equal(ended, failed(reasons[i], details[i]), String(i))
        assert_equal(ended.outcome, Outcome.FAILURE)


def test_the_check_is_put_in_front_of_the_work_of_each_kind() raises:
    var effects = Effects()
    var linux_work = FakeKind.rebooting(Kind.linux(), NEWER, effects).with_verify(
        KindError.failed("work_verify", "the work's verify was asked")
    )
    var reboot_work = FakeKind.applying(Kind.reboot(), NEWER, effects)
    var registry = checked_kinds(Facts.good().check(effects), linux_work^, reboot_work^)
    var host = Host[_Fronted](effects, registry^)
    assert_equal(host.run(HookStep.prepare(), wires(Kind.linux(), Kind.reboot())), done())
    assert_equal(taken_text(effects), lines_of("linux prepare", "reboot prepare"))
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), rebooting("linux"))
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), done())
    assert_equal(
        taken_text(effects),
        lines_of(
            "linux cutover",
            "record " + RUN + " linux reboot_under_way " + BOOT_A,
            "reboot",
            "linux after_reboot",
            "record " + RUN + " linux applied " + NEWER,
        ),
    )
    assert_equal(host.run(HookStep.verify(), wires(Kind.linux())), done())
    assert_equal(
        taken_text(effects),
        lines_of(
            "host Security []",
            "reboot Security []",
            "own packages",
            "packages Security [hostkeeper,js-agent]",
            "services",
        ),
    )


def test_package_if_any_gives_none_for_no_package_manager_and_the_collector_otherwise() raises:
    var none = PackageCollector[FakeToolRunner, RecordedWaits](
        PackageCollector[FakeToolRunner, RecordedWaits].NONE,
        FakeToolRunner(),
        LockWait[RecordedWaits](RecordedWaits(), 300),
    )
    assert_false(Bool(package_if_any(none^)))
    var apt = PackageCollector[FakeToolRunner, RecordedWaits](
        PackageCollector[FakeToolRunner, RecordedWaits].APT,
        FakeToolRunner(),
        LockWait[RecordedWaits](RecordedWaits(), 300),
    )
    var kept = package_if_any(apt^)
    assert_true(Bool(kept))
    assert_equal(kept.value().name(), "apt")


def test_checked_does_not_forward_a_restart_of_its_work() raises:
    var effects = Effects()
    var work = FakeKind.restarting(Kind.linux(), NEWER, effects)
    var checked = Checked[FakeKind, FakeCheck](Kind.linux(), work^, ArcPointer[FakeCheck](Facts.good().check(effects)))
    assert_false(checked.restart(params(wires(Kind.linux()))))
    assert_equal(taken_text(effects), "")


def test_a_reboot_next_to_linux_checks_nothing_more() raises:
    var effects = Effects()
    var check = Facts.good().check(effects)
    check.verify(Kind.reboot(), params(wires(Kind.linux(), Kind.reboot())))
    assert_equal(taken_text(effects), "")
    check.verify(Kind.reboot(), params(wires(Kind.reboot())))
    assert_equal(taken_text(effects), lines_of("host Security []", "reboot Security []", "services"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
