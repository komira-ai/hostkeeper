# =============================================================================
# apt_packages.mojo -- the Linux host prerequisites installed from the distribution's archive: the look with `dpkg-query` and the
# install with `apt-get`, as root, through a port for each program and one for the file the look asks about.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/apt_packages.rs and of the `FileCheck` trait of src/xcode_clt.rs.
#
# Look (`AptPackages.check()`): a host with no `DPKG_QUERY` has no apt to install from, and the look fails saying so. Otherwise
# `dpkg-query -W -f '${Status} ${Version}\n' <package>`: exit 0 and a line whose status is `install ok installed` is the package
# present, the rest of that line its version; exit 0 with no such line and exit 1 are the package absent; anything else is an error.
#
# Install (`AptPackages.install()`): under the installer lock, taken without waiting (a lock held is a failure), then `apt-get
# install --yes --no-install-recommends <package>` through `/usr/bin/env` with the environment of the maintenance install, keeping
# the host's configuration files and waiting for the dpkg lock as many seconds as the daemon's flag says; then the look, still
# under the lock, must find the package.
#
# Deviations from the Rust:
#   * The ports are type parameters (`ToolRunner` for the two programs, `FileCheck` for the disk), not boxed traits; the deadline
#     of each program is passed with each call (the Rust runner holds it): the look gets `LOOK_DEADLINE_SECS`, the install
#     `INSTALL_DEADLINE_SECS` plus the lock wait.
#   * `AptPackages.at_host()` of the Rust is the function `apt_at_host()` here, since a static method of a generic struct cannot
#     name the types of its other instantiation; `HostPackages` is its type, and `DiskFiles` is the disk (`HostFiles` of the Rust).
#   * The constants of the maintenance modules this file reads (`ENV`, `SCRIPTS_ENV`, `APT_GET`, `INSTALL_DEADLINE`) are declared
#     here, the one place this build reads them; the busy needles are those of `hostkeeper_install.apt_parse`.
# =============================================================================

from hostkeeper_install.apt_parse import BUSY
from hostkeeper_install.lock import Held, InstallerLock
from hostkeeper_install._text import lines, trim
from hostkeeper_install._sys import is_file as _is_file

from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolOutput, ToolRunner, exit_failure, run_tool

comptime DPKG_QUERY = "/usr/bin/dpkg-query"
"""The tool that reads the installed packages."""

comptime ENV = "/usr/bin/env"
comptime APT_GET = "/usr/bin/apt-get"
comptime _PATH_ENV = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
comptime _INSTALLED = "install ok installed"
comptime LOOK_DEADLINE_SECS: UInt64 = 60
"""The longest `dpkg-query` runs."""
comptime INSTALL_DEADLINE_SECS: UInt64 = 3600
"""The longest an install runs, on top of the wait for the dpkg lock."""


trait FileCheck(Copyable, Deinitable, Movable):
    """The files the look asks about."""

    def is_file(self, path: String) -> Bool:
        """Whether `path` is a regular file."""
        ...


struct DiskFiles(FileCheck, Copyable, Movable):
    """The disk of the host."""

    def __init__(out self):
        pass

    def is_file(self, path: String) -> Bool:
        return _is_file(path)


struct AptPackageError(Copyable, Equatable, Movable, Writable):
    """Why a package could not be looked for or installed: the step, and why it failed."""

    var reason: String

    def __init__(out self, reason: String):
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


def _run[
    T: ToolRunner
](tool: T, what: String, program: String, args: List[String], deadline_secs: UInt64) raises AptPackageError -> ToolOutput:
    """`run_tool`, its failure as the error of this module."""
    try:
        return run_tool(tool, what, program, args, deadline_secs)
    except reason:
        raise AptPackageError(reason)


def _lock_held(code: Optional[Int], text: String) -> Bool:
    """Whether an `apt-get` run that did not exit 0 found a lock held."""
    if code and code.value() == 0:
        return False
    var needles = BUSY()
    for i in range(len(needles)):
        if needles[i] in text:
            return True
    return False


