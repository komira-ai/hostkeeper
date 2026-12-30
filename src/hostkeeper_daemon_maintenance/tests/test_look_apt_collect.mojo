# =============================================================================
# test_look_apt_collect.mojo -- the `apt` collector of the maintenance look, over fixtures of `apt-get --simulate -qq
# dist-upgrade` as Ubuntu 24.04 and Debian 12 write it and a scripted `apt-get`.
# =============================================================================
#
# The port of the collector tests of crates/hostkeeper-daemon/src/maintenance_apt_tests.rs (sixteen tests; the parser tests are
# test_look_apt_parse.mojo, the lock tests test_look_apt_lock.mojo). Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/apt/{ubuntu_2404,ubuntu_2404_new_packages,debian12_security,debian12_held,nothing_to_do,unknown_line}.txt`
# from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the scripted `apt-get` is a `KeyedToolRunner` answering the program `/usr/bin/apt-get` by its
# arguments (the Rust `FakeLaunchctl` holds the program); a test also asserts the program, arguments and deadline of each call;
# the reason of a failing update names a mirror without a host name.
#
# Tests:
#   test_it_is_named_apt  -- the name. Catches a renamed collector.
#   test_the_host_collector_is_apt  -- the program is /usr/bin/apt-get and the production collector is named apt. Catches a
#       changed program.
#   test_security_scope_reports_the_security_updates_and_the_kernel  -- the installed security updates and the upgraded
#       kernel meta-package, each security, in order; no host facts. Catches a package not installed reported under the
#       security scope, an unlisted order, a wrong calls list.
#   test_other_updates_are_due_only_under_scope_all  -- vim-tiny only under all, and the seven labels in order. Catches a
#       non-security update reported under the security scope.
#   test_an_installed_kernel_upgrade_is_due_and_needs_a_reboot  -- an installed kernel image, not security, is due with
#       needs_reboot. Catches a kernel upgrade that does not ask for a reboot.
#   test_a_new_kernel_image_is_due_only_under_scope_all  -- a kernel image not installed: nothing under security, due under all.
#       Catches a new kernel image reported to an install that would not install it.
#   test_new_packages_are_not_due_under_scope_security  -- of a library, an installed security update and a new kernel image,
#       only the installed update under security; all three under all with no `from` for the new ones. Catches a security look
#       that reports a package the install never installs, so that the check after the install fails on it and the host halts.
#   test_only_new_packages_are_nothing_due_under_scope_security  -- new packages alone are nothing under security, both under
#       all. Catches a host with nothing the security install would install reported as having updates due.
#   test_debian_security_origins_are_security  -- Debian-Security origins are security; tzdata and a new kernel image only
#       under all. Catches a Debian security archive missed.
#   test_hostkeeper_own_packages_never_appear  -- never reported, though the simulation upgrades it. Catches own package due.
#   test_held_packages_never_appear  -- a kept-back package has no Inst line; lists, summary and removals are known. Catches a
#       held package reported, or its list counted unknown.
#   test_nothing_to_do_is_nothing_due  -- the simulation with nothing and an empty one give an empty section. Catches an
#       unparsed line for a quiet host.
#   test_an_unknown_line_is_counted_not_due  -- two unknown lines are counted, the known Inst line still due. Catches an
#       unknown line that ends the parse.
#   test_a_failing_update_fails_and_the_simulation_is_not_run  -- code, first error line; no simulation, no wait. Catches a
#       simulation run on a stale index.
#   test_an_update_that_times_out_fails_and_the_simulation_is_not_run  -- the deadline as the reason. Catches a hung update
#       read as success.
#   test_a_failing_simulation_fails  -- the step, the code and the first error line. Catches a failed simulation read as
#       nothing due.
#   test_the_two_steps_run_with_their_programs_and_deadlines  -- `apt-get update -qq` for 600 seconds then `apt-get --simulate
#       -qq dist-upgrade` for 300. Catches a changed deadline or arguments.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect import Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import (
    APT_GET,
    Apt,
    SIMULATE_DEADLINE_SECS,
    UPDATE_DEADLINE_SECS,
    look_apt_at_host,
    parse_apt_simulation,
)
from hostkeeper_daemon_maintenance.testing_look import describe_host, due_section, dues_eq, host_eq, section_eq
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure
from hostkeeper_proto.agent_maintenance import DueItem
from hostkeeper_steps._sys import read_text

