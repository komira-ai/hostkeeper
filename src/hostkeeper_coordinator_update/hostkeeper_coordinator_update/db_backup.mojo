# =============================================================================
# db_backup.mojo -- `db-backup --into <dir> --keep <n> -- <command>...`: one
# backup of the coordinator's database, and the newest `--keep` dumps kept.
# =============================================================================
#
# The port of crates/xtask/src/db_backup.rs (docs/design/coordinator-storage.md,
# section 10), run by the timer of the compose deployment. It runs `<command>`
# (the deployment's `docker compose exec -T postgres pg_dump --format=custom
# ...`) with its standard output into a new file of `--into`. In this order:
#
#  1. `--into` must be a directory, not a symbolic link, closed to group and
#     others (a dump holds every row of the database).
#  2. A `hostkeeper-db-<n>.dump.partial` there is what a run that did not
#     finish left; it is removed.
#  3. The dump is numbered one past the highest `hostkeeper-db-<n>.dump` there
#     (1 in an empty directory). The number, not the time, orders the dumps.
#  4. The command's output goes to `hostkeeper-db-<n>.dump.partial`, created
#     with mode 0600. The dump is refused, and the partial file removed, when
#     the command cannot be started, ends with anything but success, or writes
#     nothing.
#  5. Otherwise the file is flushed, renamed to `hostkeeper-db-<n>.dump`, and
#     the directory flushed.
#  6. Only then are the oldest dumps beyond the newest `--keep` removed.
#
# Every other file in the directory is left alone. The command's standard
# error is this process's, so the journal shows what `pg_dump` said.
#
# Where only a library's own message differs from Rust's (an io error's text,
# why a program could not start), the prefix is Rust's and the text is the
# Mojo library's.
# =============================================================================

from std.sys import stderr

from libc.errno_text import errno_text
from libc.posix_io import RawWriteFd
from supervisor import ChildSpec, Supervisor

from hostkeeper_coordinator_update.files import (
    IoError,
    Meta,
    create_private,
    join,
    link_meta,
    list_names,
    move,
    remove_file,
    remove_if_there,
    sync_dir,
    sync_file,
)

comptime _PREFIX = "hostkeeper-db-"
"""What every dump's name starts with."""
comptime _DUMP_SUFFIX = ".dump"
"""What a finished dump's name ends with."""
comptime _PARTIAL_SUFFIX = ".dump.partial"
"""What an unfinished dump's name ends with."""
comptime _POLL_MS = 2
"""How long one wait for output of the command lasts when neither pipe had any."""
comptime _STOP_GRACE_MS = 1000
"""How long a command that must be stopped has to end after SIGTERM."""
comptime _MAX_U64: UInt64 = 18446744073709551615
"""The highest number a dump can have."""


