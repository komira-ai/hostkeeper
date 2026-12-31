# =============================================================================
# linux_apt.mojo -- the apt upgrader of the maintenance hook's `linux` kind: refresh, simulate, hold what hostkeeper installs, install the run's scope.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/apt.rs (lines 1-210, less its tests). On a Debian or Ubuntu host: `apt-get
# update`, `apt-get --simulate -qq dist-upgrade` (parsed by `parse_apt_simulation`, as the look does), `apt-mark hold` of the own
# packages the simulation would move, then the install of the scope: `dist-upgrade` for all, `install --only-upgrade <names>` for
# security, where the names are `security_names` (the updates the look makes due under that scope, each once, as apt printed them) and
# nothing runs when there are none. Every `apt-get` keeps the host's configuration files (`--force-confdef --force-confold`) and waits
# for the dpkg lock itself (`DPkg::Lock::Timeout=<lock wait>`); `apt-mark` has no lock timeout, so a hold that finds the lock held fails
# at once. Only the install runs package scripts, so only it goes through `/usr/bin/env` with `scripts_env()`.
#
# Per call (program, deadline seconds; L = the lock wait, `with_lock`): update (apt-get, 600 + L); simulation (apt-get, 300 + L); hold
# (apt-mark, 300 + L); install (env, 3600 + L).
#
# Deviations from the Rust:
#   * one runner `T` for the four programs, the program and deadline passed with each call (linux.mojo, D1); `AptUpgrade::at_host` is
#     the free function `apt_at_host`, over `ProcessToolRunner.in_c_locale()` (D2);
#   * `SCRIPTS_ENV` (a four-element array) is the function `scripts_env()`, as no list is a comptime value;
#   * the environment of the child is the daemon's less the service manager's, plus the four variables of the install on `env`'s
#     argument list (D7);
#   * these steps use the plain `listing` (no wait on a held lock between tries), as the Rust does.
# =============================================================================

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import (
    INSTALL_DEADLINE_SECS,
    LIST_DEADLINE_SECS,
    REFRESH_DEADLINE_SECS,
    Upgrade,
    Upgrader,
    install_failed,
    with_lock,
    without_arch,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import APT_GET, AptUpdate, parse_apt_simulation
from hostkeeper_daemon_maintenance.texts import contains_name, name_set
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime APT_MARK: String = "/usr/bin/apt-mark"
"""The program that marks the packages hostkeeper installs as held."""

comptime ENV: String = "/usr/bin/env"
"""The program that gives the install its environment on its argument list."""


def scripts_env() -> List[String]:
    """The environment of the install, which runs package scripts: a fixed `PATH` (`dpkg` looks for `ldconfig` and
    `start-stop-daemon` on it); `DEBIAN_FRONTEND=noninteractive`, so that no script asks a question; `NEEDRESTART_SUSPEND=1`, which
    needrestart's apt hook reads as "do not run", so it does not restart the services whose binaries the install replaced while the
    update drains one of them and starts another; and `NEEDRESTART_MODE=l`, so that a needrestart that runs all the same lists what
    it would restart and restarts nothing."""
    var out = List[String]()
    out.append("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
    out.append("DEBIAN_FRONTEND=noninteractive")
    out.append("NEEDRESTART_SUSPEND=1")
    out.append("NEEDRESTART_MODE=l")
    return out^


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


def _refresh_args(lock: String) -> List[String]:
    var out = List[String]()
    out.append("-o")
    out.append(lock)
    out.append("update")
    out.append("-qq")
    return out^


def _simulate_args(lock: String) -> List[String]:
    var out = List[String]()
    out.append("-o")
    out.append(lock)
    out.append("--simulate")
    out.append("-qq")
    out.append("dist-upgrade")
    return out^


def _install_args(lock: String) -> List[String]:
    """The environment, `apt-get` and its options, the arguments `env` is given before the verb."""
    var out = scripts_env()
    out.append(APT_GET)
    out.append("-o")
    out.append(lock)
    out.append("-o")
    out.append("Dpkg::Options::=--force-confdef")
    out.append("-o")
    out.append("Dpkg::Options::=--force-confold")
    out.append("-qq")
    out.append("-y")
    return out^


struct AptUpgrade[T: ToolRunner](Upgrader, Copyable, Movable):
    """The apt upgrader."""

    var tool: Self.T
    """Runs `apt-get`, `apt-mark` and `env`."""
    var lock_wait_secs: UInt64
    """The dpkg lock timeout of each `apt-get`, and the lock wait added to each deadline."""

    def __init__(out self, var tool: Self.T, lock_wait_secs: UInt64):
        """An upgrader running its programs through `tool`; each `apt-get` is given `lock_wait_secs` as its dpkg lock timeout."""
        self.tool = tool^
        self.lock_wait_secs = lock_wait_secs

    def name(self) -> String:
        return "apt"

    def upgrade(self, upgrade: Upgrade) raises KindError:
        try:
            self._steps(upgrade)
        except why:
            raise install_failed(why)

    def _lock_option(self) -> String:
        """The option that makes `apt-get` wait for the dpkg lock."""
        return "DPkg::Lock::Timeout=" + String(self.lock_wait_secs)

    def _steps(self, upgrade: Upgrade) raises String:
        """The steps of the install; the reason of the first that did not succeed."""
        var lock = self._lock_option()
        _ = listing(
            self.tool,
            "apt-get update",
            APT_GET,
            _refresh_args(lock),
            _accepted(),
            with_lock(REFRESH_DEADLINE_SECS, self.lock_wait_secs),
        )
        var simulated = listing(
            self.tool,
            "apt-get dist-upgrade simulation",
            APT_GET,
            _simulate_args(lock),
            _accepted(),
            with_lock(LIST_DEADLINE_SECS, self.lock_wait_secs),
        )
        var parsed = parse_apt_simulation(simulated[1])

        var held = moving_own(parsed.updates, upgrade.own_packages)
        if len(held) > 0:
            # apt-mark has no lock timeout of its own; a held lock fails the hold at once.
            var args = List[String]()
            args.append("hold")
            for i in range(len(held)):
                args.append(held[i])
            _ = listing(
                self.tool,
                "apt-mark hold",
                APT_MARK,
                args,
                _accepted(),
                with_lock(LIST_DEADLINE_SECS, self.lock_wait_secs),
            )

        var names = security_names(parsed.updates, upgrade.own_packages)
        var args = _install_args(lock)
        var what: String
        if upgrade.scope == LinuxScope(LinuxScope.ALL):
            # dist-upgrade keeps back the held packages, so the own packages stay where they are.
            args.append("dist-upgrade")
            what = "apt-get dist-upgrade"
        else:
            if len(names) == 0:
                return
            args.append("install")
            args.append("--only-upgrade")
            for i in range(len(names)):
                args.append(names[i])
            what = "apt-get install"
        _ = listing(
            self.tool,
            what,
            ENV,
            args,
            _accepted(),
            with_lock(INSTALL_DEADLINE_SECS, self.lock_wait_secs),
        )


def apt_at_host(lock_wait_secs: UInt64) -> AptUpgrade[ProcessToolRunner]:
    """The upgrader of this host: `APT_GET`, `APT_MARK` and `ENV`, each bounded by its step's deadline plus `lock_wait_secs`."""
    return AptUpgrade[ProcessToolRunner](ProcessToolRunner.in_c_locale(), lock_wait_secs)


def moving_own(updates: List[AptUpdate], own: List[String]) -> List[String]:
    """The names, without architecture, sorted and each once, of the own packages the simulation would move."""
    var names = List[String]()
    for i in range(len(updates)):
        var name = without_arch(updates[i].package)
        if contains_name(own, name):
            names.append(name^)
    return name_set(names)


def security_names(updates: List[AptUpdate], own: List[String]) -> List[String]:
    """The packages `install --only-upgrade` is given for the security scope: the updates of the simulation the look makes due under
    that scope (`AptUpdate.is_due`: the installed packages that are security updates or kernels and are not own packages), in the
    simulation's order, each once and named as apt printed it. So what the look and the check after the install report due is what
    this install names. A package not yet installed (a new `linux-image-<version>`, a new library) is not named and not due: apt
    installs it only as a dependency of a named package whose new version needs it."""
    var look = Look(LinuxScope(LinuxScope.SECURITY), own.copy())
    var names = List[String]()
    for i in range(len(updates)):
        if updates[i].is_due(look) and not contains_name(names, updates[i].package):
            names.append(updates[i].package.copy())
    return names^
