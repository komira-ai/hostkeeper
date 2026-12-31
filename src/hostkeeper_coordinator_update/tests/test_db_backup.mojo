# =============================================================================
# test_db_backup.mojo -- `db-backup`: one dump, numbered, owner-only, rotated.
# =============================================================================
#
# The port of crates/xtask/src/db_backup/tests.rs. The tests of `backup` use a
# `Dump` that writes what it is told (or fails, or writes nothing), as the
# Rust ones use closures; the tests of `run` run commands every Linux worker
# has by absolute path (`/bin/sh`, `/bin/false`). Where Rust's test compares an
# io error's text with the operating system's (`No such file or directory (os
# error 2)`), this one compares the part Rust's code writes (`<path>: `) and
# that the error is an `IO` one: the rest is the Mojo library's text. The test
# of a directory the owner cannot write holds for a user who can write it
# anyway (root) by asserting what happens then.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from supervisor import ChildSpec, run_with_timeout

from hostkeeper_coordinator_update._posix import chmod_path
from hostkeeper_coordinator_update.db_backup import (
    DbBackupError,
    CommandDump,
    Dump,
    backup,
    dump_name,
    exit_status_text,
    number_of,
    run,
)
from hostkeeper_coordinator_update.files import (
    discard_tree,
    join,
    link_meta,
    list_names,
    make_dir,
    make_dirs,
    path_exists,
    read_text,
    remove_file,
    write_file,
    write_new,
)


def _join(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += String("|") + items[i]
    return out^


def _lines(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _lines2(a: String, b: String) -> List[String]:
    var out = _lines(a)
    out.append(b)
    return out^


def _lines3(a: String, b: String, c: String) -> List[String]:
    var out = _lines2(a, b)
    out.append(c)
    return out^


def _lines5(a: String, b: String, c: String, d: String, e: String) -> List[String]:
    var out = _lines3(a, b, c)
    out.append(d)
    out.append(e)
    return out^


def _octal4(mode: Int) -> String:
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


def _dumps(name: String, mode: Int, contents: List[String]) raises -> String:
    """A directory of dumps, mode `mode`, holding `contents` (name, text, name,
    text, ...)."""
    var dir = test_tmpdir() + "/db_backup_" + name
    discard_tree(dir)
    make_dirs(dir, "make " + dir)
    var i = 0
    while i + 1 < len(contents):
        write_file(join(dir, contents[i]), contents[i + 1], "write")
        i += 2
    chmod_path(dir, mode)
    return dir^


def _owned(pairs: List[String]) -> List[String]:
    """`pairs` (name, text, ...) as `name=text` entries sorted by name."""
    var out = List[String]()
    var i = 0
    while i + 1 < len(pairs):
        out.append(pairs[i] + "=" + pairs[i + 1])
        i += 2
    _sort(out)
    return out^


def _sort(mut items: List[String]):
    for i in range(1, len(items)):
        var value = items[i].copy()
        var j = i
        while j > 0 and items[j - 1] > value:
            items[j] = items[j - 1].copy()
            j -= 1
        items[j] = value^


def _files(dir: String) raises -> List[String]:
    """The files of `dir` as `name=text` entries sorted by name."""
    var names = list_names(dir, dir)
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i] + "=" + read_text(join(dir, names[i])))
    _sort(out)
    return out^


