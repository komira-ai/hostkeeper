# =============================================================================
# macos_plan.mojo -- the plan of a Mac's macOS install: what the `macos` kind's `cutover` chose, kept for the steps that run after it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos/plan.rs. The `cutover` chooses the install from the Mac's own
# listings and keeps it in `PLAN_FILE` in the run's directory (the directory of the `--params` file, where the daemon keeps the run
# record), durably (a temporary file, fsync, rename, directory fsync; mode 0600), before the hook records the reboot under way. The
# restart, which installs it, and `verify`, which checks the target build and removes a major upgrade's installer app, read it in
# other processes. It is JSON: `{"runId": ..., "build": ..., "label": ...}` for a minor update whose install restarts the Mac, the
# same with `"authrestart": true` for one installed without `--restart` and followed by `fdesetup authrestart` (FileVault on),
# `{"runId": ..., "build": ..., "installer": ...}` for a major upgrade. It holds no password.
#
# Reading it. A plan of another run, or one that is not that JSON, is refused, so a plan an earlier run left is never installed or
# checked. An installer that is not a directory `Install macOS *.app` directly in `/Applications` is refused too, and so is an
# `authrestart` that is not `true` or one beside an installer.
#
# Deviations from the Rust:
#   * `Install` is a struct over a tag (`UPDATE` or `UPGRADE`), as `Plan` holds it; the file is read and written through komira's
#     `json` (the keys in the order `runId`, `authrestart`, `label` / `installer`, `build` of serde's sorted map are here
#     `authrestart`, `build`, `installer`, `label`, `runId`: byte order, as `serde_json`'s `Map` keeps them), and the write is
#     `write_private`, which sets the mode 0600 the Rust's `write_atomic` leaves to its caller's umask;
#   * a key given twice reads its first value, as the package's other readers do (the Rust refuses the file);
#   * the error text of a file that cannot be read is the package's `IoError` text.
#
# Not ported: nothing of the file.
# =============================================================================

from json import JSON_BOOL, JSON_STRING, JsonValue
from hostkeeper_steps._json import _member, parse
from hostkeeper_steps._sys import IoError, join, read_file, write_private

from hostkeeper_daemon_maintenance.collect import APPLICATIONS

comptime PLAN_FILE = "macos-install.json"
"""The plan's file in the run's directory."""
comptime MAX_PLAN_BYTES: Int = 16 * 1024
"""The most bytes of a plan read: far more than one at every bound."""
comptime INSTALLER_PREFIX = "Install macOS "
"""What the name of a macOS installer app starts with."""
comptime APP_SUFFIX = ".app"
"""What the name of an app ends with."""


struct Install(Copyable, Equatable, Movable, Writable):
    """How the update is installed: a minor update by its label, or a major upgrade by the installer app the stage fetched."""

    comptime UPDATE: Int = 0
    comptime UPGRADE: Int = 1
    var tag: Int
    """`UPDATE` or `UPGRADE`."""
    var label: String
    """`UPDATE`: the label `softwareupdate --list` gave it."""
    var authrestart: Bool
    """`UPDATE`: installed without `--restart` and followed by `fdesetup authrestart` (FileVault on)."""
    var app: String
    """`UPGRADE`: the installer app's path on the Mac (`/Applications/Install macOS <name>.app`)."""

    def __init__(out self, tag: Int, label: String, authrestart: Bool, app: String):
        self.tag = tag
        self.label = label.copy()
        self.authrestart = authrestart
        self.app = app.copy()

    @staticmethod
    def update(label: String, authrestart: Bool) -> Self:
        """A minor update by `label`."""
        return Self(Self.UPDATE, label, authrestart, String())

    @staticmethod
    def upgrade(app: String) -> Self:
        """A major upgrade by the installer app at `app`."""
        return Self(Self.UPGRADE, String(), False, app)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tag == other.tag
            and self.label == other.label
            and self.authrestart == other.authrestart
            and self.app == other.app
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust Debug: `Update { label: .., authrestart: .. }` / `Upgrade { app: .. }`."""
        if self.tag == Self.UPDATE:
            writer.write("Update { label: \"", self.label, "\", authrestart: ", self.authrestart, " }")
        else:
            writer.write("Upgrade { app: \"", self.app, "\" }")


struct Plan(Copyable, Equatable, Movable, Writable):
    """What the `cutover` chose: how to install, and the build `sw_vers` reports once it is applied."""

    var build: String
    var install: Install

    def __init__(out self, build: String, var install: Install):
        self.build = build.copy()
        self.install = install^

    def __eq__(self, other: Self) -> Bool:
        return self.build == other.build and self.install == other.install

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Plan { build: \"", self.build, "\", install: ", self.install, " }")


def installer_name(name: String) -> Bool:
    """Whether `name` is the name of a macOS installer app: `Install macOS <name>.app`, with no `/`."""
    return (
        name.byte_length() > INSTALLER_PREFIX.byte_length() + APP_SUFFIX.byte_length()
        and name.startswith(INSTALLER_PREFIX)
        and name.endswith(APP_SUFFIX)
        and not ("/" in name)
    )


def _installer_path(app: String) -> Bool:
    """Whether `app` is the path of a macOS installer app directly in `APPLICATIONS`."""
    var head = String(APPLICATIONS) + "/"
    if not app.startswith(head):
        return False
    return installer_name(String(app[byte = head.byte_length() :]))


def _text(value: JsonValue, key: String) -> Optional[String]:
    """The text of `value`'s field `key`, when it is text."""
    var member = _member(value, key)
    if member and member.value().kind == JSON_STRING:
        return Optional[String](member.value().text.copy())
    return None


