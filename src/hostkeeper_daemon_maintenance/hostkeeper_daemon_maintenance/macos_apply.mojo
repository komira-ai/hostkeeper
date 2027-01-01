# =============================================================================
# macos_apply.mojo -- the apply and the check of the `macos` kind on a Mac, on the order's path `install` alone.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos/apply.rs (docs/design/maintenance-updates.md, sections 5.2 step 3,
# 5.5 "The daemon installs it" and 5.6). The path `wait` (device management installs the update) is not built, and on it, as on an
# order that names no path, `cutover`, the restart and `verify` fail `macos_path_not_built` before they read or run anything
# (`after_reboot` only reads `sw_vers`).
#
# `cutover` installs nothing; it makes sure the install can run, chooses it and keeps the choice (`macos_plan`), and answers
# `Cutover.reboot_needed()`. In order:
#
# 1. The update account's file (`UPDATE_ACCOUNT_FILE`, root's, mode 0600), read and checked before any Apple program runs: a file
#    that is wrong fails `update_account_refused`.
# 2. FileVault (`macos_filevault`): off, the install restarts the Mac itself; on, the update account must be a FileVault user
#    (`fdesetup list`) and `fdesetup supportsauthrestart` must say `true`, and the install then runs without `--restart` and is
#    followed by `fdesetup authrestart`; anything else, or a password a property list cannot carry, fails `filevault_not_ready` before
#    anything is listed.
# 3. What the Mac runs (`sw_vers`) and what Apple offers it now (`softwareupdate --list`, and `--list-full-installers` only when the
#    order's `macos_major` allows it), chosen as the stage chose (`macos_stage`): with an upgrade allowed and offered, the newest full
#    installer of a higher major, whose app the stage fetched into `/Applications` (exactly one `Install macOS *.app` with its
#    `startosinstall`, or `macos_installer_not_found`), and the build its listing gives; otherwise the newest macOS update of the
#    running major, by its label, and the build its label ends with (`<title>-<build>`). Nothing offered fails
#    `macos_update_not_listed`. A major upgrade chosen on a Mac with FileVault on fails `filevault_not_ready`.
# 4. The plan written, durably, in the run's directory (`macos_plan_failed` when it cannot be).
#
# The restart (`Apply.install`, the kind's `restart`), which the hook runs only after it recorded the reboot under way, and again in
# place of a reboot asked in the boot the Mac still runs: the update account read again (refused as above), the plan read, then the
# install with the account's password and a newline on the program's standard input alone (`UpdateAccount.run(...)`): a minor update by
# `softwareupdate --install <label> --agree-to-license --restart --user <account> --stdinpass`, a major upgrade by the installer app's
# `Contents/Resources/startosinstall --agreetolicense --nointeraction --user <account> --stdinpass`; each restarts the Mac itself. On a
# plan with FileVault on, the minor update's arguments are the same without `--restart`, and once it exited 0 `fdesetup authrestart
# -inputplist` runs with the account's name and password in a property list on its standard input alone; the list is made before the
# install runs, so a password it cannot carry fails `filevault_not_ready` with nothing installed. A program that does not run, is killed
# at `INSTALL_DEADLINE_SECS` or exits non-zero fails `macos_install_failed` (`filevault_authrestart_failed` for the authenticated
# restart), whose detail, like the one line said of the call, names the step and the exit code alone.
#
# `after_reboot` answers the build `sw_vers` reports. `verify` reads the plan, fails `macos_build_not_target` unless `sw_vers` reports
# its build, and only then removes a major upgrade's installer app (one already gone is removed; `macos_installer_not_removed` when it
# cannot be).
#
# Failure. Every failure of these steps is `KindError.failed`: the Mac is drained, and the run halts there (section 5.4). No detail
# holds the password: the account's file is named by its path and its problem alone, a program by its step and exit code, and neither
# the plan nor any error holds it or the property list.
#
# Deviations from the Rust:
#   * the looks run through the package's `ToolRunner`, the installs through `Installers` (see `macos_installers`), the log is the
#     `Say` of `hostkeeper_daemon_mac` (`StderrSay` on a Mac: the hook's standard error, which the daemon logs under the step's unit);
#   * the update account's file is `UpdateAccountFile` (the Rust's `AccountFile`, which `look_account` also names);
#   * the installer app is removed by `remove_tree`, which finds nothing there fine and does not report a removal it could not look
#     at.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_daemon_mac.say import Say, StderrSay
from hostkeeper_daemon_mac.update_account import ROOT_UID, UPDATE_ACCOUNT_FILE, UpdateAccount
from hostkeeper_steps._sys import remove_tree

