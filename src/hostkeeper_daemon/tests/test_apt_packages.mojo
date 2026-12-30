# =============================================================================
# test_apt_packages.mojo -- the Linux host prerequisites installed from the distribution's archive: the look with `dpkg-query` and the
# install with `apt-get`, over scripted tool ports and a scripted disk.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/apt_packages_tests.rs, all eleven tests:
# the_look_reads_the_version_of_an_installed_package, every_other_status_and_an_unknown_package_are_absent,
# the_first_installed_line_gives_the_version, a_host_without_dpkg_query_fails_the_look_naming_why, a_look_that_fails_says_how,
# the_install_runs_apt_get_with_exactly_its_arguments_and_looks_again, the_install_passes_the_lock_wait_it_was_given,
# an_install_that_fails_says_why, an_installer_lock_that_is_held_or_cannot_be_opened_installs_nothing,
# an_install_the_look_does_not_confirm_is_a_failure and the_hosts_steps_are_built_without_running_anything.
#
# Not ported: none.
#
# THE MODULE THIS FILE READS IS NOT WRITTEN YET (`hostkeeper_daemon.apt_packages`, the port of src/apt_packages.rs, with the
# `FileCheck` trait of src/xcode_clt.rs). The API these tests are written against, the shape of the other ports of the package
# (`tool_runner`, `real_packages`):
#
#     comptime DPKG_QUERY = "/usr/bin/dpkg-query"
#     trait FileCheck(Copyable, Movable, Deinitable): def is_file(self, path: String) -> Bool
#     struct DiskFiles(FileCheck)                      # the disk
#     struct AptPackageError(Copyable, Equatable, Movable, Writable)     # String(error) is the reason, as the Rust Display
#     struct AptPackages[Q: ToolRunner, I: ToolRunner, F: FileCheck]:
#         var lock: String ; var lock_wait_secs: UInt64
#         def __init__(out self, var query: Q, var install: I, var files: F, lock: String, lock_wait_secs: UInt64)
#     def apt_at_host(lock: String, lock_wait_secs: UInt64) -> AptPackages[ProcessToolRunner, ProcessToolRunner, DiskFiles]
#         def check(self, package: String) raises AptPackageError -> Optional[String]
#         def install(self, package: String) raises AptPackageError -> String
#
# `check` runs `DPKG_QUERY` through the `query` runner, `install` runs `/usr/bin/env` through the `install` runner, both through
# `tool_runner.run_tool` / `exit_failure`; the installer lock is `hostkeeper_install.lock.InstallerLock`.
#
# Deviations from the Rust:
#   * `FakeToolRunner` answers in the order of the calls (`then`), not by argument list as `FakeLaunchctl` does; each test queues the
#     answers in the order its calls come, and asserts the program and the arguments of every call it made, which is what the
#     Rust keyed answers (a call with other arguments has no answer) held. A call of the fake is `ToolCall(program, args, deadline)`.
#   * The Rust test of the dpkg lock wait reads `calls[0][6]`; here the same argument is `calls[0].args[6]`.
#   * A failure is read with a helper that raises when the call succeeded (Rust's `expect_err`).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.apt_packages import DPKG_QUERY, AptPackages, FileCheck, apt_at_host
from hostkeeper_daemon.tool_runner import FakeToolRunner, ToolCall, ToolFailure, ToolOutput, ToolRunner
from hostkeeper_install.lock import InstallerLock
from hostkeeper_steps._sys import join, lstat
from hostkeeper_steps.fakes import scratch

comptime PATH_ENV = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
comptime ENV = "/usr/bin/env"


# The arguments of the look of `package`.
def _look(package: String) -> List[String]:
    var out: List[String] = ["-W", "-f", "${Status} ${Version}\\n"]
    out.append(package)
    return out^


# The arguments of the install of `package`, the dpkg lock waited for 300 seconds.
def _install_args(package: String) -> List[String]:
    var out: List[String] = [
        PATH_ENV,
        "DEBIAN_FRONTEND=noninteractive",
        "NEEDRESTART_SUSPEND=1",
        "NEEDRESTART_MODE=l",
        "/usr/bin/apt-get",
        "-o",
        "DPkg::Lock::Timeout=300",
        "-o",
        "Dpkg::Options::=--force-confdef",
        "-o",
        "Dpkg::Options::=--force-confold",
        "-qq",
        "install",
        "--yes",
        "--no-install-recommends",
    ]
    out.append(package)
    return out^


# A disk where `dpkg-query` is a file or is not.
struct Disk(FileCheck, Copyable, Movable):
    var apt: Bool

    def __init__(out self, apt: Bool):
        self.apt = apt

    def is_file(self, path: String) -> Bool:
        return self.apt and path == DPKG_QUERY


comptime Packages = AptPackages[FakeToolRunner, FakeToolRunner, Disk]