comptime FIXTURES = "fixtures/maintenance/apt/"
comptime WAIT_SECS: UInt64 = 300

# An Ubuntu 24.04 host booted from a newer kernel series whose simulation installs two packages it does not have yet, a library
# (a security update) and a kernel image (not one), beside one installed security update; and the same once the installed
# security update is installed: the two new packages alone.
comptime ONLY_NEW = (
    "Inst libdrm-amdgpu1 (2.4.125-1ubuntu0.1~24.04.2 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])\n"
    "Inst linux-image-6.8.0-151-generic (6.8.0-151.151 Ubuntu:24.04/noble-updates [amd64])\n"
)


def _update_args() -> List[String]:
    var out: List[String] = ["update", "-qq"]
    return out^


def _simulate_args() -> List[String]:
    var out: List[String] = ["--simulate", "-qq", "dist-upgrade"]
    return out^


def _fixture(name: String) raises -> String:
    return read_text(String(FIXTURES) + name + ".txt")


# A scripted apt-get whose update succeeds and whose simulation writes `simulation`, and the collector over it.
struct Rig(Movable):
    var fake: KeyedToolRunner
    var waits: RecordedWaits
    var apt: Apt[KeyedToolRunner, RecordedWaits]

    def __init__(out self, simulation: String):
        var fake = KeyedToolRunner()
        fake.always(APT_GET, _update_args(), success(""))
        fake.always(APT_GET, _simulate_args(), success(simulation))
        var bounded = BoundedWaits(WAIT_SECS)
        self.waits = bounded.waits.copy()
        self.apt = Apt(fake.copy(), bounded.lock.copy())
        self.fake = fake^


def _own() -> List[String]:
    var own: List[String] = ["hostkeeper"]
    return own^


def _collect(apt: Apt[KeyedToolRunner, RecordedWaits], scope: Int) raises -> Section:
    return apt.collect(Look(LinuxScope(scope), _own()))


def _failure(apt: Apt[KeyedToolRunner, RecordedWaits], scope: Int) raises -> String:
    try:
        _ = _collect(apt, scope)
    except e:
        return String(e)
    raise Error("the collector succeeded, a failure was expected")


def _labels(section: Section) -> List[String]:
    var out = List[String]()
    for i in range(len(section.due)):
        out.append(section.due[i].label)
    return out^


# Whether `section` is the one that holds `due` and `unparsed` and nothing else.
def _is(section: Section, var due: List[DueItem], unparsed: UInt32 = 0) raises -> Bool:
    var expected = due_section(due^)
    expected.unparsed = unparsed
    return section_eq(section, expected)


def _no_items() -> List[DueItem]:
    return List[DueItem]()


# Proves the collector is named `apt`, the name a failed look's reason starts with.
#
# Catches a renamed collector.
def test_it_is_named_apt() raises:
    assert_equal(Rig("").apt.name(), "apt")


# Proves the host's collector is made over `/usr/bin/apt-get` (nothing is run).
#
# Catches a changed program.
def test_the_host_collector_is_apt() raises:
    assert_equal(String(APT_GET), "/usr/bin/apt-get")
    assert_equal(look_apt_at_host(WAIT_SECS).name(), "apt")