from hostkeeper_daemon_maintenance.collect import APPLICATIONS
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.look_macos import parse_sw_vers
from hostkeeper_daemon_maintenance.look_softwareupdate import (
    ListedUpdate,
    MACOS_TITLE,
    SoftwareUpdateListing,
    major_of,
    parse_softwareupdate_list,
)
from hostkeeper_daemon_maintenance.mac_tools import LIST_DEADLINE_SECS, LOOK_DEADLINE_SECS, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.macos_filevault import (
    REASON_FILEVAULT_NOT_READY,
    Restart,
    RestartPlist,
    authrestart,
    failed,
    look_failed,
    restart_of,
)
from hostkeeper_daemon_maintenance.macos_installers import BoundInstaller, HostInstallers, Installers
from hostkeeper_daemon_maintenance.macos_plan import APP_SUFFIX, Install, Plan, PlanFile, installer_name
from hostkeeper_daemon_maintenance.macos_stage import newest_upgrade
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner
from hostkeeper_daemon_maintenance.versions import compare_versions
from hostkeeper_daemon_maintenance.words import words

comptime REASON_PATH_NOT_BUILT = "macos_path_not_built"
"""The reason of an order whose macOS path is not `install`."""
comptime REASON_ACCOUNT_REFUSED = "update_account_refused"
"""The reason of an update-account file that is missing or wrong."""
comptime REASON_NOT_LISTED = "macos_update_not_listed"
"""The reason of a Mac offered no macOS update and no upgrade the order allows."""
comptime REASON_TARGET_UNKNOWN = "macos_target_unknown"
"""The reason of an update whose target build cannot be told."""
comptime REASON_INSTALLER_NOT_FOUND = "macos_installer_not_found"
"""The reason of a major upgrade with not exactly one installer app to run."""
comptime REASON_PLAN_FAILED = "macos_plan_failed"
"""The reason of an install plan that could not be written or read."""
comptime REASON_INSTALL_FAILED = "macos_install_failed"
"""The reason of an install that did not run or did not succeed."""
comptime REASON_NOT_TARGET = "macos_build_not_target"
"""The reason of a Mac that does not run the target build."""
comptime REASON_INSTALLER_NOT_REMOVED = "macos_installer_not_removed"
"""The reason of an installer app that could not be removed."""
comptime INSTALL_DEADLINE_SECS: UInt64 = 3 * 60 * 60
"""How long an install may run before it restarts the Mac. One stopped at its deadline fails."""
comptime STEP_UPDATE = "softwareupdate --install"
"""The step of a minor update, as its error and log line name it."""
comptime STEP_UPGRADE = "startosinstall"
"""The step of a major upgrade, as its error and log line name it."""
comptime STARTOSINSTALL = "Contents/Resources/startosinstall"
"""Where `startosinstall` is in an installer app."""
comptime MACOS_PATH_INSTALL: Int = 1
"""`MacosPath.MACOS_PATH_INSTALL`."""
comptime MACOS_PATH_WAIT: Int = 2
"""`MacosPath.MACOS_PATH_WAIT`."""


struct UpdateAccountFile(Copyable, Movable):
    """The update-account file and the owner it must have."""

    var path: String
    var owner: UInt32

    def __init__(out self, path: String, owner: UInt32):
        self.path = path.copy()
        self.owner = owner

    @staticmethod
    def host() -> Self:
        """The Mac's: `UPDATE_ACCOUNT_FILE`, root's."""
        return Self(String(UPDATE_ACCOUNT_FILE), ROOT_UID)

    def read(self) raises KindError -> UpdateAccount:
        """The account, or its refusal."""
        try:
            return UpdateAccount.read(self.path, self.owner)
        except error:
            raise failed(String(REASON_ACCOUNT_REFUSED), String(error))


def _install_path(params: MaintainParams) raises KindError:
    """The failure of an order whose path is not `install`, when it is not."""
    var path = params.maintain().macos_path.number()
    if path == MACOS_PATH_INSTALL:
        return
    var named = String("unspecified")
    if path == MACOS_PATH_WAIT:
        named = "wait"
    raise failed(
        String(REASON_PATH_NOT_BUILT),
        "the order's macOS path is "
        + named
        + ", and this hostkeeper installs a macOS update only on the path install",
    )