# The steps, the fakes behind them and the lock file.
struct Rig(Movable):
    var packages: Packages
    var query: FakeToolRunner
    var install: FakeToolRunner
    var lock: String

    def __init__(out self, name: String, apt: Bool = True, lock_wait_secs: UInt64 = 300) raises:
        var dir = scratch(test_tmpdir(), name)
        self.lock = join(dir, "installer.lock")
        self.query = FakeToolRunner()
        self.install = FakeToolRunner()
        self.packages = Packages(self.query.copy(), self.install.copy(), Disk(apt), self.lock, lock_wait_secs)


# Whether the call `call` ran `program` with exactly `args`.
def _is(call: ToolCall, program: String, args: List[String]) -> Bool:
    return call.program == program and call.args == args


# The reason `check` fails with; a call that did not fail stops the test.
def _check_failure(rig: Rig, package: String) raises -> String:
    try:
        _ = rig.packages.check(package)
    except e:
        return String(e)
    raise Error("check of " + package + " succeeded, a failure was expected")


# The reason `install` fails with; a call that did not fail stops the test.
def _install_failure[
    Q: ToolRunner, I: ToolRunner, F: FileCheck
](packages: AptPackages[Q, I, F], package: String) raises -> String:
    try:
        _ = packages.install(package)
    except e:
        return String(e)
    raise Error("install of " + package + " succeeded, a failure was expected")


# Proves the look runs `dpkg-query -W -f '${Status} ${Version}\n' <package>` and reads an installed package's version from its line.
def test_the_look_reads_the_version_of_an_installed_package() raises:
    var rig = Rig("apt-look-installed")
    rig.query.always(ToolOutput.success("install ok installed 1.14.1-1\n"))
    assert_equal(rig.packages.check("crun").value(), "1.14.1-1")
    var calls = rig.query.calls()
    assert_equal(len(calls), 1)
    assert_true(_is(calls[0], DPKG_QUERY, _look("crun")))


# Proves every status but `install ok installed` is the package absent: removed with its configuration kept, half installed, unpacked,
# known and never installed, no line at all, and a status that only starts with the installed one; and that `dpkg-query` exiting 1
# (no such package) is the package absent too.
#
# Catches: a package half installed or removed taken as present, so it is never installed.
def test_every_other_status_and_an_unknown_package_are_absent() raises:
    var rig = Rig("apt-look-absent")
    var texts: List[String] = [
        "deinstall ok config-files 1.14.1-1\n",
        "install ok half-configured 1.14.1-1\n",
        "install ok unpacked 1.14.1-1\n",
        "unknown ok not-installed \n",
        "",
        "install ok installedx 1.0\n",
    ]
    for index in range(len(texts)):
        rig.query.always(ToolOutput.success(texts[index]))
        assert_false(Bool(rig.packages.check("p" + String(index))), texts[index])
    rig.query.always(ToolOutput.exit(1, "dpkg-query: no packages found matching crun\n"))
    assert_false(Bool(rig.packages.check("crun")))


# Proves a package installed for two architectures is present with the version of its first installed line, and an installed line with
# no version is present with an empty one.
def test_the_first_installed_line_gives_the_version() raises:
    var rig = Rig("apt-look-multiarch")
    rig.query.always(
        ToolOutput.success(
            "deinstall ok config-files 3.13.0-1\ninstall ok installed 3.14.0-1\ninstall ok installed 3.14.0-2\n"
        )
    )
    assert_equal(rig.packages.check("fuse3").value(), "3.14.0-1")
    rig.query.always(ToolOutput.success("install ok installed\n"))
    assert_equal(rig.packages.check("uidmap").value(), "")


# Proves a host with no `dpkg-query` fails the look with a reason that says why, and runs no program.
def test_a_host_without_dpkg_query_fails_the_look_naming_why() raises:
    var rig = Rig("apt-look-no-apt", False)
    assert_equal(
        _check_failure(rig, "nftables"),
        "this host has no /usr/bin/dpkg-query: nftables is a package of the distribution's archive, installed with apt, and this host"
        " has no apt to install it with",
    )
    assert_equal(len(rig.query.calls()), 0)


# Proves a look that exits with another code fails with the step, the code and the first line of its standard error; one that cannot
# start, or runs past its deadline, fails saying so.
def test_a_look_that_fails_says_how() raises:
    var rig = Rig("apt-look-fails")
    rig.query.then(ToolOutput.exit(2, "dpkg-query: error: bad\nmore\n"))
    rig.query.then_failure(ToolFailure.spawn("Permission denied (os error 13)"))
    rig.query.then_failure(ToolFailure.timed_out())
    rig.query.then(ToolOutput.signaled())
    var reasons = List[String]()
    for _ in range(4):
        reasons.append(_check_failure(rig, "crun"))
    assert_equal(len(reasons), 4)
    assert_equal(reasons[0], "dpkg-query -W failed with exit code 2: dpkg-query: error: bad")
    assert_equal(reasons[1], "dpkg-query -W could not be run: Permission denied (os error 13)")
    assert_equal(reasons[2], "dpkg-query -W did not finish within its deadline")
    assert_equal(reasons[3], "dpkg-query -W was ended by a signal")


