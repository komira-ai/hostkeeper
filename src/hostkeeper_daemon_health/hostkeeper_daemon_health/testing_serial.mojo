# =============================================================================
# testing_serial.mojo -- what the tests of the serial console baseline stand on: a scripted `systemctl` and `update-grub`, a
# clock a test sets, a log that records, and a host in a scratch directory.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/src/serial_baseline_tests.rs (`Sim`, `Runner`, `Clock`, `Host`): the real
# baseline over a scripted process port (a `systemctl` and an `update-grub` that keep their own state) and a scratch directory (no
# real `/etc`, `/boot` or `/proc`), looked at on a clock a test sets.
#
# Deviations from the Rust:
#   * The Rust `Sim`'s atomics and mutexes are one state behind an `ArcPointer` (the tests run on one thread); `Runner` is
#     `SimRunner`, `Clock` is `SettableClock`, and the `RecordingLog` of hostkeeper_link's `testing` is here over the `Notes` of
#     `hostkeeper_steps.fakes`.
#   * The sim records each run's deadline in milliseconds beside its line, and has a second way to fail a command, `fail_run`:
#     the program cannot be run at all (the Rust sim only exits 1).
#   * The `Host` keeps the baseline in a field a test replaces (`baseline_of` builds one over the host's own places).
#   * `Host.expect` asserts a look's report by its port, state and detail, where the Rust compares `(state, detail)` pairs.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_config.serial_console import GETTY_DROP_IN, SerialConsole
from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput, CommandRunner
from hostkeeper_steps._sys import chmod, geteuid, join, mkdir_p, write_private
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.link_seam import Log, UnixClock
from hostkeeper_daemon_health.serial_baseline import BaselinePaths, BaselineTools, SerialBaseline
from hostkeeper_daemon_health.serial_baseline_files import parent_of
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime UNIT = "serial-getty@ttyS1.service"
"""The getty unit of the port `ttyS1`."""


struct RecordingLog(Log, Copyable, Movable):
    """A log that keeps its lines; its copies share them."""

    var _notes: Notes

    def __init__(out self):
        self._notes = Notes()

    def line(self, text: String):
        self._notes.add(text)

    def lines(self) -> List[String]:
        """Every line logged, in order."""
        return self._notes.lines()


struct SettableClock(UnixClock, Copyable, Movable):
    """A unix clock a test sets; its copies share the time."""

    var _now: ArcPointer[UInt64]

    def __init__(out self):
        self._now = ArcPointer[UInt64](0)

    def set(self, now: UInt64):
        """Makes the clock, and every copy of it, read `now`."""
        self._now[] = now

    def unix_secs(self) -> UInt64:
        return self._now[]


struct _SimState(Movable):
    var enabled: Bool
    var active: Bool
    var menu_made: Bool
    var stale: Bool
    var fail: String
    var error: String
    var menu: String
    var menu_text: String
    var calls: List[String]
    var deadlines: List[UInt64]

    def __init__(out self, menu: String, menu_text: String):
        self.enabled = False
        self.active = False
        self.menu_made = True
        self.stale = False
        self.fail = String()
        self.error = String()
        self.menu = menu.copy()
        self.menu_text = menu_text.copy()
        self.calls = List[String]()
        self.deadlines = List[UInt64]()


def _output(code: Int32, text: String) -> CommandOutput:
    return CommandOutput(Optional[Int32](code), List[UInt8](text.as_bytes()), False)


def _file_name(path: String) -> String:
    """The last name of `path`, which holds a slash (the baseline runs its programs by absolute path)."""
    return String(path[byte = path.rfind("/").or_else(-1) + 1 :])


