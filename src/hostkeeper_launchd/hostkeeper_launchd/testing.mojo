# =============================================================================
# testing.mojo -- what the tests of this package, and of the packages built on it, stand on: the scripted `launchctl`, a stateful
# fake of launchd, a pace that moves when it is slept on, a step log that keeps what it is given, and fake pid and file lookups.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/fake.rs and fake_launchd.rs, and of the `SimLaunchd` and `FakePace` of its tests'
# support module. Each fake is a handle: its copies share one state behind a lock, so a test keeps one and hands the other to the
# code under test.
#
# - `FakeLaunchctl` answers an exact argument list from a queue (`then`, `then_error`: one answer for one call) and then from a
#   steady answer (`always`); a call it has no answer for fails as a spawn error. Deviations from the Rust: `then` answers in the
#   order of the calls of that argument list.
# - `FakeLaunchd` is launchd: it holds jobs and answers `print`, `bootstrap`, `bootout`, `kickstart`, `enable`, `disable` and
#   `print-disabled`. A `bootstrap` reads the plist it is given (komira's `plist.read_plist`) for the program arguments and the two
#   output paths, and a job ends as it was scripted (`then_ends`, `always_ends`, `crash`, `unload`): after a number of prints it
#   answers as ended with a code or a signal, writes its scripted output to those paths, or is unloaded. The `SimLaunchd` of the Rust
#   tests, which ran a script of its own, is this fake with `Ending`s.
# - `FakePace` is a clock that moves only when it is slept on.
# - `KeptLog` is a `StepLog` that keeps each run it is given.
# - `FakePidInfo` and `FakeFileIdentity` script `procid`'s two lookups.
# =============================================================================

from std.memory import ArcPointer

from plist import read_plist
from sync import SpinMutex

from hostkeeper_launchd.launchctl import Launchctl, LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.launcher import Pace
from hostkeeper_launchd.procid import FileId, FileIdentity, PidInfo, PidInfoError, StdFileIdentity
from hostkeeper_steps._sys import IoError, lstat, read_file, write_private
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured, StepLog
from libc.owned_fd import OwnedFd


def words(text: String) -> List[String]:
    """The words of `text`, split at each space: an argument list written as the command line."""
    var out = List[String]()
    for word in text.split(" "):
        out.append(String(word))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


# ----------------------------------------------------------------------------------------------------------------------
# FakeLaunchctl
# ----------------------------------------------------------------------------------------------------------------------


struct _Answer(Copyable, Movable):
    var output: Optional[LaunchctlOutput]
    var error: Optional[LaunchctlError]

    def __init__(out self, var output: Optional[LaunchctlOutput], var error: Optional[LaunchctlError]):
        self.output = output^
        self.error = error^


struct _Entry(Copyable, Movable):
    var key: String
    var queue: List[_Answer]
    var next: Int
    var steady: Optional[_Answer]

    def __init__(out self, key: String):
        self.key = key.copy()
        self.queue = List[_Answer]()
        self.next = 0
        self.steady = Optional[_Answer]()