# Proves the install runs `apt-get install --yes --no-install-recommends <package>` through `env` with the maintenance install's
# environment, keeping the host's configuration files and waiting for the dpkg lock as the daemon's flag says, then looks again and
# returns the version found; and that the installer lock is free again after it.
def test_the_install_runs_apt_get_with_exactly_its_arguments_and_looks_again() raises:
    var rig = Rig("apt-install")
    rig.install.always(ToolOutput.success(""))
    rig.query.always(ToolOutput.success("install ok installed 1.8.19-7\n"))
    assert_equal(rig.packages.install("ipmitool"), "1.8.19-7")
    var ran = rig.install.calls()
    assert_equal(len(ran), 1)
    assert_true(_is(ran[0], ENV, _install_args("ipmitool")))
    var looked = rig.query.calls()
    assert_equal(len(looked), 1)
    assert_true(_is(looked[0], DPKG_QUERY, _look("ipmitool")))
    var free = InstallerLock(rig.lock).try_hold()
    assert_true(Bool(free), "the lock is let go after the install")


# Proves the dpkg lock wait the install passes is the daemon's own: 0 seconds gives `DPkg::Lock::Timeout=0`.
def test_the_install_passes_the_lock_wait_it_was_given() raises:
    var rig = Rig("apt-install-wait", True, 0)
    try:
        _ = rig.packages.install("crun")
    except:
        pass
    var calls = rig.install.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].args[6], "DPkg::Lock::Timeout=0")


# Proves an install whose `apt-get` cannot start, or fails, gives the step's reason and runs no look after it; one that found the
# package manager's lock held says so first.
def test_an_install_that_fails_says_why() raises:
    var rig = Rig("apt-install-fails")
    rig.install.then_failure(ToolFailure.timed_out())
    rig.install.then(ToolOutput.exit(100, "E: Unable to locate package crun\n"))
    rig.install.then(
        ToolOutput.exit(100, "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 7 (apt)\n")
    )
    var reasons = List[String]()
    for _ in range(3):
        reasons.append(_install_failure(rig.packages, "crun"))
    assert_equal(reasons[0], "apt-get install did not finish within its deadline")
    assert_equal(reasons[1], "apt-get install failed with exit code 100: E: Unable to locate package crun")
    assert_equal(
        reasons[2],
        "the package manager's lock is held: apt-get install failed with exit code 100: E: Could not get lock"
        " /var/lib/dpkg/lock-frontend. It is held by process 7 (apt)",
    )
    assert_equal(len(rig.query.calls()), 0)


# Proves an installer lock held by another install fails the install at once, with no program run, and a lock file that cannot be
# opened fails it saying so.
def test_an_installer_lock_that_is_held_or_cannot_be_opened_installs_nothing() raises:
    var rig = Rig("apt-install-locked")
    var held = InstallerLock(rig.lock).hold()
    assert_equal(
        _install_failure(rig.packages, "crun"),
        "the installer lock is held: another install runs on the host",
    )
    _ = held^
    assert_equal(len(rig.install.calls()), 0)

    var dir = scratch(test_tmpdir(), "apt-install-no-lock")
    var packages = Packages(
        FakeToolRunner(), FakeToolRunner(), Disk(True), join(join(dir, "missing"), "installer.lock"), 300
    )
    var why = _install_failure(packages, "crun")
    assert_true(why.startswith("the installer lock: "), why)


# Proves an install that exits 0 after which the look finds no package, or fails, is a failure.
def test_an_install_the_look_does_not_confirm_is_a_failure() raises:
    var rig = Rig("apt-install-unconfirmed")
    rig.install.always(ToolOutput.success(""))
    rig.query.then(ToolOutput.exit(1, "dpkg-query: no packages found matching crun\n"))
    rig.query.then(ToolOutput.exit(2, "dpkg-query: error: broken\n"))
    assert_equal(_install_failure(rig.packages, "crun"), "crun is not installed after apt-get install")
    assert_equal(
        _install_failure(rig.packages, "crun"), "dpkg-query -W failed with exit code 2: dpkg-query: error: broken"
    )


# Proves the host's steps are built over the host's programs without running any.
def test_the_hosts_steps_are_built_without_running_anything() raises:
    var dir = scratch(test_tmpdir(), "apt-at-host")
    var lock = join(dir, "installer.lock")
    var packages = apt_at_host(lock, 300)
    assert_equal(packages.lock, lock)
    assert_equal(packages.lock_wait_secs, UInt64(300))
    assert_false(Bool(lstat(lock)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