# Proves a security-only look of an Ubuntu 24.04 listing reports the installed security updates and the upgraded kernel
# meta-package, each with `security` true, in the order found; the new kernel image and modules it pulls in (not installed yet)
# are not due under that scope.
#
# Catches a package not installed reported under the security scope, a wrong order, host facts in this section.
def test_security_scope_reports_the_security_updates_and_the_kernel() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    var section = _collect(rig.apt, LinuxScope.SECURITY)
    var expected: List[DueItem] = [
        linux_item("libc6", "2.39-0ubuntu8.2", "2.39-0ubuntu8.3", True, False),
        linux_item("libc-bin", "2.39-0ubuntu8.2", "2.39-0ubuntu8.3", True, False),
        linux_item("openssl", "3.0.13-0ubuntu3.2", "3.0.13-0ubuntu3.4", True, False),
        linux_item("linux-generic", "6.8.0.41.43", "6.8.0.45.47", True, False),
    ]
    assert_true(dues_eq(section.due, expected))
    for i in range(len(section.due)):
        assert_true(section.due[i].security, section.due[i].label)
    assert_equal(section.unparsed, UInt32(0))
    assert_true(host_eq(section.host, new_host()), describe_host(section.host))
    var calls = rig.fake.calls()
    assert_equal(len(calls), 2)
    assert_true(calls[0].args == _update_args())
    assert_true(calls[1].args == _simulate_args())


# Proves an update that is not a security update is due only under scope `all`.
#
# Catches a non-security update reported under the security scope, and one left out under all.
def test_other_updates_are_due_only_under_scope_all() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    var security = _labels(_collect(rig.apt, LinuxScope.SECURITY))
    for i in range(len(security)):
        assert_false(security[i] == "vim-tiny")
    var all = _collect(rig.apt, LinuxScope.ALL)
    var labels: List[String] = [
        "libc6",
        "libc-bin",
        "openssl",
        "linux-image-6.8.0-45-generic",
        "linux-modules-6.8.0-45-generic",
        "linux-generic",
        "vim-tiny",
    ]
    assert_equal(_labels(all), labels)
    var vim = linux_item("vim-tiny", "2:9.1-1ubuntu7.2", "2:9.1-1ubuntu7.3", False, False)
    var only: List[DueItem] = [vim^]
    var seventh: List[DueItem] = [all.due[6].copy()]
    assert_true(dues_eq(seventh, only))


# Proves an installed kernel image with a newer version is due under the security scope even when it is not a security update,
# with `needs_reboot` and no `security`.
#
# Catches a kernel upgrade that does not ask for a reboot, or one left out under the security scope.
def test_an_installed_kernel_upgrade_is_due_and_needs_a_reboot() raises:
    var rig = Rig("Inst linux-image-amd64 [6.1.99-1] (6.1.106-3 Debian:12.7/stable-updates [amd64])\n")
    var section = _collect(rig.apt, LinuxScope.SECURITY)
    var expected: List[DueItem] = [linux_item("linux-image-amd64", "6.1.99-1", "6.1.106-3", False, True)]
    assert_true(dues_eq(section.due, expected))
    assert_true(section.due[0].needs_reboot)
    assert_false(section.due[0].security)


# Proves a kernel image not installed yet is due under the scope `all`, which installs it (`dist-upgrade`), needing a reboot, and
# not under the scope `security`, whose install upgrades installed packages only.
#
# Catches a new kernel image reported to an install that would not install it.
def test_a_new_kernel_image_is_due_only_under_scope_all() raises:
    var rig = Rig("Inst linux-image-6.1.0-25-amd64 (6.1.106-3 Debian:12.7/stable-updates [amd64])\n")
    assert_true(_is(_collect(rig.apt, LinuxScope.SECURITY), _no_items()))
    var expected: List[DueItem] = [linux_item("linux-image-6.1.0-25-amd64", "", "6.1.106-3", False, True)]
    assert_true(dues_eq(_collect(rig.apt, LinuxScope.ALL).due, expected))