struct _CtlState(Movable):
    var lock: SpinMutex
    var entries: List[_Entry]
    var calls: List[List[String]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.entries = List[_Entry]()
        self.calls = List[List[String]]()


def _slot(mut entries: List[_Entry], key: String) -> Int:
    for i in range(len(entries)):
        if entries[i].key == key:
            return i
    entries.append(_Entry(key))
    return len(entries) - 1


struct FakeLaunchctl(Launchctl, Copyable, Movable):
    """A `launchctl` that answers what it is told, per exact argument list."""

    var _state: ArcPointer[_CtlState]

    def __init__(out self):
        self._state = ArcPointer[_CtlState](_CtlState())

    def then(self, args: List[String], var answer: LaunchctlOutput):
        """The next call of `args` that has no earlier queued answer is answered `answer`."""
        self._state[].lock.lock()
        var at = _slot(self._state[].entries, " ".join(args))
        self._state[].entries[at].queue.append(_Answer(Optional[LaunchctlOutput](answer^), Optional[LaunchctlError]()))
        self._state[].lock.unlock()

    def then_error(self, args: List[String], var error: LaunchctlError):
        """The next call of `args` that has no earlier queued answer fails with `error`."""
        self._state[].lock.lock()
        var at = _slot(self._state[].entries, " ".join(args))
        self._state[].entries[at].queue.append(_Answer(Optional[LaunchctlOutput](), Optional[LaunchctlError](error^)))
        self._state[].lock.unlock()

    def always(self, args: List[String], var answer: LaunchctlOutput):
        """Every call of `args` once its queue is used up is answered `answer`."""
        self._state[].lock.lock()
        var at = _slot(self._state[].entries, " ".join(args))
        self._state[].entries[at].steady = Optional[_Answer](
            _Answer(Optional[LaunchctlOutput](answer^), Optional[LaunchctlError]())
        )
        self._state[].lock.unlock()

    def calls(self) -> List[List[String]]:
        """Every call, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        var key = " ".join(args)
        self._state[].lock.lock()
        self._state[].calls.append(args.copy())
        var found = Optional[_Answer]()
        for i in range(len(self._state[].entries)):
            if self._state[].entries[i].key == key:
                if self._state[].entries[i].next < len(self._state[].entries[i].queue):
                    found = Optional[_Answer](self._state[].entries[i].queue[self._state[].entries[i].next].copy())
                    self._state[].entries[i].next += 1
                elif self._state[].entries[i].steady:
                    found = Optional[_Answer](self._state[].entries[i].steady.value().copy())
        self._state[].lock.unlock()
        if not found:
            raise LaunchctlError.spawn(key, "the fake has no answer")
        var answer = found.take()
        if answer.error:
            raise answer.error.take()
        return answer.output.take()


# ----------------------------------------------------------------------------------------------------------------------
# FakePace, KeptLog
# ----------------------------------------------------------------------------------------------------------------------


struct _PaceState(Movable):
    var lock: SpinMutex
    var now_ms: UInt64
    var slept: List[UInt64]

    def __init__(out self):
        self.lock = SpinMutex()
        self.now_ms = 0
        self.slept = List[UInt64]()


struct FakePace(Pace, Copyable, Movable):
    """A pace that moves only when it is slept on, by the time asked."""

    var _state: ArcPointer[_PaceState]

    def __init__(out self):
        self._state = ArcPointer[_PaceState](_PaceState())

    def elapsed_ms(self) -> UInt64:
        self._state[].lock.lock()
        var now = self._state[].now_ms
        self._state[].lock.unlock()
        return now

    def sleep_ms(self, ms: UInt64):
        self._state[].lock.lock()
        self._state[].slept.append(ms)
        self._state[].now_ms += ms
        self._state[].lock.unlock()

    def slept(self) -> List[UInt64]:
        """The milliseconds of every sleep, in order."""
        self._state[].lock.lock()
        var out = self._state[].slept.copy()
        self._state[].lock.unlock()
        return out^


struct LoggedRun(Copyable, Movable):
    """One run a `KeptLog` was given."""

    var unit: String
    var code: Optional[Int]
    var stdout: String
    var stderr: String

    def __init__(out self, unit: String, code: Optional[Int], stdout: String, stderr: String):
        self.unit = unit.copy()
        self.code = code
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()


struct _LogState(Movable):
    var lock: SpinMutex
    var runs: List[LoggedRun]

    def __init__(out self):
        self.lock = SpinMutex()
        self.runs = List[LoggedRun]()


struct KeptLog(StepLog, Copyable, Movable):
    """A step log that keeps each run it is given."""

    var _state: ArcPointer[_LogState]

    def __init__(out self):
        self._state = ArcPointer[_LogState](_LogState())

    def log(self, unit: String, captured: Captured):
        var out = captured.stdout.bytes()
        var err = captured.stderr.bytes()
        self._state[].lock.lock()
        self._state[].runs.append(LoggedRun(unit, captured.code, utf8_lossy(Span(out)), utf8_lossy(Span(err))))
        self._state[].lock.unlock()

    def entries(self) -> List[LoggedRun]:
        self._state[].lock.lock()
        var out = self._state[].runs.copy()
        self._state[].lock.unlock()
        return out^


# ----------------------------------------------------------------------------------------------------------------------
# FakePidInfo, FakeFileIdentity
# ----------------------------------------------------------------------------------------------------------------------


struct _Pid(Copyable, Movable):
    var pid: UInt32
    var path: String
    var start_time: UInt64
    var has_image: Bool
    var image: FileId

    def __init__(out self, pid: UInt32, path: String, start_time: UInt64, has_image: Bool, image: FileId):
        self.pid = pid
        self.path = path.copy()
        self.start_time = start_time
        self.has_image = has_image
        self.image = image


struct _PidState(Movable):
    var lock: SpinMutex
    var pids: List[_Pid]

    def __init__(out self):
        self.lock = SpinMutex()
        self.pids = List[_Pid]()


struct FakePidInfo(PidInfo, Copyable, Movable):
    """A pid table the tests write: each pid has a path, a start time and an image."""

    var _state: ArcPointer[_PidState]

    def __init__(out self):
        self._state = ArcPointer[_PidState](_PidState())

    def set(self, pid: UInt32, path: String, start_time: UInt64, image: FileId):
        self._state[].lock.lock()
        self._state[].pids.append(_Pid(pid, path, start_time, True, image))
        self._state[].lock.unlock()

    def set_path_only(self, pid: UInt32, path: String):
        """A pid that has a path and a start time but whose image cannot be read."""
        self._state[].lock.lock()
        self._state[].pids.append(_Pid(pid, path, UInt64(1), False, FileId(0, 0)))
        self._state[].lock.unlock()

    def _find(self, pid: UInt32) raises PidInfoError -> _Pid:
        self._state[].lock.lock()
        var found = Optional[_Pid]()
        for i in range(len(self._state[].pids)):
            if self._state[].pids[i].pid == pid:
                found = Optional[_Pid](self._state[].pids[i].copy())
        self._state[].lock.unlock()
        if not found:
            raise PidInfoError(pid, "no such process")
        return found.take()

    def path(self, pid: UInt32) raises PidInfoError -> String:
        return self._find(pid).path.copy()

    def start_time(self, pid: UInt32) raises PidInfoError -> UInt64:
        return self._find(pid).start_time

    def image(self, pid: UInt32) raises PidInfoError -> FileId:
        var found = self._find(pid)
        if not found.has_image:
            raise PidInfoError(pid, "the fake has no image")
        return found.image


struct _IdState(Movable):
    var lock: SpinMutex
    var by_path: List[FileId]
    var next_path: Int
    var by_open: List[FileId]
    var next_open: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.by_path = List[FileId]()
        self.next_path = 0
        self.by_open = List[FileId]()
        self.next_open = 0


struct FakeFileIdentity(FileIdentity, Copyable, Movable):
    """Identities that answer what a test queued, and the file system's own when nothing is queued."""

    var _state: ArcPointer[_IdState]

    def __init__(out self):
        self._state = ArcPointer[_IdState](_IdState())

    def then_path(self, id: FileId):
        """The next lookup by path answers `id`."""
        self._state[].lock.lock()
        self._state[].by_path.append(id)
        self._state[].lock.unlock()

    def then_open(self, id: FileId):
        """The next lookup by open file answers `id`."""
        self._state[].lock.lock()
        self._state[].by_open.append(id)
        self._state[].lock.unlock()

    def device_inode(self, path: String) raises IoError -> FileId:
        self._state[].lock.lock()
        var at = self._state[].next_path
        var queued = at < len(self._state[].by_path)
        var id = FileId(0, 0)
        if queued:
            id = self._state[].by_path[at]
            self._state[].next_path += 1
        self._state[].lock.unlock()
        if queued:
            return id
        return StdFileIdentity().device_inode(path)

    def device_inode_of(self, fd: OwnedFd) raises IoError -> FileId:
        self._state[].lock.lock()
        var at = self._state[].next_open
        var queued = at < len(self._state[].by_open)
        var id = FileId(0, 0)
        if queued:
            id = self._state[].by_open[at]
            self._state[].next_open += 1
        self._state[].lock.unlock()
        if queued:
            return id
        return StdFileIdentity().device_inode_of(fd)


# ----------------------------------------------------------------------------------------------------------------------
# FakeLaunchd
# ----------------------------------------------------------------------------------------------------------------------


struct Ending(Copyable, Movable):
    """How a scripted job ends."""

    comptime EXIT: Int = 0
    comptime SIGNAL: Int = 1
    comptime UNLOAD: Int = 2
    var kind: Int
    var code: Int
    var stdout: String
    var stderr: String

    def __init__(out self, kind: Int, code: Int, stdout: String, stderr: String):
        self.kind = kind
        self.code = code
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()

    @staticmethod
    def exit(code: Int, stdout: String, stderr: String) -> Self:
        """The job exits with `code` after writing `stdout` and `stderr`."""
        return Self(Self.EXIT, code, stdout, stderr)

    @staticmethod
    def signal(number: Int, stdout: String, stderr: String) -> Self:
        """The job is ended by the signal `number` after writing `stdout` and `stderr`."""
        return Self(Self.SIGNAL, number, stdout, stderr)

    @staticmethod
    def unload() -> Self:
        """The job is no longer loaded: someone booted it out."""
        return Self(Self.UNLOAD, 0, String(), String())


struct _Fate(Copyable, Movable):
    var label: String
    var after_prints: Int
    var ending: Ending

    def __init__(out self, label: String, after_prints: Int, var ending: Ending):
        self.label = label.copy()
        self.after_prints = after_prints
        self.ending = ending^


struct LaunchdJob(Copyable, Movable):
    """What the fake holds of a job it loaded: its plist, whether it runs, how many times it started, the program arguments the
    plist names and the modes the job's directory and files had when it was bootstrapped."""

    var plist: String
    var running: Bool
    var runs: Int
    var arguments: List[String]
    var dir_mode: Int
    var plist_mode: Int
    var stdout_mode: Int
    var stderr_mode: Int

    def __init__(out self):
        self.plist = String()
        self.running = False
        self.runs = 0
        self.arguments = List[String]()
        self.dir_mode = 0
        self.plist_mode = 0
        self.stdout_mode = 0
        self.stderr_mode = 0


struct _Job(Copyable, Movable):
    var label: String
    var record: LaunchdJob
    var pid: Int
    var prints: Int
    var fate: Optional[_Fate]
    var last_exit: Optional[Int]
    var last_signal: Optional[Int]
    var stdout_path: String
    var stderr_path: String

    def __init__(out self, label: String):
        self.label = label.copy()
        self.record = LaunchdJob()
        self.pid = 0
        self.prints = 0
        self.fate = Optional[_Fate]()
        self.last_exit = Optional[Int]()
        self.last_signal = Optional[Int]()
        self.stdout_path = String()
        self.stderr_path = String()


struct _DState(Movable):
    var lock: SpinMutex
    var jobs: List[_Job]
    var history: List[_Job]
    var calls: List[List[String]]
    var queued: List[_Fate]
    var steady: List[_Fate]
    var idle: List[String]
    var fail_bootstrap: List[String]
    var fail_print: List[String]
    var fail_print_text: List[String]
    var fail_after_load: List[String]
    var fail_after_load_text: List[String]
    var fail_verb: List[String]
    var fail_verb_why: List[String]
    var disabled_labels: List[String]
    var disabled_flags: List[Bool]
    var next_pid: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.jobs = List[_Job]()
        self.history = List[_Job]()
        self.calls = List[List[String]]()
        self.queued = List[_Fate]()
        self.steady = List[_Fate]()
        self.idle = List[String]()
        self.fail_bootstrap = List[String]()
        self.fail_print = List[String]()
        self.fail_print_text = List[String]()
        self.fail_after_load = List[String]()
        self.fail_after_load_text = List[String]()
        self.fail_verb = List[String]()
        self.fail_verb_why = List[String]()
        self.disabled_labels = List[String]()
        self.disabled_flags = List[Bool]()
        self.next_pid = 4000


def _index(jobs: List[_Job], label: String) -> Int:
    for i in range(len(jobs)):
        if jobs[i].label == label:
            return i
    return -1


def _contains(items: List[String], text: String) -> Bool:
    for item in items:
        if item == text:
            return True
    return False


def _strip_system(arg: String) -> String:
    if arg.startswith("system/"):
        return String(arg[byte=7:])
    return arg.copy()


def _stem(path: String) -> String:
    var name = path.copy()
    var slash = name.rfind("/").or_else(-1)
    if slash >= 0:
        var tail = String(name[byte = slash + 1 :])
        name = tail^
    if name.endswith(".plist"):
        var head = String(name[byte = 0 : name.byte_length() - 6])
        name = head^
    return name^


def _parent(path: String) -> String:
    var slash = path.rfind("/").or_else(-1)
    if slash <= 0:
        return String("/")
    return String(path[byte=0:slash])


def _mode(path: String) raises IoError -> Int:
    """The permission bits of `path`; 0 when nothing is there."""
    var found = lstat(path)
    if not found:
        return 0
    return found.value().mode & 0o7777


def _load(plist_path: String, mut job: _Job) raises:
    """Reads the plist the job was bootstrapped from: its arguments, its output paths and the modes of its files."""
    var text = utf8_lossy(Span(read_file(plist_path)))
    var dict = read_plist(text.as_bytes())
    var args = dict.get("ProgramArguments").copy()
    for i in range(len(args)):
        job.record.arguments.append(args.at(i).as_string())
    job.stdout_path = dict.get("StandardOutPath").as_string()
    job.stderr_path = dict.get("StandardErrorPath").as_string()
    job.record.plist = text^
    job.record.plist_mode = _mode(plist_path)
    job.record.dir_mode = _mode(_parent(plist_path))
    job.record.stdout_mode = _mode(job.stdout_path)
    job.record.stderr_mode = _mode(job.stderr_path)


struct FakeLaunchd(Launchctl, Copyable, Movable):
    """A stateful fake of launchd."""

    var _s: ArcPointer[_DState]

    def __init__(out self):
        self._s = ArcPointer[_DState](_DState())

    # -- the script ------------------------------------------------------------------------------------------------------

    def preload(self, label: String, plist: String, running: Bool):
        """A job that is loaded already, running or not."""
        self._s[].lock.lock()
        var job = _Job(label)
        job.record.plist = plist.copy()
        job.record.running = running
        if running:
            job.record.runs = 1
            job.pid = self._s[].next_pid
            self._s[].next_pid += 1
        self._s[].jobs.append(job^)
        self._s[].lock.unlock()

    def idle_on_load(self, label: String):
        """A `bootstrap` of `label` loads the job and never starts it."""
        self._s[].lock.lock()
        self._s[].idle.append(label.copy())
        self._s[].lock.unlock()

    def fail_bootstrap(self, label: String):
        """A `bootstrap` of `label` fails with launchd's I/O error."""
        self._s[].lock.lock()
        self._s[].fail_bootstrap.append(label.copy())
        self._s[].lock.unlock()

    def fail_print_with(self, label: String, stderr: String):
        """Every `print` of `label` exits 5 with `stderr`."""
        self._s[].lock.lock()
        self._s[].fail_print.append(label.copy())
        self._s[].fail_print_text.append(stderr.copy())
        self._s[].lock.unlock()

    def fail_prints_after_load(self, label: String, stderr: String):
        """Every `print` of `label` while it is loaded exits 9 with `stderr`."""
        self._s[].lock.lock()
        self._s[].fail_after_load.append(label.copy())
        self._s[].fail_after_load_text.append(stderr.copy())
        self._s[].lock.unlock()

    def fail_run_of(self, verb: String, why: String):
        """A call whose first argument is `verb` cannot be run."""
        self._s[].lock.lock()
        self._s[].fail_verb.append(verb.copy())
        self._s[].fail_verb_why.append(why.copy())
        self._s[].lock.unlock()

    def then_ends(self, label: String, after_prints: Int, var ending: Ending):
        """The next start of `label` that has no earlier queued fate ends as `ending` once `after_prints` prints have shown it
        running."""
        self._s[].lock.lock()
        self._s[].queued.append(_Fate(label, after_prints, ending^))
        self._s[].lock.unlock()

    def always_ends(self, label: String, after_prints: Int, var ending: Ending):
        """Every start of `label` after the queued ones ends as `ending`."""
        self._s[].lock.lock()
        self._s[].steady.append(_Fate(label, after_prints, ending^))
        self._s[].lock.unlock()

    def always_runs(self, label: String):
        """Every start of `label` runs without end: no fate is scripted for it."""
        pass

    def crash(self, label: String):
        """Every start of `label` ends at once with exit code 1."""
        self.always_ends(label, 0, Ending.exit(1, "", ""))

    def unload(self, label: String):
        """Every start of `label` is unloaded at its first print."""
        self.always_ends(label, 0, Ending.unload())

    # -- what it holds -----------------------------------------------------------------------------------------------------

    def job_record(self, label: String) -> Optional[LaunchdJob]:
        """The job `label` as launchd holds it now; nothing when it is not loaded."""
        self._s[].lock.lock()
        var at = _index(self._s[].jobs, label)
        var out = Optional[LaunchdJob]()
        if at >= 0:
            out = Optional[LaunchdJob](self._s[].jobs[at].record.copy())
        self._s[].lock.unlock()
        return out^

    def last_loaded(self, label: String) -> Optional[LaunchdJob]:
        """The job `label` as it was when it was last bootstrapped, whether or not it is loaded now."""
        self._s[].lock.lock()
        var at = _index(self._s[].history, label)
        var out = Optional[LaunchdJob]()
        if at >= 0:
            out = Optional[LaunchdJob](self._s[].history[at].record.copy())
        self._s[].lock.unlock()
        return out^

    def calls(self) -> List[List[String]]:
        """Every call, in order."""
        self._s[].lock.lock()
        var out = self._s[].calls.copy()
        self._s[].lock.unlock()
        return out^

    # -- the commands ------------------------------------------------------------------------------------------------------

    def run(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        self._s[].lock.lock()
        self._s[].calls.append(args.copy())
        var answer = LaunchctlOutput.success("")
        var failure = Optional[LaunchctlError]()
        try:
            answer = self._dispatch(args)
        except e:
            failure = Optional[LaunchctlError](e^)
        self._s[].lock.unlock()
        if failure:
            raise failure.take()
        return answer^

    def _dispatch(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        var joined = " ".join(args)
        if len(args) == 0:
            raise LaunchctlError.spawn(joined, "the fake launchd does not know this command")
        var verb = args[0].copy()
        for i in range(len(self._s[].fail_verb)):
            if self._s[].fail_verb[i] == verb:
                raise LaunchctlError.spawn(verb, self._s[].fail_verb_why[i])
        if verb == "print" and len(args) == 2:
            return self._print(_strip_system(args[1]))
        if verb == "bootstrap" and len(args) == 3:
            return self._bootstrap(args[2])
        if verb == "bootout" and len(args) == 2:
            var at = _index(self._s[].jobs, _strip_system(args[1]))
            if at < 0:
                return LaunchctlOutput.exit(3, "Boot-out failed: 3: No such process")
            _ = self._s[].jobs.pop(at)
            return LaunchctlOutput.success("")
        if verb == "kickstart" and (len(args) == 2 or (len(args) == 3 and args[1] == "-k")):
            return self._kickstart(_strip_system(args[len(args) - 1]), len(args) == 3)
        if (verb == "enable" or verb == "disable") and len(args) == 2:
            var label = _strip_system(args[1])
            var at = -1
            for i in range(len(self._s[].disabled_labels)):
                if self._s[].disabled_labels[i] == label:
                    at = i
            if at < 0:
                self._s[].disabled_labels.append(label^)
                self._s[].disabled_flags.append(verb == "disable")
            else:
                self._s[].disabled_flags[at] = verb == "disable"
            return LaunchctlOutput.success("")
        if verb == "print-disabled" and len(args) == 2:
            var text = String("disabled services = {\n")
            for i in range(len(self._s[].disabled_labels)):
                text += '\t"' + self._s[].disabled_labels[i] + '" => '
                text += "disabled\n" if self._s[].disabled_flags[i] else "enabled\n"
            return LaunchctlOutput.success(text + "}\n")
        raise LaunchctlError.spawn(joined, "the fake launchd does not know this command")

    def _is_disabled(self, label: String) -> Bool:
        for i in range(len(self._s[].disabled_labels)):
            if self._s[].disabled_labels[i] == label:
                return self._s[].disabled_flags[i]
        return False

    def _print(self, label: String) -> LaunchctlOutput:
        for i in range(len(self._s[].fail_print)):
            if self._s[].fail_print[i] == label:
                return LaunchctlOutput.exit(5, self._s[].fail_print_text[i])
        var at = _index(self._s[].jobs, label)
        if at < 0:
            return LaunchctlOutput.exit(113, "Could not find service: system/" + label)
        for i in range(len(self._s[].fail_after_load)):
            if self._s[].fail_after_load[i] == label:
                return LaunchctlOutput.exit(9, self._s[].fail_after_load_text[i])
        if self._s[].jobs[at].record.running and self._s[].jobs[at].fate:
            self._s[].jobs[at].prints += 1
            if self._s[].jobs[at].prints > self._s[].jobs[at].fate.value().after_prints:
                if self._end(at):
                    return LaunchctlOutput.exit(113, "Could not find service: system/" + label)
        ref job = self._s[].jobs[at]
        var text = "system/" + label + " = {\n\tactive count = " + String(1 if job.record.running else 0) + "\n"
        text += "\tpath = " + job.record.plist + "\n"
        text += "\tstate = " + ("running" if job.record.running else "not running") + "\n"
        if job.record.running:
            text += "\tpid = " + String(job.pid) + "\n"
        text += "\truns = " + String(job.record.runs) + "\n"
        if job.last_exit:
            text += "\tlast exit code = " + String(job.last_exit.value()) + "\n"
        else:
            text += "\tlast exit code = (never exited)\n"
        if job.last_signal:
            text += "\tlast terminating signal = Killed: " + String(job.last_signal.value()) + "\n"
        return LaunchctlOutput.success(text + "}\n")

    def _end(self, at: Int) -> Bool:
        """Ends the job at `at` as its fate says; True when that unloads it."""
        var ending = self._s[].jobs[at].fate.value().ending.kind
        var code = self._s[].jobs[at].fate.value().ending.code
        var out = self._s[].jobs[at].fate.value().ending.stdout.copy()
        var err = self._s[].jobs[at].fate.value().ending.stderr.copy()
        if ending == Ending.UNLOAD:
            _ = self._s[].jobs.pop(at)
            return True
        self._s[].jobs[at].record.running = False
        if ending == Ending.EXIT:
            self._s[].jobs[at].last_exit = Optional[Int](code)
        else:
            self._s[].jobs[at].last_signal = Optional[Int](code)
        try:
            if out.byte_length() > 0:
                write_private(self._s[].jobs[at].stdout_path, out.as_bytes())
            if err.byte_length() > 0:
                write_private(self._s[].jobs[at].stderr_path, err.as_bytes())
        except:
            pass
        return False

    def _fate_for(self, label: String) -> Optional[_Fate]:
        for i in range(len(self._s[].queued)):
            if self._s[].queued[i].label == label:
                return Optional[_Fate](self._s[].queued.pop(i))
        for i in range(len(self._s[].steady)):
            if self._s[].steady[i].label == label:
                return Optional[_Fate](self._s[].steady[i].copy())
        return Optional[_Fate]()

    def _bootstrap(self, plist_path: String) -> LaunchctlOutput:
        var label = _stem(plist_path)
        if _contains(self._s[].fail_bootstrap, label) or self._is_disabled(label):
            return LaunchctlOutput.exit(5, "Bootstrap failed: 5: Input/output error")
        if _index(self._s[].jobs, label) >= 0:
            return LaunchctlOutput.exit(37, "Bootstrap failed: 37: Operation already in progress")
        var job = _Job(label)
        try:
            _load(plist_path, job)
        except:
            return LaunchctlOutput.exit(5, "Bootstrap failed: 5: Input/output error")
        job.record.runs = 1
        if not _contains(self._s[].idle, label):
            job.record.running = True
            job.pid = self._s[].next_pid
            self._s[].next_pid += 1
            job.fate = self._fate_for(label)
        else:
            job.record.runs = 0
        var kept = job.copy()
        var old = _index(self._s[].history, label)
        if old >= 0:
            _ = self._s[].history.pop(old)
        self._s[].history.append(kept^)
        self._s[].jobs.append(job^)
        return LaunchctlOutput.success("")

    def _kickstart(self, label: String, kill: Bool) -> LaunchctlOutput:
        var at = _index(self._s[].jobs, label)
        if at < 0:
            return LaunchctlOutput.exit(113, "Could not find service: system/" + label)
        if not self._s[].jobs[at].record.running or kill:
            self._s[].jobs[at].record.running = True
            self._s[].jobs[at].record.runs += 1
            self._s[].jobs[at].pid = self._s[].next_pid
            self._s[].next_pid += 1
            self._s[].jobs[at].prints = 0
        return LaunchctlOutput.success("")