struct DbBackupError(Copyable, Movable, Writable):
    """Why no dump was taken, or the old ones were not all removed."""

    comptime DIRECTORY: Int = 0
    """`--into` is not a directory this verb writes dumps into."""
    comptime NO_COMMAND: Int = 1
    """No command was given after `--`."""
    comptime START: Int = 2
    """The dump command could not be started."""
    comptime FAILED: Int = 3
    """The dump command ended otherwise than with success."""
    comptime EMPTY: Int = 4
    """The dump command succeeded and wrote nothing."""
    comptime IO: Int = 5
    """A file of the directory could not be read, written, renamed or removed."""

    var kind: Int
    """`DIRECTORY`, `NO_COMMAND`, `START`, `FAILED`, `EMPTY` or `IO`."""
    var path: String
    """The directory of a `DIRECTORY`, the program of a `START`, the file of an
    `IO`; empty otherwise."""
    var why: String
    """The reason of a `DIRECTORY`, `START` or `IO`, the status of a `FAILED`;
    empty otherwise."""

    def __init__(out self, kind: Int, path: String, why: String):
        self.kind = kind
        self.path = path.copy()
        self.why = why.copy()

    @staticmethod
    def directory(path: String, why: String) -> DbBackupError:
        """`--into <path>` is refused for `why`."""
        return DbBackupError(DbBackupError.DIRECTORY, path, why)

    @staticmethod
    def no_command() -> DbBackupError:
        """No command was given."""
        return DbBackupError(DbBackupError.NO_COMMAND, "", "")

    @staticmethod
    def start(program: String, why: String) -> DbBackupError:
        """`program` could not be started, for `why`."""
        return DbBackupError(DbBackupError.START, program, why)

    @staticmethod
    def failed(status: String) -> DbBackupError:
        """The command ended with `status` (`exit status: 1`)."""
        return DbBackupError(DbBackupError.FAILED, "", status)

    @staticmethod
    def empty() -> DbBackupError:
        """The command wrote nothing."""
        return DbBackupError(DbBackupError.EMPTY, "", "")

    @staticmethod
    def io(path: String, why: String) -> DbBackupError:
        """The file `path` could not be used, for `why`."""
        return DbBackupError(DbBackupError.IO, path, why)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.DIRECTORY:
            writer.write("--into ", self.path, ": ", self.why)
        elif self.kind == Self.NO_COMMAND:
            writer.write("no dump command was given after --; no dump was written")
        elif self.kind == Self.START:
            writer.write(
                "the dump command ", self.path, " could not be started: ", self.why, "; no dump was written"
            )
        elif self.kind == Self.FAILED:
            writer.write("the dump command ended with ", self.why, "; no dump was written")
        elif self.kind == Self.EMPTY:
            writer.write("the dump command wrote nothing; no dump was written")
        else:
            writer.write(self.path, ": ", self.why)


trait Dump(Movable, Deinitable):
    """What writes one dump into the file it is given: the existing, empty,
    owner-only file `partial`."""

    def dump(mut self, partial: String) raises DbBackupError:
        """Writes the dump into `partial` and closes it."""
        ...


def _io(e: IoError) -> DbBackupError:
    """`e` as an `IO` error naming its file."""
    return DbBackupError.io(e.what, e.why)


def dump_name(n: UInt64) -> String:
    """The name of dump `n`."""
    return _PREFIX + String(n) + _DUMP_SUFFIX


def number_of(name: String, partial: Bool) -> Optional[UInt64]:
    """The number of a dump's name (`hostkeeper-db-<n>.dump`), or of a partial
    dump's (`hostkeeper-db-<n>.dump.partial`) when `partial`. A number is
    written in decimal with no leading zero, so each number has one name."""
    if not name.startswith(_PREFIX):
        return Optional[UInt64]()
    var prefix = String(_PREFIX)
    var rest = String(name[byte = prefix.byte_length() :])
    var suffix = String(_PARTIAL_SUFFIX) if partial else String(_DUMP_SUFFIX)
    if not rest.endswith(suffix):
        return Optional[UInt64]()
    var digits = String(rest[byte = : rest.byte_length() - suffix.byte_length()])
    var bytes = digits.as_bytes()
    if len(bytes) == 0 or bytes[0] == 48:
        return Optional[UInt64]()
    var value: UInt64 = 0
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < 48 or b > 57:
            return Optional[UInt64]()
        var d = UInt64(b - 48)
        if value > (_MAX_U64 - d) // 10:
            return Optional[UInt64]()
        value = value * 10 + d
    return Optional[UInt64](value)


def _octal4(mode: Int) -> String:
    """`mode` in octal, at least four digits (Rust's `{mode:04o}`)."""
    var digits = String()
    var rest = mode
    while rest > 0:
        var prefixed = String(chr(48 + rest % 8)) + digits
        digits = prefixed^
        rest = rest // 8
    while digits.byte_length() < 4:
        var prefixed = "0" + digits
        digits = prefixed^
    return digits^


def _discard(path: String):
    """Removes the partial file `path`; one that cannot be removed is removed
    by the next run."""
    try:
        remove_if_there(path, path)
    except:
        pass


def _sort(mut numbers: List[UInt64]):
    """Puts `numbers` in ascending order."""
    for i in range(1, len(numbers)):
        var value = numbers[i]
        var j = i
        while j > 0 and numbers[j - 1] > value:
            numbers[j] = numbers[j - 1]
            j -= 1
        numbers[j] = value