struct _Writes(Dump):
    """A dump that writes `text`."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def dump(mut self, partial: String) raises DbBackupError:
        try:
            write_file(partial, self.text, "write")
        except e:
            raise DbBackupError.io(e.what, e.why)


struct _WritesThenFails(Dump):
    """A dump that writes some text and then ends with `status`."""

    var text: String
    var status: String

    def __init__(out self, text: String, status: String):
        self.text = text.copy()
        self.status = status.copy()

    def dump(mut self, partial: String) raises DbBackupError:
        try:
            write_file(partial, self.text, "write")
        except e:
            raise DbBackupError.io(e.what, e.why)
        raise DbBackupError.failed(self.status)


struct _Nothing(Dump):
    """A dump that succeeds and writes nothing; it says whether it ran."""

    var ran: Bool

    def __init__(out self):
        self.ran = False

    def dump(mut self, partial: String) raises DbBackupError:
        self.ran = True


struct _Meddles(Dump):
    """A dump that, instead of writing, tampers with the directory: kind 0
    removes the partial file, kind 1 swaps it for a link to nothing, kind 2
    makes a directory at `target`."""

    var kind: Int
    var target: String

    def __init__(out self, kind: Int, target: String):
        self.kind = kind
        self.target = target.copy()

    def dump(mut self, partial: String) raises DbBackupError:
        try:
            if self.kind == 2:
                write_file(partial, "data", "write")
                make_dir(self.target, "make " + self.target)
                return
            remove_file(partial, partial)
        except e:
            raise DbBackupError.io(partial, String(e))
        if self.kind == 1:
            var code = -1
            try:
                code = Int(run_with_timeout(_ln(partial + ".nothing", partial), 60_000, 4096).exit.exit_code)
            except e:
                raise DbBackupError.io(partial, String(e))
            if code != 0:
                raise DbBackupError.io(partial, "ln failed")


def _refusal(dir: String, keep: Int) raises -> DbBackupError:
    """The error of a dump that must be refused before it runs; the dump says
    whether it ran."""
    var never = _Nothing()
    try:
        _ = backup(dir, keep, never)
    except e:
        assert_false(never.ran, "the dump must not run")
        return e^
    raise Error("the backup was not refused")


# Proves: in an empty directory the first dump is `hostkeeper-db-1.dump`,
# holding exactly what the dump wrote, with mode 0600, and nothing else is left
# there.
# Catches: a dump others can read, a partial file left beside the dump, or
# numbering that does not start at 1.
def test_the_first_dump_of_an_empty_directory_is_number_one_and_owner_only() raises:
    var dir = _dumps("first", 0o700, List[String]())
    var dump = _Writes("PGDMP one")
    var lines = backup(dir, 28, dump)
    assert_equal(
        _join(lines),
        _join(
            _lines2(
                "db-backup: wrote hostkeeper-db-1.dump, 9 bytes",
                "db-backup: 1 dumps kept, the newest hostkeeper-db-1.dump",
            )
        ),
    )
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-1.dump", "PGDMP one"))))
    var mode = link_meta(join(dir, "hostkeeper-db-1.dump")).permissions()
    assert_equal(mode & 0o777, 0o600)


# Proves: a dump is numbered one past the highest dump (not past the count of
# dumps), the oldest dumps beyond `keep` are removed with the new one counted,
# a partial file an earlier run left is removed, and files that are not dumps
# are left alone, including names that only look like one (a leading zero, no
# number, another suffix).
# Catches: a new dump that overwrites one already there after a gap, a rotation
# that keeps one too many or removes the newest, or one that removes files it
# did not write.
def test_a_dump_is_numbered_past_the_highest_and_the_oldest_beyond_keep_are_removed() raises:
    var before = List[String]()
    before.append("hostkeeper-db-2.dump")
    before.append("two")
    before.append("hostkeeper-db-5.dump")
    before.append("five")
    before.append("hostkeeper-db-9.dump")
    before.append("nine")
    before.append("hostkeeper-db-3.dump.partial")
    before.append("cut short")
    before.append("hostkeeper-db-07.dump")
    before.append("a leading zero")
    before.append("hostkeeper-db-.dump")
    before.append("no number")
    before.append("hostkeeper-db-x1.dump")
    before.append("not a number")
    before.append("hostkeeper-db-0.dump.partial")
    before.append("not a partial dump's name")
    before.append("hostkeeper-db-4.dump.old")
    before.append("another suffix")
    before.append("notes.txt")
    before.append("the operator's")
    var dir = _dumps("rotate", 0o700, before)
    var dump = _Writes("ten")
    var lines = backup(dir, 2, dump)
    assert_equal(
        _join(lines),
        _join(
            _lines5(
                "db-backup: removed hostkeeper-db-3.dump.partial, left by a run that did not finish",
                "db-backup: wrote hostkeeper-db-10.dump, 3 bytes",
                "db-backup: removed hostkeeper-db-2.dump",
                "db-backup: removed hostkeeper-db-5.dump",
                "db-backup: 2 dumps kept, the newest hostkeeper-db-10.dump",
            )
        ),
    )
    var after = List[String]()
    after.append("hostkeeper-db-9.dump")
    after.append("nine")
    after.append("hostkeeper-db-10.dump")
    after.append("ten")
    after.append("hostkeeper-db-07.dump")
    after.append("a leading zero")
    after.append("hostkeeper-db-.dump")
    after.append("no number")
    after.append("hostkeeper-db-x1.dump")
    after.append("not a number")
    after.append("hostkeeper-db-0.dump.partial")
    after.append("not a partial dump's name")
    after.append("hostkeeper-db-4.dump.old")
    after.append("another suffix")
    after.append("notes.txt")
    after.append("the operator's")
    assert_equal(_join(_files(dir)), _join(_owned(after)))


# Proves: with `keep` 1 only the new dump stays.
# Catches: a rotation off by one at its lower bound.
def test_keep_one_leaves_only_the_new_dump() raises:
    var dir = _dumps("keep-one", 0o700, _lines2("hostkeeper-db-1.dump", "one"))
    var dump = _Writes("two")
    var lines = backup(dir, 1, dump)
    assert_equal(
        _join(lines),
        _join(
            _lines3(
                "db-backup: wrote hostkeeper-db-2.dump, 3 bytes",
                "db-backup: removed hostkeeper-db-1.dump",
                "db-backup: 1 dumps kept, the newest hostkeeper-db-2.dump",
            )
        ),
    )
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-2.dump", "two"))))


# Proves: a dump that fails, and one that writes nothing, are refused with their
# exact text, leave no file, and remove no older dump, even with more dumps than
# `keep`.
# Catches: an empty or cut-short dump kept as if it were good, or failing runs
# that rotate the good dumps away until none is left.
def test_a_failed_or_empty_dump_is_refused_and_removes_nothing() raises:
    var before = List[String]()
    before.append("hostkeeper-db-1.dump")
    before.append("one")
    before.append("hostkeeper-db-2.dump")
    before.append("two")
    before.append("hostkeeper-db-3.dump")
    before.append("three")
    var dir = _dumps("refused", 0o700, before)

    var failing = _WritesThenFails("PGDMP half", "exit status: 1")
    var failed = String()
    try:
        _ = backup(dir, 1, failing)
    except e:
        failed = String(e)
    assert_equal(failed, "the dump command ended with exit status: 1; no dump was written")
    assert_equal(_join(_files(dir)), _join(_owned(before)))

    var nothing = _Nothing()
    var empty = String()
    try:
        _ = backup(dir, 1, nothing)
    except e:
        empty = String(e)
    assert_equal(empty, "the dump command wrote nothing; no dump was written")
    assert_equal(_join(_files(dir)), _join(_owned(before)))


# Proves: a directory open to group or others, a file, and a symbolic link to a
# good directory are refused before the dump runs, with the exact text; a
# directory that is not there is refused naming it.
# Catches: dumps of every row of the database written where other users can
# read them, or through a link into another directory.
def test_a_directory_open_to_others_or_not_a_directory_is_refused_before_the_dump() raises:
    var modes = List[Int]()
    modes.append(0o750)
    modes.append(0o705)
    modes.append(0o701)
    for i in range(len(modes)):
        var mode = modes[i]
        var dir = _dumps("open", mode, List[String]())
        var why = _refusal(dir, 1)
        assert_equal(
            String(why),
            "--into "
            + dir
            + ": it is open to group or others (mode "
            + _octal4(mode)
            + "); a dump holds every row of the database, so its directory must be its owner's alone",
        )
        chmod_path(dir, 0o700)
        assert_equal(_join(_files(dir)), _join(_owned(List[String]())))

    var base = _dumps("not-a-directory", 0o700, _lines2("file", ""))
    var real = join(base, "real")
    make_dir(real, "make " + real)
    chmod_path(real, 0o700)
    var link = join(base, "link")
    var made = run_with_timeout(_ln(real, link), 60_000, 4096)
    assert_equal(Int(made.exit.exit_code), 0)
    var names = List[String]()
    names.append("file")
    names.append("link")
    for i in range(len(names)):
        var target = join(base, names[i])
        var why = _refusal(target, 1)
        assert_equal(String(why), "--into " + target + ": not a directory")
    assert_equal(_join(_files(real)), _join(_owned(List[String]())))

    var missing = join(base, "missing")
    var gone = _refusal(missing, 1)
    assert_equal(gone.kind, DbBackupError.IO)
    assert_true(String(gone).startswith(missing + ": "))


def _ln(target: String, link: String) -> ChildSpec:
    var spec = ChildSpec("/bin/ln")
    spec.with_arg("-s")
    spec.with_arg(target)
    spec.with_arg(link)
    return spec^


# Proves: a directory whose highest dump has the largest number there is is
# refused, and keeps its dumps.
# Catches: a number that wraps round to an old dump's and overwrites it.
def test_a_directory_at_the_highest_number_is_refused() raises:
    var last = String("hostkeeper-db-18446744073709551615.dump")
    var dir = _dumps("highest", 0o700, _lines2(last, "last"))
    var dump = _Writes("more")
    var why = String()
    try:
        _ = backup(dir, 1, dump)
    except e:
        why = String(e)
    assert_equal(why, "--into " + dir + ": it holds " + last + ", the highest number a dump can have")
    assert_equal(_join(_files(dir)), _join(_owned(_lines2(last, "last"))))


# Proves: the verb with no command is refused, and one whose program is not
# there is refused naming it, leaving no file; real commands run by absolute
# path are dumped, refused on a failing status or a signal, and refused when
# they write nothing.
# Catches: a timer whose command lost its program reported as a good backup, a
# command's output lost, or a failing or silent command kept as a dump.
def test_run_refuses_no_command_and_a_program_that_cannot_start() raises:
    var dir = _dumps("start", 0o700, List[String]())
    var no_command = String()
    try:
        _ = run(dir, 28, List[String]())
    except e:
        no_command = String(e)
    assert_equal(no_command, "no dump command was given after --; no dump was written")

    var program = join(dir, "no-such-program")
    var command = List[String]()
    command.append(program)
    command.append("pg_dump")
    var why = DbBackupError.empty()
    try:
        _ = run(dir, 28, command)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.START)
    var text = String(why)
    assert_true(text.startswith("the dump command " + program + " could not be started: "))
    assert_true(text.endswith("; no dump was written"))
    assert_equal(_join(_files(dir)), _join(_owned(List[String]())))


def _sh(script: String) -> List[String]:
    var command = List[String]()
    command.append("/bin/sh")
    command.append("-c")
    command.append(script)
    return command^


def _run_error(dir: String, command: List[String]) raises -> String:
    try:
        _ = run(dir, 28, command)
    except e:
        return String(e)
    raise Error("the run was not refused")


# Proves: the output of a command is the dump, byte for byte.
# Catches: output lost, cut or written to the wrong file.
def test_run_writes_the_output_of_the_command_as_the_dump() raises:
    var dir = _dumps("run-output", 0o700, List[String]())
    var lines = run(dir, 28, _sh("printf dump"))
    assert_equal(
        _join(lines),
        _join(
            _lines2(
                "db-backup: wrote hostkeeper-db-1.dump, 4 bytes",
                "db-backup: 1 dumps kept, the newest hostkeeper-db-1.dump",
            )
        ),
    )
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-1.dump", "dump"))))


# Proves: a command that ends with a failing status, or by a signal, is refused
# with the status as Rust's `ExitStatus` writes it, and a command that writes
# nothing is refused, each leaving no file; what the command wrote to its
# standard error does not end the run.
# Catches: a failed pg_dump kept as a good dump, or a command that writes much
# to standard error and so never ends.
def test_run_refuses_a_command_that_fails_is_killed_or_writes_nothing() raises:
    var dir = _dumps("run-fails", 0o700, List[String]())
    var command = List[String]()
    command.append("/bin/false")
    assert_equal(_run_error(dir, command), "the dump command ended with exit status: 1; no dump was written")
    assert_equal(
        _run_error(dir, _sh("printf half; exit 3")),
        "the dump command ended with exit status: 3; no dump was written",
    )
    assert_equal(
        _run_error(dir, _sh("kill -9 $$")),
        "the dump command ended with signal: 9 (SIGKILL); no dump was written",
    )
    assert_equal(_run_error(dir, _sh("true")), "the dump command wrote nothing; no dump was written")
    assert_equal(
        _run_error(dir, _sh("i=0; while [ $i -lt 3000 ]; do echo 0123456789012345678901234567890123456789 >&2; i=$((i+1)); done")),
        "the dump command wrote nothing; no dump was written",
    )
    assert_equal(_join(_files(dir)), _join(_owned(List[String]())))
    assert_false(path_exists(join(dir, "hostkeeper-db-1.dump.partial")))


# Proves: a directory its owner cannot write is refused naming the partial file
# it could not make, before the dump runs, and keeps its dumps; for a user the
# mode does not stop (root) the dump runs.
# Catches: a dump command run with nowhere to write its output, or a refusal
# that does not say which file.
def test_a_directory_its_owner_cannot_write_is_refused_before_the_dump() raises:
    var dir = _dumps("read-only", 0o700, _lines2("hostkeeper-db-4.dump", "four"))
    chmod_path(dir, 0o500)
    var probe = join(dir, "probe")
    var privileged = False
    try:
        var one = String("x")
        write_new(probe, one.as_bytes(), "probe")
        privileged = True
        remove_file(probe, "remove probe")
    except:
        pass
    var never = _Nothing()
    var why = DbBackupError.empty()
    var refused = False
    try:
        _ = backup(dir, 1, never)
    except e:
        why = e^
        refused = True
    chmod_path(dir, 0o700)
    if privileged:
        # The dump ran, wrote nothing, and was refused for that.
        assert_true(never.ran)
        assert_equal(why.kind, DbBackupError.EMPTY)
        return
    assert_true(refused)
    assert_false(never.ran, "the dump must not run")
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(join(dir, "hostkeeper-db-5.dump.partial") + ": "))
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-4.dump", "four"))))


# Proves: a dump's number is read only from a canonical name (decimal, no
# leading zero, no sign, within 64 bits) of the right suffix, and a command's
# end is written as Rust's `ExitStatus` writes it.
# Catches: a name that looks like a dump counted as one, a number that wraps
# past 64 bits, or a status text that differs from the one the journal expects.
def test_number_of_and_exit_status_text_follow_the_rust_texts() raises:
    assert_equal(number_of("hostkeeper-db-12.dump", False).value(), UInt64(12))
    assert_equal(number_of("hostkeeper-db-12.dump.partial", True).value(), UInt64(12))
    assert_false(Bool(number_of("hostkeeper-db-12.dump", True)))
    assert_false(Bool(number_of("hostkeeper-db-12.dump.partial", False)))
    assert_false(Bool(number_of("hostkeeper-db-012.dump", False)))
    assert_false(Bool(number_of("hostkeeper-db-+1.dump", False)))
    assert_false(Bool(number_of("hostkeeper-db-18446744073709551616.dump", False)))
    assert_equal(
        number_of("hostkeeper-db-18446744073709551615.dump", False).value(),
        UInt64(18446744073709551615),
    )
    assert_equal(dump_name(UInt64(7)), "hostkeeper-db-7.dump")
    assert_equal(exit_status_text(1, -1), "exit status: 1")
    assert_equal(exit_status_text(-1, 9), "signal: 9 (SIGKILL)")
    assert_equal(exit_status_text(-1, 15), "signal: 15 (SIGTERM)")


# Proves: when the dump removes its own file, or leaves a link to nothing in its
# place, the backup is refused as an IO error naming the partial file, and no
# dump is kept.
# Catches: a dump counted as good when its file is gone or cannot be flushed.
def test_a_partial_file_that_is_gone_or_cannot_be_flushed_is_refused() raises:
    var dir = _dumps("meddled", 0o700, _lines2("hostkeeper-db-1.dump", "one"))
    var partial = join(dir, "hostkeeper-db-2.dump.partial")
    var gone = _Meddles(0, "")
    var why = DbBackupError.empty()
    try:
        _ = backup(dir, 5, gone)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(partial + ": "))
    var dangling = _Meddles(1, "")
    why = DbBackupError.empty()
    try:
        _ = backup(dir, 5, dangling)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(partial + ": "))
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-1.dump", "one"))))


# Proves: when the new dump's name is taken by a directory made while the dump
# ran, the rename fails and the backup is refused as an IO error naming the
# dump's file.
# Catches: a failed rename reported as a written dump.
def test_a_dump_that_cannot_be_renamed_into_place_is_refused() raises:
    var dir = _dumps("rename", 0o700, List[String]())
    var target = join(dir, "hostkeeper-db-1.dump")
    var taken = _Meddles(2, target)
    var why = DbBackupError.empty()
    try:
        _ = backup(dir, 5, taken)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(target + ": "))


# Proves: a leftover partial file that cannot be removed, and an old dump that
# cannot be removed, are each refused as an IO error naming that file.
# Catches: a rotation that goes on, or reports success, past a file it could
# not remove.
def test_a_file_that_cannot_be_removed_is_refused_naming_it() raises:
    var dir = _dumps("unremovable-partial", 0o700, List[String]())
    var stuck = join(dir, "hostkeeper-db-3.dump.partial")
    make_dir(stuck, "make " + stuck)
    var never = _Nothing()
    var why = DbBackupError.empty()
    try:
        _ = backup(dir, 1, never)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(stuck + ": "))
    assert_false(never.ran, "the dump must not run")

    var dir2 = _dumps("unremovable-dump", 0o700, List[String]())
    var old = join(dir2, "hostkeeper-db-1.dump")
    make_dir(old, "make " + old)
    var dump = _Writes("two")
    why = DbBackupError.empty()
    try:
        _ = backup(dir2, 1, dump)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(old + ": "))


# Proves: a directory the owner cannot list is refused as an IO error naming it
# before the dump runs; for a user the mode does not stop (root) the dump runs.
# Catches: a backup that goes on with a directory it could not read.
def test_a_directory_its_owner_cannot_list_is_refused_before_the_dump() raises:
    var dir = _dumps("unlistable", 0o700, List[String]())
    chmod_path(dir, 0o300)
    var privileged = False
    try:
        _ = list_names(dir, dir)
        privileged = True
    except:
        pass
    var never = _Nothing()
    var why = DbBackupError.empty()
    try:
        _ = backup(dir, 1, never)
    except e:
        why = e^
    chmod_path(dir, 0o700)
    if privileged:
        assert_true(never.ran)
        assert_equal(why.kind, DbBackupError.EMPTY)
        return
    assert_false(never.ran, "the dump must not run")
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(dir + ": "))


# Proves: dumps whose names list out of numeric order (1 to 12) are rotated by
# number, so the oldest by number go and the newest stay.
# Catches: a rotation ordered by directory listing or by name instead of number.
def test_rotation_removes_the_lowest_numbers_whatever_the_listing_order() raises:
    var before = List[String]()
    for n in range(1, 13):
        before.append("hostkeeper-db-" + String(n) + ".dump")
        before.append("d" + String(n))
    var dir = _dumps("order", 0o700, before)
    var dump = _Writes("new")
    var lines = backup(dir, 3, dump)
    var want = List[String]()
    want.append("db-backup: wrote hostkeeper-db-13.dump, 3 bytes")
    for n in range(1, 11):
        want.append("db-backup: removed hostkeeper-db-" + String(n) + ".dump")
    want.append("db-backup: 3 dumps kept, the newest hostkeeper-db-13.dump")
    assert_equal(_join(lines), _join(want))
    var after = List[String]()
    after.append("hostkeeper-db-11.dump")
    after.append("d11")
    after.append("hostkeeper-db-12.dump")
    after.append("d12")
    after.append("hostkeeper-db-13.dump")
    after.append("new")
    assert_equal(_join(_files(dir)), _join(_owned(after)))


# Proves: a command that writes only after a pause is still dumped whole.
# Catches: a dump cut short because the command had nothing to say at first.
def test_run_waits_for_a_command_that_writes_late() raises:
    var dir = _dumps("run-late", 0o700, List[String]())
    var lines = run(dir, 28, _sh("sleep 1; printf late"))
    assert_equal(
        _join(lines),
        _join(
            _lines2(
                "db-backup: wrote hostkeeper-db-1.dump, 4 bytes",
                "db-backup: 1 dumps kept, the newest hostkeeper-db-1.dump",
            )
        ),
    )
    assert_equal(_join(_files(dir)), _join(_owned(_lines2("hostkeeper-db-1.dump", "late"))))


# Proves: a command dump given no command is refused, and one whose partial
# file is not there is stopped and refused as an IO error naming that file.
# Catches: a command left running when its output has nowhere to go.
def test_a_command_dump_without_a_command_or_a_file_to_write_is_refused() raises:
    var empty = CommandDump(List[String]())
    var text = String()
    try:
        empty.dump("unused")
    except e:
        text = String(e)
    assert_equal(text, "no dump command was given after --; no dump was written")
    var dir = _dumps("no-partial", 0o700, List[String]())
    var partial = join(dir, "missing.partial")
    var waiting = CommandDump(_sh("exec sleep 30"))
    var why = DbBackupError.empty()
    try:
        waiting.dump(partial)
    except e:
        why = e^
    assert_equal(why.kind, DbBackupError.IO)
    assert_true(String(why).startswith(partial + ": "))


# Proves: every signal Rust's `ExitStatus` names is written with its name, and
# one it has no name for is written as the number alone.
# Catches: a signal reported under another signal's name.
def test_exit_status_text_names_every_signal() raises:
    var numbers = List[Int]()
    var names = List[String]()
    numbers.append(1)
    names.append("SIGHUP")
    numbers.append(2)
    names.append("SIGINT")
    numbers.append(3)
    names.append("SIGQUIT")
    numbers.append(4)
    names.append("SIGILL")
    numbers.append(5)
    names.append("SIGTRAP")
    numbers.append(6)
    names.append("SIGABRT")
    numbers.append(7)
    names.append("SIGBUS")
    numbers.append(8)
    names.append("SIGFPE")
    numbers.append(9)
    names.append("SIGKILL")
    numbers.append(10)
    names.append("SIGUSR1")
    numbers.append(11)
    names.append("SIGSEGV")
    numbers.append(12)
    names.append("SIGUSR2")
    numbers.append(13)
    names.append("SIGPIPE")
    numbers.append(14)
    names.append("SIGALRM")
    numbers.append(15)
    names.append("SIGTERM")
    numbers.append(17)
    names.append("SIGCHLD")
    numbers.append(18)
    names.append("SIGCONT")
    numbers.append(19)
    names.append("SIGSTOP")
    numbers.append(20)
    names.append("SIGTSTP")
    numbers.append(21)
    names.append("SIGTTIN")
    numbers.append(22)
    names.append("SIGTTOU")
    numbers.append(23)
    names.append("SIGURG")
    numbers.append(24)
    names.append("SIGXCPU")
    numbers.append(25)
    names.append("SIGXFSZ")
    numbers.append(26)
    names.append("SIGVTALRM")
    numbers.append(27)
    names.append("SIGPROF")
    numbers.append(28)
    names.append("SIGWINCH")
    numbers.append(29)
    names.append("SIGIO")
    numbers.append(31)
    names.append("SIGSYS")
    for i in range(len(numbers)):
        assert_equal(
            exit_status_text(-1, numbers[i]),
            "signal: " + String(numbers[i]) + " (" + names[i] + ")",
        )
    assert_equal(exit_status_text(-1, 16), "signal: 16")
    assert_equal(exit_status_text(-1, 30), "signal: 30")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
