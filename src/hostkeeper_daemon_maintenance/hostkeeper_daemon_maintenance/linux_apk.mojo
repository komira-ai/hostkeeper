# =============================================================================
# linux_apk.mojo -- the apk upgrader of the maintenance hook's `linux` kind, on an Alpine host.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/apk.rs (lines 1-139, less its tests). `apk update -q`, then the installed
# packages with a newer version (`apk version -l <`, parsed by `parse_apk_version`), then the pin of the own packages the listing shows
# (`apk add -q name=installed-version`, in the listing's order: apk has no hold), then the upgrade: every package for the scope all,
# the kernel packages (`APK_KERNELS`, not own) named for the scope security, and nothing when there is none (apk has no security
# origin). A configuration file the host changed is kept, the package's own is written as `.apk-new`. Every run that takes the
# database lock passes `--wait <lock wait>`; the listing takes no lock and passes none.
#
# Per call (program `APK`, deadline seconds; L = lock wait): update (600 + L); listing (300 + L); pin and upgrade (3600 + L).
#
# Deviations from the Rust: one runner, program and deadline per call (linux.mojo, D1); `ApkUpgrade::at_host` is `apk_at_host`, over
# `ProcessToolRunner.in_c_locale()` (D2).
# =============================================================================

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
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import APK, APK_KERNELS, parse_apk_version
from hostkeeper_daemon_maintenance.texts import contains_name
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


struct ApkUpgrade[T: ToolRunner](Upgrader, Copyable, Movable):
    """The installer of an Alpine host."""

    var tool: Self.T
    """Runs `apk`."""
    var lock_wait_secs: UInt64
    """How long a run waits for the database lock, and the wait added to each deadline."""

    def __init__(out self, var tool: Self.T, lock_wait_secs: UInt64):
        """An installer running `apk` through `tool`; `lock_wait_secs` is how long a run waits for the database lock."""
        self.tool = tool^
        self.lock_wait_secs = lock_wait_secs

    def name(self) -> String:
        return "apk"

    def upgrade(self, upgrade: Upgrade) raises KindError:
        try:
            self._apply(upgrade)
        except why:
            raise install_failed(why)

    def _locked(self, rest: List[String]) -> List[String]:
        """The arguments of a run that takes the lock: `--wait`, the wait, then `rest`."""
        var args = List[String]()
        args.append("--wait")
        args.append(String(self.lock_wait_secs))
        for i in range(len(rest)):
            args.append(rest[i])
        return args^

    def _step(self, what: String, args: List[String], deadline_secs: UInt64) raises String:
        """Runs `apk` with `args` and needs exit 0; the reason otherwise."""
        _ = listing(self.tool, what, APK, args, _accepted(), with_lock(deadline_secs, self.lock_wait_secs))

    def _apply(self, upgrade: Upgrade) raises String:
        var update = List[String]()
        update.append("update")
        update.append("-q")
        self._step("apk update", self._locked(update), REFRESH_DEADLINE_SECS)

        var version = List[String]()
        version.append("version")
        version.append("-l")
        version.append("<")
        var listed = listing(
            self.tool, "apk version", APK, version, _accepted(), with_lock(LIST_DEADLINE_SECS, self.lock_wait_secs)
        )
        var parsed = parse_apk_version(listed[1])

        var pins = List[String]()
        for i in range(len(parsed.updates)):
            ref entry = parsed.updates[i]
            if contains_name(upgrade.own_packages, entry.name):
                pins.append(entry.name + "=" + entry.from_)
        if len(pins) > 0:
            var add = List[String]()
            add.append("add")
            add.append("-q")
            var args = self._locked(add)
            for i in range(len(pins)):
                args.append(pins[i])
            self._step("apk add (pin)", args, INSTALL_DEADLINE_SECS)

        var upgrade_args = List[String]()
        upgrade_args.append("upgrade")
        upgrade_args.append("-q")
        var args = self._locked(upgrade_args)
        if upgrade.scope != LinuxScope(LinuxScope.ALL):
            var known = APK_KERNELS()
            var named = 0
            for i in range(len(parsed.updates)):
                ref entry = parsed.updates[i]
                if contains_name(known, entry.name) and not contains_name(upgrade.own_packages, entry.name):
                    args.append(entry.name)
                    named += 1
            if named == 0:
                return
        self._step("apk upgrade", args, INSTALL_DEADLINE_SECS)


def apk_at_host(lock_wait_secs: UInt64) -> ApkUpgrade[ProcessToolRunner]:
    """The installer of this host: `APK`, each step with its deadline and `lock_wait_secs` on top of it."""
    return ApkUpgrade[ProcessToolRunner](ProcessToolRunner.in_c_locale(), lock_wait_secs)
