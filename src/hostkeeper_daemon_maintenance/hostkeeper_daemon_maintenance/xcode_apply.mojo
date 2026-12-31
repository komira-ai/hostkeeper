# =============================================================================
# xcode_apply.mojo -- the apply and the check of the `xcode` kind on the drained Mac: the order's Xcodes put in place, selected and the old ones removed.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/apply.rs (docs/design/maintenance-updates.md, sections 2.4 steps 2
# and 3, 5.6 and 6). The order (`Maintain`) names the Xcodes the Mac is to have (`xcodes`: version, build, size, SHA-256), the versions
# to remove (`xcode_remove`) and the version `xcode-select` is to name (`xcode_default`, empty to leave it). An Xcode of version
# `<version>` (`CFBundleShortVersionString`) is installed at `/Applications/Xcode-<version>.app`, beside the others: an Xcode a build
# uses is never replaced under it.
#
# `cutover` (`Apply.cutover`), in order, each step only once the one before succeeded:
#
# 1. The order is checked before anything is read: each Xcode's SHA-256, version, build and size as the stage takes them, no version
#    given twice, the default one of the order's Xcodes, and each version to remove digits and dots, older than every Xcode the order
#    keeps, and given only with a default (so that what `xcode-select` names is never removed). Anything else fails
#    `xcode_order_invalid`.
# 2. Where each Xcode is. An Xcode installed at its path with its build is left as it is. Any other is taken only from the staging
#    directory, `<staging>/<sha256>/Xcode.app`, where the stage puts an app only once `xip` checked Apple's signature on its archive,
#    its version list named the order's version and build, and `codesign --verify` accepted it; the directory must still be one only
#    root can read or write, and the app's version list must still name the order's version and build. An Xcode neither installed nor
#    staged so fails `xcode_not_staged`, and a path of the order's version that holds anything else (another build, a link, a file)
#    fails `xcode_install_taken` and is left alone. So does an installed Xcode whose own `xcodebuild`, or any directory from the app
#    down to it, is a link, is not this process's user's (root's), or is writable by its group or others: an admin of the Mac
#    (`/Applications` is theirs to write) must not have a program of theirs run as root. Every Xcode of the order is found before the
#    first is moved.
# 3. The move. Each staged Xcode is renamed to its path, one volume, so it appears whole or not at all (`xcode_move_failed`).
# 4. The licence and the first launch, for each Xcode of the order in its order, by the Xcode's own `xcodebuild`: `-license accept`
#    (`xcode_license_failed`), then `-runFirstLaunch` (`xcode_first_launch_failed`), which installs the packages every Xcode shares,
#    the reason the Mac is drained. Both are safe to run again, so a cutover tried again after a failure runs them for an Xcode it
#    moved before.
# 5. The default. `xcode-select -s /Applications/Xcode-<default>.app` (`xcode_select_failed`); nothing with no default.
# 6. The removal of each version to remove: `/Applications/Xcode-<version>.app` is removed when it is a directory whose own version list
#    names that version: renamed first into the staging directory (made, mode 0700, when it is not there; it must be root's alone), so
#    that it leaves its path whole, and then deleted there; what a deletion that fails or is cut off leaves there is removed by the next
#    stage. One that is not there is gone already; one that is a link or a file, or whose version list is missing, unreadable or names
#    another version, is foreign (a person, the App Store or device management put it there; the look reports it as such) and is never
#    removed. Nothing but a directory named `Xcode-<version>.app` is ever removed, and nothing at all before every step above
#    succeeded. A removal that fails is `xcode_remove_failed`.
#
# The kind is then applied, under the default's version (the newest of the order's when it names none). Xcode needs no reboot.
# Simulator platforms are not imported: the Mac proof has not shown `xcodebuild -importPlatform` working yet.
#
# `verify` (`Apply.verify`) checks the order again, then each Xcode of the order: its path holds its version list (`xcode_missing`),
# readable and naming its version and build (`xcode_build_mismatch`), its `xcodebuild` is root's alone as step 2 says
# (`xcode_install_taken`), its `xcodebuild -version` exits 0 and names its build (`xcode_version_failed`), and its `xcodebuild
# -license check` exits 0 (`xcode_license_not_accepted`); then that `xcode-select -p` names the default's developer directory
# (`xcode_select_failed` when it does not run, `xcode_default_wrong` when it names another).
#
# Failure. Every failure is `KindError.failed`: the Mac is drained, and the run halts there (section 5.4). Each program runs by its
# absolute path as root, with `PROGRAM_PATH` as its environment and no standard input, killed at its deadline (`Programs`); a detail
# names the step, its exit code and the first line of its standard error.
#
# Deviations from the Rust:
#   * the programs run through `Programs` of `xcode_programs` (in the directory `/`), which also runs the stage's; the Rust's
#     `HostPrograms.tool(program, deadline)` is its `run`;
#   * the move, the removal and the staging directory use `xcode_files`' `lstat`-based helpers, whose error texts are komira's.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_proto.agent_maintenance import Maintain, XcodeEntry
from hostkeeper_steps._sys import geteuid, join, lstat, rename, remove_tree

