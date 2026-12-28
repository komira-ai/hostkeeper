# =============================================================================
# unit_control.mojo -- the write side of the service manager that linking needs: `daemon-reload` after links change, and the
# stop of a unit a version no longer lists; and what a hookless `force` needs besides (design section 5.6, steps 9, 14 and
# 15): the start of a unit and whether it is active. It is not the service observer that reports units, and this module
# depends on nothing but the standard library, so a launchd implementation can implement `UnitControl` alone.
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/unit_control.rs. `Systemctl[L]` is the systemd implementation: one `systemctl`
# command per call, run through a `CommandLauncher` the daemon gives it. A launcher is a handle (`Copyable`; its copies share
# what it holds); an argument vector is a `List[String]`. Every error writes the Rust `Display` text word for word.
# =============================================================================


struct UnitControlError(Copyable, Equatable, Movable, Writable):
    """Why a call to the service manager failed."""

    var action: String
    """What was asked: `systemctl daemon-reload`, `systemctl stop -- <unit>`."""
    var why: String
    """Why it failed."""

    def __init__(out self, action: String, why: String):
        self.action = action.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.action == other.action and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.action, " failed: ", self.why)


trait UnitControl(Copyable, Deinitable, Movable):
    """What linking asks of the service manager. A unit control is a handle: its copies are the one control."""

    def daemon_reload(self) raises UnitControlError:
        """Makes the service manager read the unit directory again (`systemctl daemon-reload`)."""
        ...

    def stop_unit(self, unit: String) raises UnitControlError:
        """Stops the unit `unit` and waits until it has stopped; a unit that is not running is no error."""
        ...

    def start_unit(self, unit: String) raises UnitControlError:
        """Starts the unit `unit`; a unit that is already active is no error."""
        ...

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        """Whether the unit `unit` is active now."""
        ...


struct LaunchError(Copyable, Equatable, Movable, Writable):
    """Why a command a `CommandLauncher` ran did not succeed."""

    comptime EXIT: Int = 0
    """The command ran to its end and exited with a code that is not 0."""
    comptime FAILED: Int = 1
    """The command did not exit with a code: it could not start, passed its deadline, or was ended by a signal."""
    var kind: Int
    """Which end this is: `EXIT` or `FAILED`."""
    var code: Int
    """The exit code of `EXIT`."""
    var text: String
    """The text of `FAILED`, which says which end it was."""

    def __init__(out self, kind: Int, code: Int, text: String):
        self.kind = kind
        self.code = code
        self.text = text.copy()

    @staticmethod
    def exit(code: Int) -> Self:
        """The command exited with `code`."""
        return Self(Self.EXIT, code, String())

    @staticmethod
    def failed(text: String) -> Self:
        """The command ended without an exit code, for the reason `text`."""
        return Self(Self.FAILED, 0, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.code == other.code and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EXIT:
            writer.write("exit status ", self.code)
        else:
            writer.write(self.text)


trait CommandLauncher(Copyable, Deinitable, Movable):
    """Runs one command, given as its argument vector, to its end. An exit that is not 0 is `LaunchError.exit` with its code,
    which a caller may act on; a command that cannot start, passes its deadline or is ended by a signal is
    `LaunchError.failed` saying which. A launcher is a handle: its copies are the one launcher."""

    def run(self, argv: List[String]) raises LaunchError:
        """Runs `argv` to its end."""
        ...


comptime _SYSTEMCTL_NOT_LOADED: Int = 5
"""The exit code of `systemctl stop` for a unit systemd has not loaded, so that nothing of it runs: "Unit ... not loaded",
systemd's `EXIT_NOTINSTALLED` for its bus error `NoSuchUnit`. Every other failure of a stop has another code (4 for no
permission, 1 for the rest)."""


def _failure(argv: List[String], error: LaunchError) -> UnitControlError:
    """The error of the command `argv`, which the launcher ended with `error`."""
    return UnitControlError(" ".join(argv), String(error))


struct Systemctl[L: CommandLauncher](UnitControl, Copyable, Movable):
    """`UnitControl` by `systemctl`, each call one command through the launcher."""

    var _launcher: Self.L

    def __init__(out self, launcher: Self.L):
        self._launcher = launcher.copy()

    def launcher(self) -> Self.L:
        """The launcher the commands run through (a handle: it shares what the one inside holds)."""
        return self._launcher.copy()

    def _run(self, argv: List[String]) raises UnitControlError:
        try:
            self._launcher.run(argv)
        except e:
            raise _failure(argv, e)

    def daemon_reload(self) raises UnitControlError:
        """`systemctl daemon-reload`."""
        var argv = List[String]()
        argv.append("systemctl")
        argv.append("daemon-reload")
        self._run(argv)

    def stop_unit(self, unit: String) raises UnitControlError:
        """`systemctl stop -- <unit>`. Its exit 5 is no error: systemd has not loaded the unit (the run unit of a first install
        whose package was never installed), so it is not running. Every other failure is."""
        var argv = List[String]()
        argv.append("systemctl")
        argv.append("stop")
        argv.append("--")
        argv.append(unit)
        try:
            self._launcher.run(argv)
        except e:
            if e.kind == LaunchError.EXIT and e.code == _SYSTEMCTL_NOT_LOADED:
                return
            raise _failure(argv, e)

    def start_unit(self, unit: String) raises UnitControlError:
        """`systemctl start -- <unit>`."""
        var argv = List[String]()
        argv.append("systemctl")
        argv.append("start")
        argv.append("--")
        argv.append(unit)
        self._run(argv)

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        """`systemctl is-active --quiet -- <unit>`: exit 0 is active. Any other end, a command that could not run included,
        reads as not active: the launcher does not tell the two apart, and a caller that waits for a unit keeps asking until
        its own bound."""
        var argv = List[String]()
        argv.append("systemctl")
        argv.append("is-active")
        argv.append("--quiet")
        argv.append("--")
        argv.append(unit)
        try:
            self._run(argv)
        except:
            return False
        return True