struct PlanFile(Copyable, Movable):
    """The plan file of a run's directory; none for a hook whose parameters came on standard input."""

    var dir: Optional[String]

    def __init__(out self, dir: Optional[String]):
        self.dir = dir.copy()

    def _dir(self) raises String -> String:
        if not self.dir:
            raise String("the hook has no run directory: its parameters came on standard input")
        return self.dir.value().copy()

    def save(self, run_id: String, plan: Plan) raises String:
        """Keeps `plan` as the plan of the run `run_id`, durably; why not, naming the file."""
        var dir = self._dir()
        var fields = JsonValue.empty_object()
        try:
            if plan.install.tag == Install.UPDATE and plan.install.authrestart:
                fields.set_member("authrestart", JsonValue.from_bool(True))
            fields.set_member("build", JsonValue.from_string(plan.build.copy()))
            if plan.install.tag == Install.UPDATE:
                fields.set_member("label", JsonValue.from_string(plan.install.label.copy()))
            else:
                fields.set_member("installer", JsonValue.from_string(plan.install.app.copy()))
            fields.set_member("runId", JsonValue.from_string(run_id.copy()))
        except e:
            raise String("the install plan ") + join(dir, PLAN_FILE) + " could not be made: " + String(e)
        var bytes = fields.serialize().as_bytes()
        try:
            write_private(join(dir, PLAN_FILE), Span(bytes))
        except e:
            raise String("the install plan ") + join(dir, PLAN_FILE) + " could not be written: " + e.message

    def load(self, run_id: String) raises String -> Plan:
        """The plan of the run `run_id`; why there is none: no file, one that does not read, one of another run, or one that is not
        a plan. The text names the file and never quotes it."""
        var path = join(self._dir(), PLAN_FILE)
        var prefix = String("the install plan ") + path + " "
        var bytes: List[UInt8]
        try:
            bytes = read_file(path)
        except e:
            raise prefix + "could not be read: " + e.message
        if len(bytes) > MAX_PLAN_BYTES:
            raise prefix + "is larger than " + String(MAX_PLAN_BYTES) + " bytes"
        var value: JsonValue
        try:
            value = parse(String(unsafe_from_utf8=Span(bytes)))
        except:
            raise prefix + "is not a plan's JSON"
        var of_run = _text(value, "runId")
        if not of_run or of_run.value() != run_id:
            raise prefix + "is not of the run " + run_id
        var build = _text(value, "build")
        if not build or build.value().byte_length() == 0:
            raise prefix + "names no build"
        var authrestart = False
        var asked = _member(value, "authrestart")
        if asked:
            if asked.value().kind == JSON_BOOL and asked.value().bool_val:
                authrestart = True
            else:
                raise prefix + "has an authrestart that is not true"
        var label = _text(value, "label")
        var installer = _text(value, "installer")
        if label and not installer and label.value().byte_length() > 0:
            return Plan(build.value(), Install.update(label.value(), authrestart))
        if installer and not label and authrestart:
            raise prefix + "names an installer app and an authrestart"
        if installer and not label and _installer_path(installer.value()):
            return Plan(build.value(), Install.upgrade(installer.value()))
        raise prefix + "names neither one update label nor one installer app in /Applications"
