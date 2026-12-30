# =============================================================================
# stage_calls.mojo -- what the stage's package-manager parts share: reasons, deadlines, the package manager, the calls with the lock waited for, the sizes.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/stage.rs lines 1-345 less `Stage` (stage.mojo) and `Programs`, `Disk`
# (stage_programs.mojo): the reasons of the stage's deferrals, its two deadlines, `Manager` (apt-get, else dnf, else apk, as the
# maintenance look picks it), `Busy` (whether a run ended because the package manager's lock was held), `Download`, `Calls` (the
# program of the package manager run through `Programs`, a run again every `LOCK_POLL_SECS` while the lock is held, for at most the hook's
# `--package-lock-wait-secs` per run) and `scaled` (a decimal size in a unit, rounded up). Every failure of the stage is `KindError`
# deferred (exit 75): the stage changed nothing the host runs; its detail names the step and the exit code and the first line of the
# program's standard error, never a parameter.
#
# Deviations from the Rust:
#   * `Busy` is a struct over a tag, not a `fn` pointer; `Try<T>` and the closure of `Calls::waiting` are `Tried` and `Attempt` (decision S2);
#   * `Download.dir`/`what` are `String` (the Rust `&'static str`);
#   * `REASON_SCOPE_INVALID`, `REASON_NO_PACKAGE_MANAGER` and `REASON_OWN_PACKAGES_UNREADABLE` are `linux.mojo`'s (S1);
#   * `scaled` has no `u128` (S5): the fraction's share is computed from the quotient and the remainder of the unit by the scale;
#   * `not_run` is `tool_runner.run_failure` (the same texts: "<what> could not be run: <why>", "<what> did not finish within its deadline").
# =============================================================================

from hostkeeper_install.repository_wait import LOCK_POLL_SECS

from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_apk import APK, lock_held as apk_lock_held
from hostkeeper_daemon_maintenance.look_apt import APT_GET, lock_held as apt_lock_held
from hostkeeper_daemon_maintenance.look_dnf import DNF, lock_held as dnf_lock_held
from hostkeeper_daemon_maintenance.stage_programs import Programs
from hostkeeper_daemon_maintenance.texts import parse_u64, sat_sub_u64, split_once
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput, exit_failure, run_failure

comptime REASON_BUSY: String = "package_manager_busy"
"""A package manager's lock held past `--package-lock-wait-secs`."""
comptime REASON_LISTING_FAILED: String = "stage_listing_failed"
"""A refresh, listing or estimate that failed or could not be read."""
comptime REASON_STAGE_DIR: String = "stage_dir_failed"
"""A download directory that could not be made or measured."""
comptime REASON_SPACE_SHORT: String = "free_space_short"
"""Less free space than twice the download."""
comptime REASON_DOWNLOAD_FAILED: String = "stage_download_failed"
"""A download that failed."""
comptime LISTING_DEADLINE_SECS: UInt64 = 600
"""How long a refresh, a listing or an estimate may take."""
comptime DOWNLOAD_DEADLINE_SECS: UInt64 = 3600
"""How long the download may take; one stopped at it is deferred, and apt and dnf keep what they had downloaded."""