# Proves the look of a host whose simulation installs a new library (a security update) and a new kernel image beside an
# installed security update reports, under the scope `security`, the installed security update alone, which is what that scope's
# install names; under `all` it reports all three, new ones with no `from`.
#
# Catches a security look that reports a package the install never installs, so that the check after the install fails on it and
# the host halts.
def test_new_packages_are_not_due_under_scope_security() raises:
    var rig = Rig(_fixture("ubuntu_2404_new_packages"))
    var security = _collect(rig.apt, LinuxScope.SECURITY)
    var only: List[DueItem] = [linux_item("python3-jwt", "2.7.0-1ubuntu0.4", "2.7.0-1ubuntu0.5", True, False)]
    assert_true(dues_eq(security.due, only))
    assert_equal(security.unparsed, UInt32(0))
    var all = _collect(rig.apt, LinuxScope.ALL)
    var expected: List[DueItem] = [
        linux_item("libdrm-amdgpu1", "", "2.4.125-1ubuntu0.1~24.04.2", True, False),
        linux_item("python3-jwt", "2.7.0-1ubuntu0.4", "2.7.0-1ubuntu0.5", True, False),
        linux_item("linux-image-6.8.0-151-generic", "", "6.8.0-151.151", False, True),
    ]
    assert_true(dues_eq(all.due, expected))


# Proves a simulation that installs only packages not installed yet, a security update and a kernel image, has nothing due under
# the scope `security`, and both under `all`.
#
# Catches a host with nothing the security install would install reported as having updates due, so that an update of it halts
# on `update_due`.
def test_only_new_packages_are_nothing_due_under_scope_security() raises:
    var rig = Rig(String(ONLY_NEW))
    assert_true(_is(_collect(rig.apt, LinuxScope.SECURITY), _no_items()))
    var labels: List[String] = ["libdrm-amdgpu1", "linux-image-6.8.0-151-generic"]
    assert_equal(_labels(_collect(rig.apt, LinuxScope.ALL)), labels)


# Proves a Debian 12 listing reports the installed `Debian-Security` updates as security, and a plain `stable-updates` update and
# a kernel image not installed yet only under scope `all`.
#
# Catches a Debian security archive missed, or a plain update reported as security.
def test_debian_security_origins_are_security() raises:
    var rig = Rig(_fixture("debian12_security"))
    var section = _collect(rig.apt, LinuxScope.SECURITY)
    var security: List[String] = ["libssl3", "openssl", "curl"]
    assert_equal(_labels(section), security)
    for i in range(len(section.due)):
        assert_true(section.due[i].security, section.due[i].label)
    var all = _collect(rig.apt, LinuxScope.ALL)
    var labels: List[String] = ["libssl3", "openssl", "curl", "linux-image-6.1.0-26-amd64", "tzdata"]
    assert_equal(_labels(all), labels)
    var tzdata: List[DueItem] = [linux_item("tzdata", "2024a-0+deb12u1", "2024b-0+deb12u1", False, False)]
    var fifth: List[DueItem] = [all.due[4].copy()]
    assert_true(dues_eq(fifth, tzdata))


# Proves hostkeeper's own package never appears, under either scope, though the simulation upgrades it from its own repository.
#
# Catches an own package reported due, which an update would try to install by a maintenance run.
def test_hostkeeper_own_packages_never_appear() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    var scopes: List[Int] = [LinuxScope.SECURITY, LinuxScope.ALL]
    for s in range(2):
        var labels = _labels(_collect(rig.apt, scopes[s]))
        for i in range(len(labels)):
            assert_false(labels[i] == "hostkeeper")
    var listing = parse_apt_simulation(_fixture("ubuntu_2404"))
    var seen = False
    for i in range(len(listing.updates)):
        if listing.updates[i].package == "hostkeeper":
            seen = True
    assert_true(seen, "the simulation does upgrade hostkeeper")


# Proves a package held back is never due: it is in the kept-back list of the simulation and has no `Inst` line, and the lists,
# summary and removals around it are known lines.
#
# Catches a held package reported, or the lists around it counted as unknown.
def test_held_packages_never_appear() raises:
    var rig = Rig(_fixture("debian12_held"))
    var section = _collect(rig.apt, LinuxScope.ALL)
    var labels: List[String] = ["libssl3", "openssl"]
    assert_equal(_labels(section), labels)
    assert_equal(section.unparsed, UInt32(0))