def backup[D: Dump](dir: String, keep: Int, mut dump: D) raises DbBackupError -> List[String]:
    """One dump into `dir` by `dump`, then the dumps beyond the newest `keep`
    removed; answers the lines the verb prints."""
    var info = Meta(0, 0, 0)
    try:
        info = link_meta(dir)
    except e:
        raise _io(e)
    if not info.is_dir():
        raise DbBackupError.directory(dir, "not a directory")
    var mode = info.permissions()
    if mode & 0o077 != 0:
        raise DbBackupError.directory(
            dir,
            "it is open to group or others (mode "
            + _octal4(mode)
            + "); a dump holds every row of the database, so its directory must be its owner's alone",
        )

    var lines = List[String]()
    var numbers = List[UInt64]()
    var names = List[String]()
    try:
        names = list_names(dir, dir)
    except e:
        raise _io(e)
    for i in range(len(names)):
        var name = names[i].copy()
        var n = number_of(name, False)
        if n:
            numbers.append(n.value())
        elif number_of(name, True):
            var path = join(dir, name)
            try:
                remove_file(path, path)
            except e:
                raise _io(e)
            lines.append("db-backup: removed " + name + ", left by a run that did not finish")
    var next: UInt64 = 1
    if len(numbers) > 0:
        var top = numbers[0]
        for i in range(len(numbers)):
            if numbers[i] > top:
                top = numbers[i]
        next = top if top == _MAX_U64 else top + 1
    for i in range(len(numbers)):
        if numbers[i] == next:
            raise DbBackupError.directory(
                dir, "it holds " + dump_name(next) + ", the highest number a dump can have"
            )

    var name = dump_name(next)
    var path = join(dir, name)
    var partial = join(dir, name + ".partial")
    try:
        create_private(partial, partial)
    except e:
        raise _io(e)
    try:
        dump.dump(partial)
    except e:
        _discard(partial)
        raise e^
    # Measured on the file as it is on disk: the command was given its own handle.
    var bytes = 0
    try:
        bytes = link_meta(partial).size
    except e:
        _discard(partial)
        raise _io(e)
    if bytes == 0:
        _discard(partial)
        raise DbBackupError.empty()
    try:
        sync_file(partial)
    except e:
        _discard(partial)
        raise _io(e)
    try:
        move(partial, path, path)
    except e:
        raise _io(e)
    try:
        sync_dir(dir)
    except e:
        raise _io(e)
    lines.append("db-backup: wrote " + name + ", " + String(bytes) + " bytes")

    numbers.append(next)
    _sort(numbers)
    var old = len(numbers) - keep if len(numbers) > keep else 0
    for i in range(old):
        var gone = join(dir, dump_name(numbers[i]))
        try:
            remove_file(gone, gone)
        except e:
            raise _io(e)
        lines.append("db-backup: removed " + dump_name(numbers[i]))
    lines.append("db-backup: " + String(len(numbers) - old) + " dumps kept, the newest " + name)
    return lines^


def _signal_name(signal: Int) -> String:
    """The name Rust's `ExitStatus` gives a signal, as ` (SIGKILL)`; empty for
    a signal it has no name for."""
    if signal == 1:
        return " (SIGHUP)"
    if signal == 2:
        return " (SIGINT)"
    if signal == 3:
        return " (SIGQUIT)"
    if signal == 4:
        return " (SIGILL)"
    if signal == 6:
        return " (SIGABRT)"
    if signal == 7:
        return " (SIGBUS)"
    if signal == 8:
        return " (SIGFPE)"
    if signal == 9:
        return " (SIGKILL)"
    if signal == 11:
        return " (SIGSEGV)"
    if signal == 13:
        return " (SIGPIPE)"
    if signal == 14:
        return " (SIGALRM)"
    if signal == 15:
        return " (SIGTERM)"
    if signal == 5:
        return " (SIGTRAP)"
    if signal == 10:
        return " (SIGUSR1)"
    if signal == 12:
        return " (SIGUSR2)"
    if signal == 17:
        return " (SIGCHLD)"
    if signal == 18:
        return " (SIGCONT)"
    if signal == 19:
        return " (SIGSTOP)"
    if signal == 20:
        return " (SIGTSTP)"
    if signal == 21:
        return " (SIGTTIN)"
    if signal == 22:
        return " (SIGTTOU)"
    if signal == 23:
        return " (SIGURG)"
    if signal == 24:
        return " (SIGXCPU)"
    if signal == 25:
        return " (SIGXFSZ)"
    if signal == 26:
        return " (SIGVTALRM)"
    if signal == 27:
        return " (SIGPROF)"
    if signal == 28:
        return " (SIGWINCH)"
    if signal == 29:
        return " (SIGIO)"
    if signal == 31:
        return " (SIGSYS)"
    return ""