struct Manager(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The package manager of a Linux host."""

    comptime APT: Int = 0
    comptime DNF: Int = 1
    comptime APK: Int = 2

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def under(root: HostRoot) -> Optional[Manager]:
        """The first of apt-get, dnf, apk whose program is a file under `root`; none when none is."""
        for kind in range(3):
            var manager = Manager(kind)
            if root.is_file(manager.program()):
                return Optional[Manager](manager)
        return None

    def program(self) -> String:
        """The program's absolute path."""
        if self.kind == Self.APT:
            return String(APT_GET)
        if self.kind == Self.DNF:
            return String(DNF)
        return String(APK)

    def busy(self) -> Busy:
        """The lock test of the manager's runs."""
        if self.kind == Self.APT:
            return Busy.apt()
        if self.kind == Self.DNF:
            return Busy.dnf()
        return Busy.apk()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust Debug: `Apt`, `Dnf`, `Apk`."""
        if self.kind == Self.APT:
            writer.write("Apt")
        elif self.kind == Self.DNF:
            writer.write("Dnf")
        else:
            writer.write("Apk")


struct Busy(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether a run ended because the package manager's lock was held: its exit code and what it wrote (both streams of a command;
    nothing of a listing, whose standard error is not read)."""

    comptime NEVER: Int = 0
    """A simulation or a listing that opens nothing for writing."""
    comptime APT: Int = 1
    comptime DNF: Int = 2
    comptime APK: Int = 3

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def never() -> Busy:
        return Busy(Self.NEVER)

    @staticmethod
    def apt() -> Busy:
        return Busy(Self.APT)

    @staticmethod
    def dnf() -> Busy:
        return Busy(Self.DNF)

    @staticmethod
    def apk() -> Busy:
        return Busy(Self.APK)

    def held(self, code: Optional[Int], text: String) -> Bool:
        """Whether the run found the lock held; `text` is what the run wrote."""
        if self.kind == Self.APT:
            return apt_lock_held(code, text)
        if self.kind == Self.DNF:
            return dnf_lock_held(code, text)
        if self.kind == Self.APK:
            return apk_lock_held(code, text)
        return False

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.APT:
            writer.write("Apt")
        elif self.kind == Self.DNF:
            writer.write("Dnf")
        elif self.kind == Self.APK:
            writer.write("Apk")
        else:
            writer.write("Never")


struct Download(Copyable, Equatable, Movable, Writable):
    """What a package manager's plan says to download."""

    var dir: String
    """Where it lands (the directory whose free space is measured)."""
    var bytes: UInt64
    """The package manager's own estimate, more than 0."""
    var what: String
    """The step's name in a failure."""
    var args: List[String]
    """The download's arguments."""

    def __init__(out self, dir: String, bytes: UInt64, what: String, var args: List[String]):
        self.dir = dir.copy()
        self.bytes = bytes
        self.what = what.copy()
        self.args = args^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.dir == other.dir and self.bytes == other.bytes and self.what == other.what and self.args == other.args
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Download { dir: ", self.dir, ", bytes: ", self.bytes, ", what: ", self.what, ", args: [")
        for i in range(len(self.args)):
            if i > 0:
                writer.write(", ")
            writer.write(self.args[i])
        writer.write("] }")


struct Attempt(Copyable, Movable):
    """One try of a program: what to run and how to judge it."""

    comptime COMMAND: Int = 0
    """Through `Programs.command`; must exit 0."""
    comptime LISTING: Int = 1
    """Through `Programs.listing`; must exit one of `codes`."""

    var way: Int
    var args: List[String]
    var busy: Busy
    var reason: String
    """COMMAND: the reason of its failures (a LISTING's is `REASON_LISTING_FAILED`)."""
    var deadline_secs: UInt64
    var codes: List[Int]
    """LISTING: the accepted exit codes."""

    def __init__(
        out self,
        way: Int,
        var args: List[String],
        busy: Busy,
        reason: String,
        deadline_secs: UInt64,
        var codes: List[Int],
    ):
        self.way = way
        self.args = args^
        self.busy = busy
        self.reason = reason.copy()
        self.deadline_secs = deadline_secs
        self.codes = codes^

    @staticmethod
    def command(args: List[String], busy: Busy, reason: String, deadline_secs: UInt64) -> Attempt:
        return Attempt(Self.COMMAND, args.copy(), busy, reason, deadline_secs, List[Int]())

    @staticmethod
    def listing(args: List[String], busy: Busy, codes: List[Int]) -> Attempt:
        return Attempt(Self.LISTING, args.copy(), busy, String(REASON_LISTING_FAILED), LISTING_DEADLINE_SECS, codes.copy())


struct Tried(Copyable, Movable):
    """What one try gave: the lock was held, or the output."""

    var busy: Bool
    var output: Optional[ToolOutput]
    """COMMAND: the output (exit code not yet judged)."""
    var code: Int
    """LISTING: the accepted exit code."""
    var lines: List[String]
    """LISTING: the lines the program wrote."""

    def __init__(out self, busy: Bool, var output: Optional[ToolOutput], code: Int, var lines: List[String]):
        self.busy = busy
        self.output = output^
        self.code = code
        self.lines = lines^


struct Calls[P: Programs, W: LockWaiter](Copyable, Movable):
    """The program of one package manager, run with the lock waited for."""

    var program: String
    var programs: Self.P
    var waiter: Self.W
    var lock_wait_secs: UInt64
    """The most to wait for the lock per run of a program."""

    def __init__(out self, var program: String, var programs: Self.P, var waiter: Self.W, lock_wait_secs: UInt64):
        self.program = program^
        self.programs = programs^
        self.waiter = waiter^
        self.lock_wait_secs = lock_wait_secs

    def command(
        self, what: String, args: List[String], busy: Busy, reason: String, deadline_secs: UInt64
    ) raises KindError -> ToolOutput:
        """Runs `program args` as a command until the lock is not held; its output when it exited 0, else the deferral of `reason`
        (a lock still held is `REASON_BUSY`)."""
        var tried = self._waiting(what, Attempt.command(args, busy, reason, deadline_secs))
        var output = tried.output.take()
        if output.code and output.code.value() == 0:
            return output^
        raise deferred(reason, exit_failure(what, output, True))

    def listing(
        self, what: String, args: List[String], busy: Busy, codes: List[Int]
    ) raises KindError -> Tuple[Int, List[String]]:
        """Runs the listing `args` until the lock is not held; its exit code, one of `codes`, and the lines of its standard output,
        else the deferral `stage_listing_failed`."""
        var tried = self._waiting(what, Attempt.listing(args, busy, codes))
        return (tried.code, tried.lines.copy())

    def _once(self, attempt: Attempt, what: String) raises KindError -> Tried:
        """One try of `attempt`: busy, or what it gave."""
        if attempt.way == Attempt.COMMAND:
            var got = Optional[ToolOutput]()
            try:
                got = Optional[ToolOutput](self.programs.command(self.program, attempt.args, attempt.deadline_secs))
            except failure:
                raise deferred(attempt.reason, run_failure(what, failure))
            var output = got.take()
            var text = output.stdout_text() + "\n" + output.stderr_text()
            if attempt.busy.held(output.code, text):
                return Tried(True, Optional[ToolOutput](), 0, List[String]())
            return Tried(False, Optional[ToolOutput](output^), 0, List[String]())
        var lines = List[String]()
        var code = Optional[Int]()
        try:
            code = self.programs.listing(self.program, attempt.args, attempt.deadline_secs, lines)
        except why:
            raise listing_failed(what + " could not be run: " + why)
        if attempt.busy.held(code, String()):
            return Tried(True, Optional[ToolOutput](), 0, List[String]())
        if not code:
            raise listing_failed(what + " was ended by a signal")
        var value = code.value()
        var accepted = False
        for i in range(len(attempt.codes)):
            if attempt.codes[i] == value:
                accepted = True
        if not accepted:
            raise listing_failed(what + " failed with exit code " + String(value))
        return Tried(False, Optional[ToolOutput](), value, lines^)

    def _waiting(self, what: String, attempt: Attempt) raises KindError -> Tried:
        """Runs `attempt` until it is not busy, waiting `LOCK_POLL_SECS` between two tries (less before the last, so the wait is the
        bound and never more) for `lock_wait_secs` in all; a lock still held then is `package_manager_busy`."""
        var waited: UInt64 = 0
        while True:
            var tried = self._once(attempt, what)
            if not tried.busy:
                return tried^
            var left = sat_sub_u64(self.lock_wait_secs, waited)
            if left == 0:
                raise deferred(
                    REASON_BUSY,
                    "the package manager's lock was held for "
                    + String(waited)
                    + "s of "
                    + String(self.lock_wait_secs)
                    + "s ("
                    + what
                    + ")",
                )
            var pause = min(left, LOCK_POLL_SECS)
            self.waiter.wait(pause)
            waited += pause


def deferred(reason: String, detail: String) -> KindError:
    """The deferral of `reason` with `detail`."""
    return KindError.deferred(reason, detail)


def arguments(prefix: List[String], rest: List[String]) -> List[String]:
    """`prefix` and then `rest`."""
    var out = prefix.copy()
    for i in range(len(rest)):
        out.append(rest[i].copy())
    return out^


def listing_failed(detail: String) -> KindError:
    """The deferral of a listing that failed: `stage_listing_failed`."""
    return deferred(REASON_LISTING_FAILED, detail)


def _digits(text: String) -> Bool:
    for b in text.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return False
    return True


def scaled(number: String, unit: UInt64) -> Optional[UInt64]:
    """The bytes of `number` (decimal digits, with at most one point and at most 6 digits after it) times `unit`, rounded up; none for
    any other text, or more than `UInt64` holds."""
    var whole_text = number.copy()
    var fraction_text = String()
    var point = split_once(number, ".")
    if point:
        whole_text = point.value()[0].copy()
        fraction_text = point.value()[1].copy()
    if whole_text.byte_length() == 0 or not _digits(whole_text) or not _digits(fraction_text):
        return None
    if fraction_text.byte_length() > 6:
        return None
    var whole = parse_u64(whole_text)
    if not whole:
        return None
    var scale: UInt64 = 1
    for _ in range(fraction_text.byte_length()):
        scale *= 10
    var fraction: UInt64 = 0
    if fraction_text.byte_length() > 0:
        fraction = parse_u64(fraction_text).value()
    # whole * unit + ceil(fraction * unit / scale), the second term from the quotient and remainder of unit by scale.
    var quotient = unit // scale
    var remainder = unit % scale
    var share = fraction * quotient + (fraction * remainder + scale - 1) // scale
    if unit != 0 and whole.value() > UInt64.MAX // unit:
        return None
    var product = whole.value() * unit
    if product > UInt64.MAX - share:
        return None
    return Optional[UInt64](product + share)