def _installed_version(text: String) -> Optional[String]:
    """The version of the first line of the look whose status is installed, trimmed; none when no line is."""
    var all = lines(text)
    for i in range(len(all)):
        var line = all[i]
        if line.startswith(_INSTALLED):
            var rest = String(line.removeprefix(_INSTALLED))
            if rest.byte_length() == 0 or rest.startswith(" "):
                return Optional[String](trim(rest))
    return None


struct AptPackages[Q: ToolRunner, I: ToolRunner, F: FileCheck](Movable):
    """The distribution's packages of a Linux host, over a port for each program."""

    var query: Self.Q
    """`dpkg-query`, for the look."""
    var install_tool: Self.I
    """`env`, which runs `apt-get install` with the environment of the maintenance install."""
    var files: Self.F
    """The files the look asks about."""
    var lock: String
    """The installer lock's file."""
    var lock_wait_secs: UInt64
    """The seconds `apt-get` waits at most for the dpkg lock."""

    def __init__(out self, var query: Self.Q, var install: Self.I, var files: Self.F, lock: String, lock_wait_secs: UInt64):
        self.query = query^
        self.install_tool = install^
        self.files = files^
        self.lock = lock.copy()
        self.lock_wait_secs = lock_wait_secs

    def check(self, package: String) raises AptPackageError -> Optional[String]:
        """The version of `package` when it is installed, none when it is not; an error when the host has no `dpkg-query`, or it
        does not run or fails."""
        if not self.files.is_file(DPKG_QUERY):
            raise AptPackageError(
                "this host has no "
                + DPKG_QUERY
                + ": "
                + package
                + " is a package of the distribution's archive, installed with apt, and this host has no apt to install it with"
            )
        var args: List[String] = ["-W", "-f", "${Status} ${Version}\\n"]
        args.append(package)
        var got = _run(self.query, "dpkg-query -W", DPKG_QUERY, args, LOOK_DEADLINE_SECS)
        if not got.code:
            raise AptPackageError(exit_failure("dpkg-query -W", got, True))
        var code = got.code.value()
        if code == 0:
            return _installed_version(got.stdout_text())
        if code == 1:
            return None
        raise AptPackageError(exit_failure("dpkg-query -W", got, True))

    def install(self, package: String) raises AptPackageError -> String:
        """Installs `package` under the installer lock and returns its version; an error when the lock is held or cannot be taken,
        `apt-get` does not run or fails, or the look after the install does not find the package."""
        var taken = Optional[Held]()
        try:
            taken = InstallerLock(self.lock).try_hold()
        except error:
            raise AptPackageError("the installer lock: " + String(error))
        if not taken:
            raise AptPackageError("the installer lock is held: another install runs on the host")
        var held = taken.take()
        var args: List[String] = [
            _PATH_ENV,
            "DEBIAN_FRONTEND=noninteractive",
            "NEEDRESTART_SUSPEND=1",
            "NEEDRESTART_MODE=l",
            APT_GET,
            "-o",
            "DPkg::Lock::Timeout=" + String(self.lock_wait_secs),
            "-o",
            "Dpkg::Options::=--force-confdef",
            "-o",
            "Dpkg::Options::=--force-confold",
            "-qq",
            "install",
            "--yes",
            "--no-install-recommends",
        ]
        args.append(package)
        var got = _run(self.install_tool, "apt-get install", ENV, args, INSTALL_DEADLINE_SECS + self.lock_wait_secs)
        if not (got.code and got.code.value() == 0):
            var failure = exit_failure("apt-get install", got, True)
            if _lock_held(got.code, got.stderr_text()):
                raise AptPackageError("the package manager's lock is held: " + failure)
            raise AptPackageError(failure)
        var found = self.check(package)
        _ = held^
        if found:
            return found.value()
        raise AptPackageError(package + " is not installed after apt-get install")


comptime HostPackages = AptPackages[ProcessToolRunner, ProcessToolRunner, DiskFiles]
"""The steps over the host's own programs and files."""


def apt_at_host(lock: String, lock_wait_secs: UInt64) -> HostPackages:
    """The steps over the host's own programs and files, under the installer lock `lock`."""
    return HostPackages(ProcessToolRunner(), ProcessToolRunner(), DiskFiles(), lock, lock_wait_secs)