struct Sim(Copyable, Movable):
    """The scripted `systemctl` and `update-grub`: the getty's enabled and active state, which command fails, and whether
    `update-grub` makes the menu hold the argument. A copy shares the state."""

    var _s: ArcPointer[_SimState]

    def __init__(out self, menu: String, menu_text: String):
        self._s = ArcPointer[_SimState](_SimState(menu, menu_text))

    def lines(self) -> List[String]:
        """Every run, as the program's file name and its arguments on one line."""
        return self._s[].calls.copy()

    def deadlines(self) -> List[UInt64]:
        """The deadline of every run, in milliseconds."""
        return self._s[].deadlines.copy()

    def fail(self, word: String):
        """The command whose first word is `word` exits 1 (`update-grub` for that program); an empty word fails none."""
        self._s[].fail = word.copy()

    def fail_run(self, word: String):
        """The command whose first word is `word` cannot be run at all."""
        self._s[].error = word.copy()

    def set_enabled(self, value: Bool):
        self._s[].enabled = value

    def set_active(self, value: Bool):
        self._s[].active = value

    def set_stale(self, value: Bool):
        self._s[].stale = value

    def set_menu_made(self, value: Bool):
        self._s[].menu_made = value

    def is_stale(self) -> Bool:
        return self._s[].stale

    def answer(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        """The answer of the run `argv`, and its effect on the state."""
        var program = _file_name(argv[0])
        var line = program.copy()
        for i in range(1, len(argv)):
            line += " " + argv[i]
        self._s[].calls.append(line)
        self._s[].deadlines.append(deadline_ms)
        var word = String("update-grub") if program == "update-grub" else argv[1].copy()
        if self._s[].error == word:
            raise RunError.failed(argv[0], "scripted")
        if self._s[].fail == word:
            return _output(1, "")
        if word == "update-grub":
            if self._s[].menu_made:
                try:
                    write_private(self._s[].menu, self._s[].menu_text.as_bytes())
                except e:
                    self._s[].calls.append(String("the menu was not written: ", e))
        elif word == "show":
            if self._s[].fail == "blank-show":
                return _output(0, "")
            return _output(
                0,
                String(
                    "junk line\nActiveState=",
                    "active" if self._s[].active else "inactive",
                    "\nUnitFileState=",
                    "enabled" if self._s[].enabled else "disabled",
                    "\nNeedDaemonReload=",
                    "yes" if self._s[].stale else "no",
                    "\n",
                ),
            )
        elif word == "daemon-reload":
            self._s[].stale = False
        elif word == "enable":
            self._s[].enabled = True
        elif word == "start" or word == "restart":
            self._s[].active = True
        return _output(0, "")


struct SimRunner(CommandRunner, Copyable, Movable):
    """The command runner over a `Sim`."""

    var sim: Sim

    def __init__(out self, sim: Sim):
        self.sim = sim.copy()

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        return self.sim.answer(argv, deadline_ms)


comptime HostBaseline = SerialBaseline[SimRunner, SettableClock, RecordingLog]
"""The baseline a test host holds."""


def write_text(path: String, text: String) raises:
    """Writes the file `path` with `text`, made when missing (its directory must be there)."""
    write_private(path, text.as_bytes())


def assert_lines(actual: List[String], expected: List[String], what: String) raises:
    """Asserts two lists of lines are equal, printing both as text on a difference."""
    assert_equal(String("\n").join(actual), String("\n").join(expected), what)
    assert_equal(len(actual), len(expected), what)


def show() -> String:
    """The line the sim records for the baseline's `systemctl show`."""
    return String("systemctl show -p ActiveState,UnitFileState,NeedDaemonReload ", UNIT)


struct Host(Movable):
    """A host in scratch: no baseline file, a getty that is disabled and stopped, an `update-grub` that makes the menu, and a
    running kernel whose command line holds the port's argument."""

    var scratch: Scratch
    var root: String
    var port: SerialConsole
    var paths: BaselinePaths
    var tools: BaselineTools
    var sim: Sim
    var clock: SettableClock
    var log: RecordingLog
    var baseline: HostBaseline

    def __init__(out self, name: String, port_name: String) raises:
        self.scratch = Scratch.new(name)
        self.root = self.scratch.path.copy()
        self.port = SerialConsole.parse(port_name)
        self.paths = BaselinePaths(
            join(self.root, "etc/default/grub.d/99_hostkeeper.cfg"),
            join(self.root, "etc/systemd/system/getty.d/99_hostkeeper.conf"),
            join(self.root, "boot/grub/grub.cfg"),
            join(self.root, "proc-cmdline"),
        )
        self.tools = BaselineTools(join(self.root, "systemctl"), join(self.root, "update-grub"))
        write_text(self.tools.update_grub, "")
        mkdir_p(join(self.root, "boot/grub"))
        write_text(self.paths.cmdline, String("BOOT_IMAGE=/vmlinuz ro ", self.port.kernel_argument(), "\n"))
        self.sim = Sim(
            self.paths.grub_cfg, String("linux /vmlinuz console=tty0 ", self.port.kernel_argument(), " ro\n")
        )
        self.clock = SettableClock()
        self.log = RecordingLog()
        self.baseline = Self.baseline_of(self.port, self.paths, self.tools, self.sim, self.clock, self.log)

    @staticmethod
    def baseline_of(
        port: SerialConsole,
        paths: BaselinePaths,
        tools: BaselineTools,
        sim: Sim,
        clock: SettableClock,
        log: RecordingLog,
    ) -> HostBaseline:
        """A baseline over the given places, written as the test's user."""
        return HostBaseline(port, paths, tools, SimRunner(sim), geteuid(), clock, log)

    def rebuilt(self) -> HostBaseline:
        """A new baseline over this host's places (no last look, nothing owed), as a restarted daemon has."""
        return Self.baseline_of(self.port, self.paths, self.tools, self.sim, self.clock, self.log)

    def in_place(self) raises:
        """Puts the whole baseline in place: both files, the menu, an enabled and running getty."""
        var paths = List[String]()
        var texts = List[String]()
        paths.append(self.paths.grub_file)
        texts.append(self.port.grub_defaults())
        paths.append(self.paths.getty_drop_in)
        texts.append(String(GETTY_DROP_IN))
        paths.append(self.paths.grub_cfg)
        texts.append(String("linux /vmlinuz ", self.port.kernel_argument(), "\n"))
        for i in range(len(paths)):
            mkdir_p(parent_of(paths[i]))
            write_text(paths[i], texts[i])
            chmod(paths[i], 0o644)
        self.sim.set_enabled(True)
        self.sim.set_active(True)

    def done(self):
        """Ends the host's use: a test calls it last, so that its scratch directory (removed when the host is dropped, which Mojo
        does after the host's last use) is there for the whole test."""
        pass

    def lines(self) -> List[String]:
        """Every run of the sim."""
        return self.sim.lines()

    def expect(self, now: UInt64, state: String, detail: String) raises:
        """Looks at `now` and asserts the report names the port, and says `state` and `detail`."""
        self.clock.set(now)
        var report = self.baseline.report()
        assert_true(Bool(report), "a report")
        var seen = report.value().copy()
        assert_equal(seen.port, self.port.as_str())
        assert_equal(seen.state, state, "the state of the look at " + String(now))
        assert_equal(seen.detail, detail, "the detail of the look at " + String(now))

    def look(self, now: UInt64) raises:
        """Looks at `now`, whatever it comes to."""
        self.clock.set(now)
        _ = self.baseline.report()