from libc.path_calls import FileKind, FileStat

from hostkeeper_daemon_maintenance.collect import APPLICATIONS
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.look_plist import Plists, string_of
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT
from hostkeeper_daemon_maintenance.versions import compare_versions
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_files import is_real_dir, is_trusted, make_dir
from hostkeeper_daemon_maintenance.xcode_programs import Programs
from hostkeeper_daemon_maintenance.xcode_stage import (
    BUILD_KEY,
    REASON_BUILD_MISMATCH,
    REASON_INSTALLED_UNREADABLE,
    REASON_ORDER_INVALID,
    STAGED_APP,
    STAGING,
    VERSION_KEY,
    Ran,
    ended_detail,
    entry_host_dir,
    is_valid_entry,
    is_version,
    run_program,
)

comptime XCODEBUILD = "Contents/Developer/usr/bin/xcodebuild"
"""Where an Xcode's own `xcodebuild` is in its app."""
comptime DEVELOPER = "Contents/Developer"
"""The developer directory of an app, as `xcode-select -p` names it."""
comptime LICENSE_SECS: UInt64 = 600
"""How long `xcodebuild -license accept` may take."""
comptime FIRST_LAUNCH_SECS: UInt64 = 3600
"""How long `xcodebuild -runFirstLaunch` may take: it installs packages."""
comptime SELECT_SECS: UInt64 = 60
"""How long `xcode-select` may take."""
comptime CHECK_SECS: UInt64 = 300
"""How long `xcodebuild -version` and `xcodebuild -license check` may take each."""

comptime REASON_NOT_STAGED = "xcode_not_staged"
"""An Xcode of the order neither installed with its build nor staged and verified."""
comptime REASON_INSTALL_TAKEN = "xcode_install_taken"
"""The path of an Xcode of the order holds something else."""
comptime REASON_MOVE_FAILED = "xcode_move_failed"
"""A staged Xcode that could not be moved to its path."""
comptime REASON_LICENSE_FAILED = "xcode_license_failed"
"""An `xcodebuild -license accept` that did not succeed."""
comptime REASON_FIRST_LAUNCH_FAILED = "xcode_first_launch_failed"
"""An `xcodebuild -runFirstLaunch` that did not succeed."""
comptime REASON_SELECT_FAILED = "xcode_select_failed"
"""An `xcode-select` that did not succeed."""
comptime REASON_REMOVE_FAILED = "xcode_remove_failed"
"""An Xcode to remove that could not be removed."""
comptime REASON_MISSING = "xcode_missing"
"""An Xcode of the order that is not at its path."""
comptime REASON_VERSION_FAILED = "xcode_version_failed"
"""An `xcodebuild -version` that did not succeed or named another build."""
comptime REASON_LICENSE_NOT_ACCEPTED = "xcode_license_not_accepted"
"""An Xcode whose licence `xcodebuild -license check` does not hold accepted."""
comptime REASON_DEFAULT_WRONG = "xcode_default_wrong"
"""An `xcode-select -p` that names another developer directory than the default's."""

comptime NONE = "<none>"
"""What a version list does not name, in a detail."""
comptime REMOVING = "removing-"
"""The prefix of the name, in the staging directory, of an Xcode being removed; its version follows. It is no entry's name, so the
next stage removes what a removal leaves there."""


def failed(reason: String, detail: String) -> KindError:
    """A failure for `reason`."""
    return KindError.failed(reason, detail)


def app_path(version: String) -> String:
    """The path of the Xcode of `version`, as the host names it."""
    return String(APPLICATIONS) + "/Xcode-" + version + ".app"


struct Named(Copyable, Movable):
    """The version and the build a version list names ("<none>" for one it does not name)."""

    var version: String
    var build: String

    def __init__(out self, version: String, build: String):
        self.version = version.copy()
        self.build = build.copy()

    def is_entry(self, entry: XcodeEntry) -> Bool:
        return self.version == entry.version and self.build == entry.build