# Proves a simulation with nothing to do gives nothing due and no unparsed line.
#
# Catches an unparsed line for a quiet host.
def test_nothing_to_do_is_nothing_due() raises:
    var rig = Rig(_fixture("nothing_to_do"))
    assert_true(_is(_collect(rig.apt, LinuxScope.ALL), _no_items()))
    var quiet = Rig("")
    assert_true(_is(_collect(quiet.apt, LinuxScope.ALL), _no_items()))


# Proves a line no parser knows is counted and is not a due item, while the known `Inst` line beside it still is.
#
# Catches an unknown line that ends the parse, or one reported due.
def test_an_unknown_line_is_counted_not_due() raises:
    var rig = Rig(_fixture("unknown_line"))
    var section = _collect(rig.apt, LinuxScope.SECURITY)
    var expected: List[DueItem] = [linux_item("nano", "7.2-1", "7.2-1+deb12u1", True, False)]
    assert_true(dues_eq(section.due, expected))
    assert_equal(section.unparsed, UInt32(2))


# Proves a failing `apt-get update` fails the collector with the step, its exit code and the first line of its standard error, and
# the simulation is not run.
#
# Catches a simulation run on a stale index, and a reason without the exit code.
def test_a_failing_update_fails_and_the_simulation_is_not_run() raises:
    var fake = KeyedToolRunner()
    fake.always(
        APT_GET,
        _update_args(),
        exited(100, "", "E: Failed to fetch http://mirror.example/dists/stable/InRelease\nE: more\n"),
    )
    var bounded = BoundedWaits(WAIT_SECS)
    var apt = Apt(fake.copy(), bounded.lock.copy())
    assert_equal(
        _failure(apt, LinuxScope.ALL),
        "apt-get update failed with exit code 100: E: Failed to fetch http://mirror.example/dists/stable/InRelease",
    )
    var calls = fake.calls()
    assert_equal(len(calls), 1)
    assert_true(calls[0].args == _update_args())
    assert_equal(len(bounded.waits.waits()), 0)


# Proves an `apt-get update` that does not finish by its deadline fails the collector with the deadline as the reason, and the
# simulation is not run.
#
# Catches a hung update read as success.
def test_an_update_that_times_out_fails_and_the_simulation_is_not_run() raises:
    var fake = KeyedToolRunner()
    fake.always_failure(APT_GET, _update_args(), ToolFailure.timed_out())
    var apt = Apt(fake.copy(), BoundedWaits(WAIT_SECS).lock.copy())
    assert_equal(_failure(apt, LinuxScope.ALL), "apt-get update did not finish within its deadline")
    var calls = fake.calls()
    assert_equal(len(calls), 1)
    assert_true(calls[0].args == _update_args())


# Proves a failing simulation fails the collector with its step, exit code and first error line.
#
# Catches a failed simulation read as nothing due.
def test_a_failing_simulation_fails() raises:
    var fake = KeyedToolRunner()
    fake.always(APT_GET, _update_args(), success(""))
    fake.always(APT_GET, _simulate_args(), exited(100, "", "E: Unable to correct problems\n"))
    var apt = Apt(fake.copy(), BoundedWaits(WAIT_SECS).lock.copy())
    assert_equal(
        _failure(apt, LinuxScope.ALL),
        "apt-get dist-upgrade simulation failed with exit code 100: E: Unable to correct problems",
    )


# Proves the two steps run as the design names them: `/usr/bin/apt-get update -qq` for 600 seconds, then `/usr/bin/apt-get
# --simulate -qq dist-upgrade` for 300.
#
# Catches a changed program, argument list or deadline.
def test_the_two_steps_run_with_their_programs_and_deadlines() raises:
    var rig = Rig("")
    _ = _collect(rig.apt, LinuxScope.ALL)
    var expected = List[ToolCall]()
    expected.append(ToolCall("/usr/bin/apt-get", _update_args(), 600))
    expected.append(ToolCall("/usr/bin/apt-get", _simulate_args(), 300))
    assert_true(rig.fake.calls() == expected, "the calls of apt-get")
    assert_equal(UPDATE_DEADLINE_SECS, UInt64(600))
    assert_equal(SIMULATE_DEADLINE_SECS, UInt64(300))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