def _newest_minor(running: UInt64, updates: List[ListedUpdate]) -> Optional[Int]:
    """The index of the newest macOS update of the major version `running` among `updates`; of equal versions, the first."""
    var held = Optional[Int]()
    for i in range(len(updates)):
        var major = major_of(updates[i].version)
        if not updates[i].title.startswith(MACOS_TITLE) or not major or major.value() != running:
            continue
        if not held or compare_versions(updates[i].version, updates[held.value()].version) > 0:
            held = Optional[Int](i)
    return held


def label_build(label: String) -> Optional[String]:
    """The build a label of `softwareupdate --list` ends with: what follows its last `-`, letters and digits."""
    var at = label.rfind("-").or_else(-1)
    if at < 0:
        return None
    var build = String(label[byte = at + 1 :])
    if build.byte_length() == 0:
        return None
    for b in build.as_bytes():
        var is_digit = b >= 48 and b <= 57
        var is_letter = (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not (is_digit or is_letter):
            return None
    return Optional[String](build^)


struct Apply[T: ToolRunner, I: Installers, S: Say](Copyable, Movable):
    """The apply and check of the `macos` kind."""

    var tool: Self.T
    var installers: Self.I
    var account: UpdateAccountFile
    var plans: PlanFile
    var root: HostRoot
    var say: Self.S

    def __init__(
        out self,
        var tool: Self.T,
        var installers: Self.I,
        var account: UpdateAccountFile,
        run_dir: Optional[String],
        var root: HostRoot,
        var say: Self.S,
    ):
        """The apply running the Mac's looks through `tool` and its installs through `installers`, with the update account of
        `account`, keeping its plan in `run_dir`, finding installer apps under `root` and logging to `say`."""
        self.tool = tool^
        self.installers = installers^
        self.account = account^
        self.plans = PlanFile(run_dir)
        self.root = root^
        self.say = say^

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Checks, chooses and keeps the install of the run `params`, as the module says; the failure of the first check that does
        not pass."""
        _install_path(params)
        var account = self.account.read()
        var restart = restart_of(self.tool, account)
        var version = self._running()[0]
        var running = major_of(version)
        if not running:
            raise look_failed("sw_vers named the version \"" + version + "\", which has no major number")
        var plan = self._choose(running.value(), params.maintain().macos_major, restart)
        try:
            self.plans.save(params.run_id(), plan)
        except why:
            raise failed(String(REASON_PLAN_FAILED), why)
        return Cutover.reboot_needed()

    def install(self, params: MaintainParams) raises KindError -> Bool:
        """Installs the plan of the run `params` with the update account, as the module says; the program restarts the Mac. True
        once it is under way."""
        _install_path(params)
        var account = self.account.read()
        var plan = self._plan(params)
        var user = account.name()
        var restart_plist = Optional[RestartPlist]()
        var program = String()
        var step = String()
        var args = List[String]()
        if plan.install.tag == Install.UPDATE:
            args.append("--install")
            args.append(plan.install.label)
            args.append("--agree-to-license")
            if plan.install.authrestart:
                restart_plist = Optional[RestartPlist](RestartPlist.of(account))
            else:
                args.append("--restart")
            program = String(SOFTWAREUPDATE)
            step = String(STEP_UPDATE)
        else:
            args.append("--agreetolicense")
            args.append("--nointeraction")
            program = self.root.path(plan.install.app + "/" + String(STARTOSINSTALL))
            step = String(STEP_UPGRADE)
        args.append("--user")
        args.append(user)
        args.append("--stdinpass")
        var runner = BoundInstaller[Self.I](self.installers.copy(), program, INSTALL_DEADLINE_SECS)
        try:
            _ = account.run(runner, step, args, self.say.copy())
        except error:
            raise failed(String(REASON_INSTALL_FAILED), String(error))
        if restart_plist:
            authrestart(self.installers.copy(), restart_plist.value(), self.say.copy())
        return True

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        """The build the Mac runs, after the reboot of its install; `macos_look_failed` when `sw_vers` fails or names no build."""
        return self._running()[1]

    def verify(self, params: MaintainParams) raises KindError:
        """Checks that the Mac runs the plan's build, and then removes a major upgrade's installer app, as the module says."""
        _install_path(params)
        var plan = self._plan(params)
        var build = self._running()[1]
        if build != plan.build:
            raise failed(
                String(REASON_NOT_TARGET),
                "sw_vers reports the build " + build + ", not the target build " + plan.build,
            )
        if plan.install.tag == Install.UPGRADE:
            self._remove(plan.install.app)

    def _plan(self, params: MaintainParams) raises KindError -> Plan:
        try:
            return self.plans.load(params.run_id())
        except why:
            raise failed(String(REASON_PLAN_FAILED), why)

    def _running(self) raises KindError -> Tuple[String, String]:
        """The version and the build `sw_vers` reports."""
        var text: String
        try:
            text = listing(self.tool, "sw_vers", SW_VERS, List[String](), [0], LOOK_DEADLINE_SECS)[1]
        except why:
            raise look_failed(why)
        var seen = parse_sw_vers(text)
        if seen[1].byte_length() == 0:
            raise look_failed("sw_vers named no build")
        return seen^

    def _offered(self, args: List[String]) raises KindError -> SoftwareUpdateListing:
        var what = String("softwareupdate")
        for i in range(len(args)):
            what += " " + args[i]
        try:
            return parse_softwareupdate_list(listing(self.tool, what, SOFTWAREUPDATE, args, [0], LIST_DEADLINE_SECS)[1])
        except why:
            raise look_failed(why)

    def _choose(self, running: UInt64, major_allowed: Bool, restart: Int) raises KindError -> Plan:
        """The plan of a Mac of the major version `running`, a major upgrade only when `major_allowed`, restarted after its install
        by `restart`, as the module says."""
        var listed = self._offered(words("--list"))
        if major_allowed:
            var full = self._offered(words("--list-full-installers"))
            var newest = newest_upgrade(running, full.installers)
            if newest:
                var installer = full.installers[newest.value()].copy()
                if restart == Restart.AUTHENTICATED:
                    raise failed(
                        String(REASON_FILEVAULT_NOT_READY),
                        "FileVault is on and the order allows the major upgrade to macOS "
                        + installer.version
                        + ": that startosinstall restarts a Mac with FileVault on authenticated is not shown, so the upgrade is"
                        " not installed",
                    )
                return Plan(installer.build, Install.upgrade(self._installer_app()))
        var picked = _newest_minor(running, listed.updates)
        if not picked:
            raise failed(
                String(REASON_NOT_LISTED),
                "softwareupdate offers no update of macOS " + String(running) + " the order allows",
            )
        var update = listed.updates[picked.value()].copy()
        var build = label_build(update.label)
        if not build:
            raise failed(
                String(REASON_TARGET_UNKNOWN),
                "the label \"" + update.label + "\" names no build after its last '-'",
            )
        return Plan(build.value(), Install.update(update.label, restart == Restart.AUTHENTICATED))

    def _installer_app(self) raises KindError -> String:
        """The one installer app in `APPLICATIONS` with its `startosinstall`, by its path on the Mac."""
        var apps = List[String]()
        if self.root.exists(APPLICATIONS):
            var names: List[String]
            try:
                names = self.root.dirs_in(APPLICATIONS)
            except why:
                raise failed(String(REASON_INSTALLER_NOT_FOUND), why)
            for i in range(len(names)):
                if installer_name(names[i]):
                    apps.append(names[i].copy())
        if len(apps) != 1:
            raise failed(
                String(REASON_INSTALLER_NOT_FOUND),
                String(APPLICATIONS)
                + " holds "
                + String(len(apps))
                + " apps named Install macOS *"
                + String(APP_SUFFIX)
                + " ("
                + ", ".join(apps)
                + "), not one",
            )
        var app = String(APPLICATIONS) + "/" + apps[0]
        var program = app + "/" + String(STARTOSINSTALL)
        if not self.root.is_file(program):
            raise failed(String(REASON_INSTALLER_NOT_FOUND), program + " is not a file")
        return app^

    def _remove(self, app: String) raises KindError:
        """Removes the installer app `app`; one already gone is removed."""
        try:
            remove_tree(self.root.path(app))
        except e:
            raise failed(String(REASON_INSTALLER_NOT_REMOVED), app + " could not be removed: " + e.message)


def apply_at_host(run_dir: Optional[String]) -> Apply[ProcessToolRunner, HostInstallers, StderrSay]:
    """The apply of this Mac, keeping its plan in `run_dir`."""
    return Apply[ProcessToolRunner, HostInstallers, StderrSay](
        ProcessToolRunner.in_c_locale(),
        HostInstallers(),
        UpdateAccountFile.host(),
        run_dir,
        HostRoot.host(),
        StderrSay(),
    )