struct Place(Copyable, Movable):
    """Where an Xcode of the order is before the move."""

    var staged: Optional[String]
    """The host's path of the staged app; none for one installed at its path."""

    def __init__(out self, staged: Optional[String]):
        self.staged = staged.copy()


def newest(entries: List[XcodeEntry]) -> String:
    """The newest version of `entries`, empty when there is none."""
    var best = String()
    var any = False
    for i in range(len(entries)):
        if not any or compare_versions(entries[i].version, best) >= 0:
            best = entries[i].version
            any = True
    return best^


def check_order(order: Maintain) raises KindError:
    """Step 1 of the module's header."""
    for at in range(len(order.xcodes)):
        var entry = order.xcodes[at].copy()
        if not is_valid_entry(entry):
            raise failed(
                String(REASON_ORDER_INVALID),
                "an Xcode of the order has a SHA-256, version, build or size the apply does not take",
            )
        for seen in range(at):
            if order.xcodes[seen].version == entry.version:
                raise failed(String(REASON_ORDER_INVALID), "the order names Xcode " + entry.version + " twice")
    var default = order.xcode_default.copy()
    if default.byte_length() > 0:
        var keeps = False
        for i in range(len(order.xcodes)):
            if order.xcodes[i].version == default:
                keeps = True
        if not keeps:
            raise failed(
                String(REASON_ORDER_INVALID),
                "the order's default Xcode " + default + " is not one of the Xcodes it names",
            )
    for i in range(len(order.xcode_remove)):
        var version = order.xcode_remove[i].copy()
        if not is_version(version):
            raise failed(String(REASON_ORDER_INVALID), "a version the order removes is not digits and dots")
        if default.byte_length() == 0:
            raise failed(String(REASON_ORDER_INVALID), "the order removes Xcode " + version + " and names no default")
        for j in range(len(order.xcodes)):
            if compare_versions(version, order.xcodes[j].version) >= 0:
                raise failed(
                    String(REASON_ORDER_INVALID),
                    "the order removes Xcode " + version + ", which is not older than every Xcode it keeps",
                )