def exit_status_text(exit_code: Int, signal: Int) -> String:
    """A command's end as Rust's `ExitStatus` writes it: `exit status: 1`, or
    `signal: 9 (SIGKILL)` for a command a signal ended."""
    if signal >= 0:
        return "signal: " + String(signal) + _signal_name(signal)
    return "exit status: " + String(exit_code)


def _pump(mut sup: Supervisor, partial: String) raises:
    """Copies the command's standard output to the file `partial` and its
    standard error to this process's, until both end. Both pipes are read in
    turn, so a command that writes much to one never waits on the other."""
    var out = RawWriteFd.open_existing_append(partial)
    var out_fd = sup.stdout_fd()
    var err_fd = sup.stderr_fd()
    _ = sup.set_nonblocking(out_fd)
    _ = sup.set_nonblocking(err_fd)
    var out_done = False
    var err_done = False
    while not out_done or not err_done:
        var progressed = False
        if not out_done:
            var chunk = sup.read_available(out_fd)
            if chunk.text.byte_length() > 0:
                out.write_bytes(chunk.text.as_bytes())
                progressed = True
            elif chunk.eof or chunk.error:
                out_done = True
                progressed = True
        if not err_done:
            var chunk = sup.read_available(err_fd)
            if chunk.text.byte_length() > 0:
                print(chunk.text, end="", file=stderr)
                progressed = True
            elif chunk.eof or chunk.error:
                err_done = True
                progressed = True
        if not progressed:
            _ = sup.wait_readable(err_fd if out_done else out_fd, _POLL_MS)
    out.close()


struct CommandDump(Dump):
    """The dump of a command: its standard output, written to the partial file."""

    var command: List[String]
    """The program and its arguments."""

    def __init__(out self, command: List[String]):
        self.command = command.copy()

    def dump(mut self, partial: String) raises DbBackupError:
        """Runs the command with its standard output into `partial`. A command
        has no standard input (it reads end of file)."""
        if len(self.command) == 0:
            raise DbBackupError.no_command()
        var program = self.command[0].copy()
        var spec = ChildSpec(program)
        for i in range(1, len(self.command)):
            spec.with_arg(self.command[i])
        spec.set_stdin_pipe()
        var sup = Supervisor()
        var pid = sup.spawn(spec)
        if pid <= Int32(0):
            sup.close()
            raise DbBackupError.start(program, errno_text(Int(-pid)))
        sup.close_stdin()
        var failure = String()
        var pumped = True
        try:
            _pump(sup, partial)
        except e:
            failure = String(e)
            pumped = False
        if not pumped:
            _ = sup.terminate(_STOP_GRACE_MS)
            sup.close()
            raise DbBackupError.io(partial, failure)
        var ended = sup.wait_exit()
        sup.close()
        if ended.exit_code == Int32(0):
            return
        raise DbBackupError.failed(exit_status_text(Int(ended.exit_code), Int(ended.signal)))


def run(into: String, keep: UInt32, command: List[String]) raises DbBackupError -> List[String]:
    """The verb: one dump by `command`, then the old ones beyond `keep`
    removed; answers the lines it prints."""
    if len(command) == 0:
        raise DbBackupError.no_command()
    var dump = CommandDump(command)
    return backup(into, Int(keep), dump)