struct Apply[P: Programs, L: Plists](Copyable, Movable):
    """The apply and check of the `xcode` kind, over its ports."""

    var programs: Self.P
    """The Mac's programs: each Xcode's `xcodebuild`, and `xcode-select`."""
    var plists: Self.L
    """The property lists of the host's files under `root`."""
    var root: HostRoot

    def __init__(out self, var programs: Self.P, var plists: Self.L, var root: HostRoot):
        self.programs = programs^
        self.plists = plists^
        self.root = root^

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Installs the order's Xcodes, selects its default and removes the old ones, as the module says."""
        var order = params.maintain()
        check_order(order)
        var places = List[Place]()
        for i in range(len(order.xcodes)):
            places.append(self._place(order.xcodes[i]))
        for i in range(len(order.xcodes)):
            if places[i].staged:
                self._move_into_place(order.xcodes[i], places[i].staged.value())
        for i in range(len(order.xcodes)):
            var app = app_path(order.xcodes[i].version)
            _ = self._xcodebuild(app, words("-license", "accept"), LICENSE_SECS, String(REASON_LICENSE_FAILED))
            _ = self._xcodebuild(app, words("-runFirstLaunch"), FIRST_LAUNCH_SECS, String(REASON_FIRST_LAUNCH_FAILED))
        if order.xcode_default.byte_length() > 0:
            _ = self._xcode_select(words("-s", app_path(order.xcode_default)), String(REASON_SELECT_FAILED))
        for i in range(len(order.xcode_remove)):
            self._remove(order.xcode_remove[i])
        var version = order.xcode_default.copy()
        if version.byte_length() == 0:
            version = newest(order.xcodes)
        return Cutover.applied(version)

    def verify(self, params: MaintainParams) raises KindError:
        """Checks that each Xcode of the order is installed and usable and that `xcode-select` names the default."""
        var order = params.maintain()
        check_order(order)
        for i in range(len(order.xcodes)):
            var entry = order.xcodes[i].copy()
            var app = app_path(entry.version)
            var named: Optional[Named]
            try:
                named = self._names(app)
            except detail:
                raise failed(String(REASON_BUILD_MISMATCH), String(detail))
            if not named:
                raise failed(
                    String(REASON_MISSING),
                    "Xcode "
                    + entry.version
                    + " ("
                    + entry.build
                    + ") is not at "
                    + app
                    + ": it has no version list",
                )
            if not named.value().is_entry(entry):
                raise failed(
                    String(REASON_BUILD_MISMATCH),
                    app
                    + " is Xcode "
                    + named.value().version
                    + " ("
                    + named.value().build
                    + "); the order names Xcode "
                    + entry.version
                    + " ("
                    + entry.build
                    + ")",
                )
            try:
                self._root_held(app)
            except detail:
                raise failed(String(REASON_INSTALL_TAKEN), String(detail))
            var said = self._xcodebuild(app, words("-version"), CHECK_SECS, String(REASON_VERSION_FAILED))
            var names_build = False
            var all = lines(said)
            for j in range(len(all)):
                if trim(all[j]) == "Build version " + entry.build:
                    names_build = True
            if not names_build:
                raise failed(
                    String(REASON_VERSION_FAILED),
                    app + "/" + String(XCODEBUILD) + " -version names no build " + entry.build,
                )
            _ = self._xcodebuild(app, words("-license", "check"), CHECK_SECS, String(REASON_LICENSE_NOT_ACCEPTED))
        if order.xcode_default.byte_length() == 0:
            return
        var app = app_path(order.xcode_default)
        var said = self._xcode_select(words("-p"), String(REASON_SELECT_FAILED))
        var all = lines(said)
        var developer = String()
        if len(all) > 0:
            developer = trim(all[0])
        if not (developer == app or developer.startswith(app + "/")):
            var named = String(NONE)
            if developer.byte_length() > 0:
                named = developer
            raise failed(
                String(REASON_DEFAULT_WRONG),
                "xcode-select -p names " + named + "; the order's default is " + app + "/" + String(DEVELOPER),
            )

    def _names(self, app: String) raises String -> Optional[Named]:
        """The version and the build the version list of the app at the host's path `app` names ("<none>" for one it does not name);
        none when the app has no version list."""
        var found = self.plists.dictionary(app + "/Contents/version.plist")
        if not found:
            return None
        var version = string_of(found.value(), VERSION_KEY)
        var build = string_of(found.value(), BUILD_KEY)
        return Optional[Named](Named(version.or_else(String(NONE)), build.or_else(String(NONE))))

    def _place(self, entry: XcodeEntry) raises KindError -> Place:
        """Step 2 of the module's header for `entry`."""
        var app = app_path(entry.version)
        var wanted = "Xcode " + entry.version + " (" + entry.build + ")"
        var found = Optional[FileKind]()
        try:
            var stat = lstat(self.root.path(app))
            if stat:
                found = Optional[FileKind](stat.value().kind)
        except e:
            raise failed(String(REASON_INSTALLED_UNREADABLE), "cannot read " + app + ": " + e.message)
        if found:
            if found.value() != FileKind.DIRECTORY:
                raise failed(String(REASON_INSTALL_TAKEN), app + " is not a directory; it is left as it is")
            var named: Optional[Named]
            try:
                named = self._names(app)
            except detail:
                raise failed(String(REASON_INSTALLED_UNREADABLE), String(detail))
            if not named:
                raise failed(
                    String(REASON_INSTALL_TAKEN),
                    app + " has no version list, so it is not " + wanted + "; it is left as it is",
                )
            if not named.value().is_entry(entry):
                raise failed(
                    String(REASON_INSTALL_TAKEN),
                    app
                    + " is Xcode "
                    + named.value().version
                    + " ("
                    + named.value().build
                    + "), not "
                    + wanted
                    + "; it is left as it is",
                )
            try:
                self._root_held(app)
            except detail:
                raise failed(String(REASON_INSTALL_TAKEN), String(detail) + "; it is left as it is")
            return Place(None)
        if not is_trusted(self.root.path(STAGING)):
            raise failed(
                String(REASON_NOT_STAGED),
                wanted
                + " is not staged: "
                + String(STAGING)
                + " is not a directory only this process's user can write",
            )
        var staged = entry_host_dir(entry) + "/" + String(STAGED_APP)
        if not is_real_dir(self.root.path(staged)):
            raise failed(String(REASON_NOT_STAGED), wanted + " is not staged: " + staged + " is not a directory")
        var named: Optional[Named]
        try:
            named = self._names(staged)
        except detail:
            raise failed(String(REASON_NOT_STAGED), String(detail))
        if not named:
            raise failed(String(REASON_NOT_STAGED), wanted + " is not staged: " + staged + " has no version list")
        if not named.value().is_entry(entry):
            raise failed(
                String(REASON_NOT_STAGED),
                wanted
                + " is not staged: "
                + staged
                + " is Xcode "
                + named.value().version
                + " ("
                + named.value().build
                + ")",
            )
        return Place(Optional[String](staged))

    def _move_into_place(self, entry: XcodeEntry, staged: String) raises KindError:
        """Step 3: the staged app at the host's path `staged` renamed to the path of `entry`."""
        var app = app_path(entry.version)
        try:
            rename(self.root.path(staged), self.root.path(app))
        except e:
            raise failed(String(REASON_MOVE_FAILED), "cannot move " + staged + " to " + app + ": " + e.message)
        # The entry's directory is empty now; one that cannot be removed is removed by the next stage, which removes whatever is
        # not an entry of its order.
        try:
            remove_tree(self.root.path(entry_host_dir(entry)))
        except:
            pass

    def _remove(self, version: String) raises KindError:
        """Step 6 for `version`."""
        var app = app_path(version)
        var path = self.root.path(app)
        try:
            var stat = lstat(path)
            if not stat or stat.value().kind != FileKind.DIRECTORY:
                return
        except e:
            raise failed(String(REASON_REMOVE_FAILED), "cannot read " + app + ": " + e.message)
        var ours = False
        try:
            var named = self._names(app)
            ours = Bool(named) and named.value().version == version
        except:
            ours = False
        if not ours:
            return
        var removing = String(STAGING) + "/" + String(REMOVING) + version
        var staging = self.root.path(STAGING)
        try:
            make_dir(staging)
        except error:
            raise failed(String(REASON_REMOVE_FAILED), error.detail)
        if not is_trusted(staging):
            raise failed(
                String(REASON_REMOVE_FAILED),
                "cannot remove "
                + app
                + ": "
                + String(STAGING)
                + " is not a directory only this process's user can write",
            )
        var gone = self.root.path(removing)
        try:
            if lstat(gone):
                remove_tree(gone)
        except e:
            raise failed(String(REASON_REMOVE_FAILED), "cannot remove " + removing + ": " + e.message)
        try:
            rename(path, gone)
        except e:
            raise failed(String(REASON_REMOVE_FAILED), "cannot move " + app + " to " + removing + ": " + e.message)
        try:
            remove_tree(gone)
        except e:
            raise failed(String(REASON_REMOVE_FAILED), "cannot remove " + removing + ": " + e.message)

    def _root_held(self, app: String) raises String:
        """Whether the app at the host's path `app`, each directory down to its `xcodebuild`, and that program are held by this
        process's user alone: not a link, this user's, and not writable by its group or others. Why not, naming the path, when
        they are not."""
        var path = app.copy()
        var parts = String(XCODEBUILD).split("/")
        var steps = List[String]()
        steps.append(String())
        for i in range(len(parts)):
            steps.append(String(parts[i]))
        for i in range(len(steps)):
            if steps[i].byte_length() > 0:
                path = path + "/" + steps[i]
            var stat: Optional[FileStat]
            try:
                stat = lstat(self.root.path(path))
            except e:
                raise String("cannot read " + path + ": " + e.message)
            if not stat:
                raise String("cannot read " + path + ": no such file or directory")
            var held = (
                stat.value().kind != FileKind.SYMLINK
                and stat.value().uid == geteuid()
                and (stat.value().mode & 0o022) == 0
            )
            if not held:
                raise String(path + " is a link, is not this process's user's, or is writable by others")

    def _run(self, program: String, args: List[String], secs: UInt64, reason: String, what: String) raises KindError -> String:
        var ran = run_program(self.programs, program, args, "/", secs)
        if ran.error:
            raise failed(reason, what + " could not start: " + ran.error.value())
        if ran.timed_out or not ran.code or ran.code.value() != 0:
            raise failed(reason, ended_detail(ran, what))
        return ran.stdout.copy()

    def _xcodebuild(self, app: String, args: List[String], secs: UInt64, reason: String) raises KindError -> String:
        """The standard output of the `xcodebuild` of the app at the host's path `app` run with `args`, or the failure `reason`."""
        var program = app + "/" + String(XCODEBUILD)
        var what = program
        for i in range(len(args)):
            what += " " + args[i]
        return self._run(program, args, secs, reason, what)

    def _xcode_select(self, args: List[String], reason: String) raises KindError -> String:
        """The standard output of `xcode-select` run with `args`, or the failure `reason`."""
        var what = String("xcode-select")
        for i in range(len(args)):
            what += " " + args[i]
        return self._run(String(XCODE_SELECT), args, SELECT_SECS, reason, what)
